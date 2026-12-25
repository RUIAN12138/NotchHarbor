import AppKit
import Combine
import Defaults
import Foundation
#if ENABLE_MACOS_NATIVE_ISLAND
import ActivityKit
#endif

// Comparing the content itself avoids string fingerprints that drop updated
// switcher labels, an earbud's charging state or artwork of the same length.
enum IslandRefreshPolicy {
    static func sameContent(_ lhs: NotchHarborIslandContentState, _ rhs: NotchHarborIslandContentState) -> Bool {
        var normalized = lhs
        normalized.animPhase = rhs.animPhase
        normalized.orbTransitionSeconds = rhs.orbTransitionSeconds
        normalized.elapsedLabel = rhs.elapsedLabel
        // Standby modules stamp "now" on each evaluation. Only a visible
        // agent timer, a scheduled event or a calendar day change needs it.
        let timed = lhs.kind == .agent && (lhs.urgency.isBusy || lhs.urgency.requiresIntervention)
        if lhs.kind == .calendar {
            if lhs.activityID == "harbor:calendar:empty",
               Calendar.current.isDate(lhs.startDate, inSameDayAs: rhs.startDate) {
                normalized.startDate = rhs.startDate
            }
        } else if !timed {
            normalized.startDate = rhs.startDate
        }
        return normalized == rhs
    }

    // Match macOS liveactivitiesd's 1.0s non-chatty cadence so chronod never
    // cancels archives and RenderServer smoothly interpolates orb motion at 60fps.
    static func nextTick(for state: NotchHarborIslandContentState, idleTicks: Int,
                         visible: Bool, reduceMotion: Bool, savingPower: Bool) -> TimeInterval? {
        guard visible, !reduceMotion else { return nil }
        switch state.kind {
        case .faceUnlock where state.urgency.isBusy: return 0.42
        case .agent where state.urgency.isBusy:
            // Keep the initial response. During long, unchanged steps let the
            // compositor interpolate longer keyframes instead of rebuilding all regions.
            return savingPower || idleTicks >= 6 ? 1.8 : 1.05
        case .music where state.urgency == .playing: return savingPower ? nil : 1.05
        default: return nil
        }
    }
}

// MARK: - 原生灵动岛总控桥接器（全模块托管 · 通知告警 · 完整生命周期）

@MainActor
final class NativeDynamicIslandController: ObservableObject {
    static let shared = NativeDynamicIslandController()

    @Published private(set) var isActivityActive: Bool = false
    @Published private(set) var statusDescription: String = "未启用"

    var isSupportedInBuild: Bool {
        #if ENABLE_MACOS_NATIVE_ISLAND
        return true
        #else
        return false
        #endif
    }

    var isSystemVersionSupported: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion > 27 || (v.majorVersion == 27 && v.minorVersion >= 3)
    }

    static let dynamicEnablerAgentPrompt: String = """
    我正在使用一台刘海屏 MacBook（macOS 27.3+）和 NotchHarbor，并开启了 NotchHarbor 的原生灵动岛扩展（ActivityKit）。
    由于 macOS 27.3 在非苹果内部构建上默认关闭或未按刘海几何渲染系统灵动岛，请你参考开源项目 DynamicEnabler 的方案：
    1. 检查当前系统 SIP 调试限制状态（需确认是否已通过 Recovery 执行 `csrutil enable --without debug`）；
    2. 参考 DynamicEnabler 对 MenuBarAgent / Dock / 系统 HUD 的 `EmulateCenterHUD`、`ShowSoftwareNotch` 与物理刘海矩形适配方案，帮我开启并校准刘海屏原生灵动岛；
    3. 完成后验证 NotchHarbor 的实时活动（com.notchharbor.app.island-widget）能在物理刘海两侧紧凑显示、顶部环绕展开。
    """

    private var cancellables: Set<AnyCancellable> = []
    private var notificationObservers: [NSObjectProtocol] = []
    private var animationTimer: Timer?
    private var idleTicks = 0
    private var displayAsleep = false
    private var displayLocked = GlanceLockMonitor.isScreenActuallyLocked()
    private var scheduledExpiry: Date?
    private var transientExpiryTask: Task<Void, Never>?
    private var stateObservationTask: Task<Void, Never>?
    private var helperWindow: NSWindow?

    private var animPhase: Int = 0
    private var publishedState: NotchHarborIslandContentState?
    private var lastPushAt: Date = .distantPast
    private var isRequesting = false
    private var isSystemSuspended = false
    private var nextRetryAfter: Date = .distantPast

    private var startTimesByKey: [String: Date] = [:]
    private var seenStepsByKey: [String: Set<String>] = [:]
    private var peakAgentProgressByKey: [String: Double] = [:]
    private var previousAgentUrgencyByID: [String: NativeIslandUrgency] = [:]
    private var localAgentCompletionNotices: [String: (item: IslandActivity, expiresAt: Date)] = [:]
    private var dismissedCompletionIDs: Set<String> = []
    private var focusedAgentID: String?
    private var focusedAgentSetAt: Date = .distantPast
    private var currentDisplayedActivityID: String?
    private var lastAutoFocusedAgentID: String?
    private var stableAgentOrder: [String] = []
    private var alertedEventKeys: [String: Date] = [:]
    private var weatherWarningShownAt: [String: Date] = [:]
    private var dismissedCalendarEventIDs: Set<String> = []

    private static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private let agentCompletionRetentionSeconds: TimeInterval = 60
    private let weatherWarningDisplayDuration: TimeInterval = 14
    private let busyAgentDismissGraceSeconds: TimeInterval = 5.0
    private let minRoutinePushInterval: TimeInterval = 1.05
    private var pendingAgentDismissTask: Task<Void, Never>?
    private var scheduledPushTask: Task<Void, Never>?
    private var menuBarRecoveryTask: Task<Void, Never>?
    private var screenChangeRecoveryTask: Task<Void, Never>?
    private var lastBusyAgentShownAt: Date = .distantPast

    private var isModePermitted: Bool {
        Defaults[.harborPresentationMode] == .floatingDock
    }

    // 各应用模块瞬态暂留窗口（按需自动上岛并在到期后自动下岛）
    private var knownShelfIDs: Set<UUID>?
    private var shelfTransientUntil: Date?
    private var clipboardReceipt: ClipboardHistoryStore.CopyReceipt?
    private var lastBatterySignature: String?
    private var batteryTransientUntil: Date?
    private var hudTransientUntil: Date?
    private var testNotificationExpiresAt: Date?
    private var testNotificationBrand: NativeIslandAgentBrand = .claude
    private weak var cachedAlbumArtImage: NSImage?
    private var cachedAlbumArtJPEG: Data?

    #if ENABLE_MACOS_NATIVE_ISLAND
    private var currentActivity: Activity<NotchHarborIslandAttributes>?
    private var isPushingUpdate = false
    private var pendingUpdatePayload: (activity: Activity<NotchHarborIslandAttributes>, state: NotchHarborIslandContentState)?
    private var pendingAlertPayloads: [(activity: Activity<NotchHarborIslandAttributes>, state: NotchHarborIslandContentState, alert: AlertConfiguration)] = []
    #endif

    private init() {
        guard isSupportedInBuild else { return }
        bindSources()
        bindSystemLifecycle()
    }

    // MARK: - 对外生命周期控制

    func bootstrapOnLaunch() {
        guard isSupportedInBuild else {
            statusDescription = "当前构建未包含 ActivityKit 原生灵动岛模块"
            return
        }
        guard isModePermitted else {
            statusDescription = "刘海模式下已暂停"
            NativeAgentStepWatcher.shared.stop()
            Task { await stopAsync() }
            return
        }
        guard Defaults[.nativeDynamicIslandEnabled] else {
            statusDescription = "扩展未开启"
            NativeAgentStepWatcher.shared.stop()
            Task { await stopAsync() }
            return
        }
        NativeAgentStepWatcher.shared.start()
        syncDemand(allowStart: true, force: true)
    }

    func setEnabled(_ enabled: Bool) {
        guard isSupportedInBuild else { return }
        if enabled && isModePermitted {
            nextRetryAfter = .distantPast
            NativeAgentStepWatcher.shared.start()
            syncDemand(allowStart: true, force: true)
        } else {
            NativeAgentStepWatcher.shared.stop()
            Task { await stopAsync() }
        }
    }

    func focusAgent(id: String) {
        guard !id.isEmpty else { return }
        focusedAgentID = id
        focusedAgentSetAt = Date()
        syncDemand(allowStart: true, force: true)
    }

    func restartIsland() {
        #if ENABLE_MACOS_NATIVE_ISLAND
        guard isModePermitted && Defaults[.nativeDynamicIslandEnabled] else { return }
        nextRetryAfter = .distantPast
        Task {
            await endAllActivities()
            try? await Task.sleep(for: .milliseconds(250))
            syncDemand(allowStart: true, force: true)
        }
        #endif
    }

    func dismissCurrentTransient() {
        let targetID = currentDisplayedActivityID
        focusedAgentID = nil

        if let targetID, !targetID.isEmpty {
            if targetID.hasPrefix("agenda:") {
                dismissedCalendarEventIDs.insert(targetID)
            } else if UnifiedActivities.shared.proactiveAlerts.contains(where: { $0.id == targetID && $0.kind == "weather-warning" }) {
                _ = UnifiedActivities.shared.consumeWeatherPopup(targetID)
                weatherWarningShownAt.removeValue(forKey: targetID)
            } else if localAgentCompletionNotices[targetID] != nil
                        || UnifiedActivities.shared.proactiveAlerts.contains(where: { $0.id == targetID && ($0.kind == "agent-completion" || $0.kind == "agent-quota-reset") }) {
                dismissedCompletionIDs.insert(targetID)
                localAgentCompletionNotices.removeValue(forKey: targetID)
            } else if targetID.hasPrefix("harbor:shelf:") {
                shelfTransientUntil = nil
            } else if targetID.hasPrefix("harbor:clipboard:") {
                clipboardReceipt = nil
            } else if targetID == "harbor:battery" {
                batteryTransientUntil = nil
            } else if targetID.hasPrefix("harbor:hud:") {
                hudTransientUntil = nil
            } else if targetID.hasPrefix("harbor:test-notify:") {
                testNotificationExpiresAt = nil
            }
        } else {
            shelfTransientUntil = nil
            clipboardReceipt = nil
            batteryTransientUntil = nil
            hudTransientUntil = nil
            testNotificationExpiresAt = nil
            for key in localAgentCompletionNotices.keys {
                dismissedCompletionIDs.insert(key)
            }
            for alert in UnifiedActivities.shared.proactiveAlerts {
                if alert.kind == "agent-completion" || alert.kind == "agent-quota-reset" {
                    dismissedCompletionIDs.insert(alert.id)
                } else if alert.kind == "weather-warning" {
                    _ = UnifiedActivities.shared.consumeWeatherPopup(alert.id)
                    weatherWarningShownAt.removeValue(forKey: alert.id)
                }
            }
            for alert in UnifiedActivities.shared.proactiveAlerts where alert.kind == "calendar" {
                dismissedCalendarEventIDs.insert(alert.id)
            }
            localAgentCompletionNotices.removeAll()
        }

        if dismissedCalendarEventIDs.count > 32 {
            dismissedCalendarEventIDs = Set(dismissedCalendarEventIDs.prefix(24))
        }
        if dismissedCompletionIDs.count > 32 {
            dismissedCompletionIDs = Set(dismissedCompletionIDs.prefix(24))
        }
        syncDemand(allowStart: false, force: true)
    }

    func sendTestAgentNotification() {
        if Defaults[.harborPresentationMode] != .floatingDock {
            Defaults[.harborPresentationMode] = .floatingDock
        }
        if !Defaults[.nativeDynamicIslandEnabled] {
            Defaults[.nativeDynamicIslandEnabled] = true
        }
        let brands: [NativeIslandAgentBrand] = [.claude, .codex, .antigravity, .gemini, .doubao]
        if let idx = brands.firstIndex(of: testNotificationBrand) {
            testNotificationBrand = brands[(idx + 1) % brands.count]
        } else {
            testNotificationBrand = .claude
        }
        let key = "harbor:test-notify:\(Int(Date().timeIntervalSince1970))"
        alertedEventKeys[key] = nil
        testNotificationExpiresAt = Date().addingTimeInterval(8)
        nextRetryAfter = .distantPast
        syncDemand(allowStart: true, force: true)
    }

    func stopSync() {
        NativeAgentStepWatcher.shared.stop()
        stopAnimationTimer()
        scheduledPushTask?.cancel()
        scheduledPushTask = nil
        menuBarRecoveryTask?.cancel()
        menuBarRecoveryTask = nil
        screenChangeRecoveryTask?.cancel()
        screenChangeRecoveryTask = nil
        transientExpiryTask?.cancel()
        transientExpiryTask = nil
        stateObservationTask?.cancel()
        stateObservationTask = nil
        #if ENABLE_MACOS_NATIVE_ISLAND
        guard let activity = currentActivity else { return }
        currentActivity = nil
        isActivityActive = false
        statusDescription = "已退出并结束活动"
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            await activity.end(nil, dismissalPolicy: .immediate)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.0)
        #endif
    }

    func stopAsync() async {
        stopAnimationTimer()
        if !isModePermitted || !Defaults[.nativeDynamicIslandEnabled] {
            clipboardReceipt = nil
            shelfTransientUntil = nil
            NativeAgentStepWatcher.shared.stop()
        }
        scheduledPushTask?.cancel()
        scheduledPushTask = nil
        menuBarRecoveryTask?.cancel()
        menuBarRecoveryTask = nil
        screenChangeRecoveryTask?.cancel()
        screenChangeRecoveryTask = nil
        transientExpiryTask?.cancel()
        transientExpiryTask = nil
        stateObservationTask?.cancel()
        stateObservationTask = nil
        #if ENABLE_MACOS_NATIVE_ISLAND
        await endAllActivities()
        #endif
        isActivityActive = false
        if !isModePermitted {
            statusDescription = "刘海模式下已自动关闭"
        } else {
            statusDescription = Defaults[.nativeDynamicIslandEnabled]
                ? "按需待命中（有动态时自动上岛）"
                : "已关闭"
        }
    }

    // MARK: - 系统休眠/唤醒与锁屏生命周期

    private func bindSystemLifecycle() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        notificationObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSystemSuspended = true
                    self?.stopAnimationTimer()
                }
            }
        )
        notificationObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemSuspended = false
                    self.displayAsleep = false
                    self.displayLocked = GlanceLockMonitor.isScreenActuallyLocked()
                    try? await Task.sleep(for: .seconds(1.4))
                    self.syncDemand(allowStart: true, force: true)
                }
            }
        )
        notificationObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.displayAsleep = true
                    self?.stopAnimationTimer()
                }
            }
        )
        notificationObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.displayAsleep = false
                    self?.displayLocked = GlanceLockMonitor.isScreenActuallyLocked()
                    self?.armAnimationClockIfNeeded()
                }
            }
        )
        wsCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange))
            .merge(with: NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.stopAnimationTimer()
                self?.armAnimationClockIfNeeded()
            }
            .store(in: &cancellables)
        let distCenter = DistributedNotificationCenter.default()
        notificationObservers.append(
            distCenter.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.displayLocked = true
                    self?.stopAnimationTimer()
                }
            }
        )
        notificationObservers.append(
            distCenter.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.displayLocked = false
                    self?.syncDemand(allowStart: true, force: true)
                }
            }
        )
        notificationObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.MenuBarAgent" else { return }
                Task { @MainActor [weak self] in
                    self?.scheduleMenuBarAgentRecovery()
                }
            }
        )
        notificationObservers.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDisplayChangeRefresh()
                }
            }
        )
        #if ENABLE_MACOS_NATIVE_ISLAND && canImport(AppIntents)
        notificationObservers.append(
            distCenter.addObserver(forName: NativeIslandDistributedNotification.focusAgent, object: nil, queue: .main) { [weak self] note in
                guard let agentID = note.object as? String, !agentID.isEmpty else { return }
                Task { @MainActor [weak self] in
                    self?.focusAgent(id: agentID)
                }
            }
        )
        notificationObservers.append(
            distCenter.addObserver(forName: NativeIslandDistributedNotification.dismissTransient, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismissCurrentTransient()
                }
            }
        )
        #endif
    }

    private func scheduleMenuBarAgentRecovery() {
        menuBarRecoveryTask?.cancel()
        menuBarRecoveryTask = Task { @MainActor [weak self] in
            // Wait for MenuBarAgent startup + DynamicEnabler top-hit JIT injection before re-attaching Live Activity.
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let self else { return }
            self.menuBarRecoveryTask = nil
            DynamicEnablerPatchManager.shared.refreshStatus()
            guard self.isModePermitted, Defaults[.nativeDynamicIslandEnabled],
                  !self.displayLocked, !self.isSystemSuspended else { return }
            self.nextRetryAfter = .distantPast
            if self.isActivityActive {
                self.restartIsland()
            } else {
                self.syncDemand(allowStart: true, force: true)
            }
        }
    }

    private func scheduleDisplayChangeRefresh() {
        screenChangeRecoveryTask?.cancel()
        screenChangeRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self else { return }
            self.screenChangeRecoveryTask = nil
            DynamicEnablerPatchManager.shared.refreshStatus()
            guard self.isModePermitted, Defaults[.nativeDynamicIslandEnabled],
                  !self.displayLocked, !self.isSystemSuspended else { return }
            self.syncDemand(allowStart: true, force: true)
        }
    }

    // MARK: - 全模块数据源绑定（排除播放页）

    private func bindSources() {
        let unified = UnifiedActivities.shared
        let shelf = ShelfStateViewModel.shared
        let clipboard = ClipboardHistoryStore.shared
        let calendar = CalendarManager.shared
        let battery = BatteryStatusViewModel.shared
        let coordinator = BoringViewCoordinator.shared

        Publishers.MergeMany([
            unified.$activities.map { _ in () }.eraseToAnyPublisher(),
            unified.$completedAgentSessions.map { _ in () }.eraseToAnyPublisher(),
            unified.agentAlertChanges,
            unified.$agentUsage.map { _ in () }.eraseToAnyPublisher(),
            unified.$weatherWarnings.map { _ in () }.eraseToAnyPublisher(),
            unified.$currentWeather.map { _ in () }.eraseToAnyPublisher(),
            calendar.$todaySummaryEvents.map { _ in () }.eraseToAnyPublisher(),
            calendar.$deliveredAgendaEvents.map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.hideAllDayEvents, options: []).map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.hideCompletedReminders, options: []).map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.notchCalendarAlerts, options: []).map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.notchWeatherWarningPopups, options: []).map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.nativeDynamicIslandAgentAlerts, options: []).map { _ in () }.eraseToAnyPublisher(),
            NativeAgentStepWatcher.shared.$revision.map { _ in () }.eraseToAnyPublisher(),
            Defaults.publisher(.nativeDynamicIslandEnabled).map { _ in () }.eraseToAnyPublisher(),
        ])
        // @Published fires in willSet. Hop once, then coalesce without starving
        // approvals or completions while other providers stream changes.
        .receive(on: RunLoop.main)
        .throttle(for: .milliseconds(120), scheduler: RunLoop.main, latest: true)
        .sink { [weak self] _ in
            self?.syncDemand(allowStart: true, force: false)
        }
        .store(in: &cancellables)

        Defaults.publisher(.harborPresentationMode)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                guard let self else { return }
                if mode == .floatingDock {
                    self.setEnabled(Defaults[.nativeDynamicIslandEnabled])
                } else {
                    self.setEnabled(false)
                }
            }
            .store(in: &cancellables)

        shelf.$items
            .map { Set($0.map(\.id)) }
            .receive(on: RunLoop.main)
            .sink { [weak self] ids in
                guard let self else { return }
                let known = self.knownShelfIDs
                self.knownShelfIDs = ids
                guard let known, self.isModePermitted, Defaults[.nativeDynamicIslandEnabled],
                      Defaults[.boringShelf] else { return }
                if !ids.isSubset(of: known) {
                    self.shelfTransientUntil = Date().addingTimeInterval(8)
                } else if self.shelfTransientUntil == nil {
                    return
                } else if ids.isEmpty {
                    self.shelfTransientUntil = nil
                }
                self.syncDemand(allowStart: true, force: false)
            }
            .store(in: &cancellables)

        Defaults.publisher(.boringShelf, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, !change.newValue, self.shelfTransientUntil != nil else { return }
                self.shelfTransientUntil = nil
                self.syncDemand(allowStart: true, force: false)
            }
            .store(in: &cancellables)

        // Only a completed copy can produce this toast. Deleting the top row,
        // finishing OCR or restoring an archive never promotes an older entry.
        clipboard.copyReceipts
            .receive(on: RunLoop.main)
            .sink { [weak self] copy in
                guard let self, copy == clipboard.latestCopy, self.clipboardReceipt != copy else { return }
                if copy != nil {
                    guard self.isModePermitted, Defaults[.nativeDynamicIslandEnabled],
                          !self.isSystemSuspended, !self.displayLocked, !self.displayAsleep else { return }
                }
                self.clipboardReceipt = copy
                self.syncDemand(allowStart: true, force: false)
            }
            .store(in: &cancellables)

        battery.validSnapshotPublisher
        .map { info in
            let pct = Int(min(100, info.currentCapacity).rounded())
            let isLowThreshold = !info.isPluggedIn && pct > 0 && pct <= 20
            return "\(info.isPluggedIn)|\(info.isCharging)|\(info.isInLowPowerMode)|\(isLowThreshold)"
        }
        .handleEvents(receiveOutput: { [weak self] signature in
            // Establish the first valid baseline before the debounce. A failed
            // initial hardware read must not masquerade as a low/empty battery.
            if self?.lastBatterySignature == nil { self?.lastBatterySignature = signature }
        })
        .debounce(for: .milliseconds(180), scheduler: RunLoop.main)
        .sink { [weak self] signature in
            guard let self else { return }
            if signature != self.lastBatterySignature {
                self.lastBatterySignature = signature
                self.batteryTransientUntil = Date().addingTimeInterval(6)
                self.syncDemand(allowStart: true, force: false)
            }
        }
        .store(in: &cancellables)

        coordinator.$sneakPeek
            .receive(on: RunLoop.main)
            .sink { [weak self] peek in
                guard let self else { return }
                guard peek.show, peek.type != .music,
                      Defaults[.harborPresentationMode] == .floatingDock else { return }
                self.hudTransientUntil = Date().addingTimeInterval(2.6)
                self.syncDemand(allowStart: true, force: true)
            }
            .store(in: &cancellables)

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .glanceUnlockPhaseDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncDemand(allowStart: true, force: true)
                }
            }
        )
    }

    // MARK: - 按需同步需求（上岛 / 更新 / 通知 / 下岛）

    private func syncDemand(allowStart: Bool, force: Bool) {
        guard isModePermitted else {
            stopAnimationTimer()
            #if ENABLE_MACOS_NATIVE_ISLAND
            if currentActivity != nil {
                Task { await self.stopAsync() }
                return
            }
            #endif
            if isActivityActive { isActivityActive = false }
            if statusDescription != "刘海模式下已自动关闭" {
                statusDescription = "刘海模式下已自动关闭"
            }
            return
        }
        guard Defaults[.nativeDynamicIslandEnabled] else { return }
        guard !isSystemSuspended else { return }
        guard isSupportedInBuild else {
            statusDescription = "当前构建未包含 ActivityKit 原生灵动岛模块"
            return
        }
        guard isSystemVersionSupported else {
            statusDescription = "需要 macOS 27.3 或更高版本"
            return
        }

        let decision = evaluateDesiredState()
        currentDisplayedActivityID = decision.shouldBeActive ? decision.state.activityID : nil
        scheduleTransientExpiry(until: decision.nextExpiry)

        #if ENABLE_MACOS_NATIVE_ISLAND
        if decision.shouldBeActive {
            pendingAgentDismissTask?.cancel()
            pendingAgentDismissTask = nil
            if decision.state.kind == .agent && decision.state.urgency.isBusy {
                lastBusyAgentShownAt = Date()
            }
        } else {
            // 若刚才仍在展示活跃运行中的 Agent，给 5 秒宽限期再收起，避免单次桥接轮询抖动导致灵动岛中途突然消失
            let elapsedSinceBusy = Date().timeIntervalSince(lastBusyAgentShownAt)
            if currentActivity?.activityState == .active && elapsedSinceBusy < busyAgentDismissGraceSeconds {
                if pendingAgentDismissTask == nil {
                    let remaining = max(0.3, busyAgentDismissGraceSeconds - elapsedSinceBusy)
                    pendingAgentDismissTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled, let self else { return }
                        self.pendingAgentDismissTask = nil
                        self.syncDemand(allowStart: false, force: true)
                    }
                }
                return
            }
            pendingAgentDismissTask?.cancel()
            pendingAgentDismissTask = nil
            stopAnimationTimer()
            if currentActivity != nil || !Activity<NotchHarborIslandAttributes>.activities.isEmpty {
                Task { await self.stopAsync() }
            } else {
                if isActivityActive { isActivityActive = false }
                let standby = "按需待命中（有动态时自动上岛）"
                if statusDescription != standby { statusDescription = standby }
            }
            return
        }

        if let active = currentActivity, active.activityState == .active {
            if !isActivityActive { isActivityActive = true }
            pruneStrayActivities(keeping: active.id)
            pushState(decision.state, to: active, force: force)
            return
        }

        if let existing = Activity<NotchHarborIslandAttributes>.activities.first(where: { $0.activityState == .active }) {
            currentActivity = existing
            publishedState = nil
            isActivityActive = true
            observeActivityLifecycle(existing)
            pruneStrayActivities(keeping: existing.id)
            pushState(decision.state, to: existing, force: true)
            return
        }

        if currentActivity != nil {
            currentActivity = nil
            isActivityActive = false
        }

        guard allowStart else { return }
        guard Date() >= nextRetryAfter else { return }
        requestActivity(with: decision.state)
        #endif
    }

    #if ENABLE_MACOS_NATIVE_ISLAND
    private func requestActivity(with initialState: NotchHarborIslandContentState) {
        guard !isRequesting else { return }
        let info = ActivityAuthorizationInfo()
        guard info.areActivitiesEnabled else {
            isActivityActive = false
            statusDescription = "系统未允许实时活动（areActivitiesEnabled=false）"
            NSLog("⚠️ [NativeIsland] areActivitiesEnabled=false (bundle=%@)", Bundle.main.bundleIdentifier ?? "")
            return
        }

        isRequesting = true
        statusDescription = "正在连接系统灵动岛…"

        Task {
            await endAllActivities()
            let latest = self.evaluateDesiredState()
            if latest.shouldBeActive {
                // 直接无焦点静默上岛，绝不调用 NSApp.activate 或 makeKeyAndOrderFront 抢占前台应用焦点
                self.performActivityRequest(state: latest.state)
            }
            self.isRequesting = false
        }
    }

    private func performActivityRequest(state: NotchHarborIslandContentState) {
        guard isModePermitted && Defaults[.nativeDynamicIslandEnabled] else { return }
        let alert = pendingAlertConfiguration(for: state)
        do {
            let activity = try Activity<NotchHarborIslandAttributes>.request(
                attributes: NotchHarborIslandAttributes(hubName: "Notch Harbor"),
                content: ActivityContent(state: state, staleDate: nil)
            )
            currentActivity = activity
            isActivityActive = true
            publishedState = state
            lastPushAt = Date()
            statusDescription = "运行中 · \(statusModuleTag(state))"
            NSLog("✅ [NativeIsland] 已上岛 id=%@ kind=%@", activity.id, state.kind.rawValue)
            resetAnimationClock()
            observeActivityLifecycle(activity)

            if let alert {
                enqueueUpdate(state, to: activity, alert: alert)
            }
        } catch {
            isActivityActive = false
            nextRetryAfter = Date().addingTimeInterval(5)
            statusDescription = "上岛失败：\(error.localizedDescription)"
            NSLog("❌ [NativeIsland] 上岛失败: %@", String(describing: error))
        }
    }

    private func observeActivityLifecycle(_ activity: Activity<NotchHarborIslandAttributes>) {
        stateObservationTask?.cancel()
        stateObservationTask = Task { @MainActor [weak self] in
            for await newState in activity.activityStateUpdates {
                guard let self else { return }
                guard self.currentActivity?.id == activity.id else { return }
                if newState == .dismissed || newState == .ended {
                    self.currentActivity = nil
                    self.isActivityActive = false
                    self.stopAnimationTimer()
                    if Defaults[.nativeDynamicIslandEnabled] {
                        self.statusDescription = "系统已收起（有动态将自动上岛）"
                    }
                    break
                }
            }
        }
    }

    private func pushState(
        _ state: NotchHarborIslandContentState,
        to activity: Activity<NotchHarborIslandAttributes>,
        force: Bool
    ) {
        let alert = pendingAlertConfiguration(for: state)
        if alert == nil, let publishedState, IslandRefreshPolicy.sameContent(state, publishedState) {
            scheduledPushTask?.cancel()
            scheduledPushTask = nil
            armAnimationClockIfNeeded()
            return
        }

        // 等待审批、完成等状态仅在切换时立即送达，持续状态中的细节仍合并节流。
        let urgentTransition = (state.activityID != publishedState?.activityID || state.urgency != publishedState?.urgency)
            && (state.urgency.requiresIntervention || state.urgency == .done)
        let isUrgent = force || alert != nil || urgentTransition
        let elapsed = Date().timeIntervalSince(lastPushAt)
        if !isUrgent && elapsed < minRoutinePushInterval {
            let delay = max(0.08, minRoutinePushInterval - elapsed)
            // The task reads current sources when it fires. A burst needs one deadline.
            guard scheduledPushTask == nil else { return }
            scheduledPushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.scheduledPushTask = nil
                self.syncDemand(allowStart: false, force: false)
            }
            return
        }
        scheduledPushTask?.cancel()
        scheduledPushTask = nil

        var stateToSend = state
        if state.urgency.isBusy && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animPhase = (animPhase + 1) % 240
            stateToSend.animPhase = animPhase
            if state.kind == .agent {
                stateToSend.orbTransitionSeconds = animationInterval(for: state, ticks: 0)
            }
        }
        publishedState = stateToSend
        lastPushAt = Date()
        resetAnimationClock()
        let status = "运行中 · \(statusModuleTag(stateToSend))"
        if statusDescription != status { statusDescription = status }

        enqueueUpdate(stateToSend, to: activity, alert: alert)
    }

    private func enqueueUpdate(
        _ stateToSend: NotchHarborIslandContentState,
        to activity: Activity<NotchHarborIslandAttributes>,
        alert: AlertConfiguration?
    ) {
        // 保留每条提醒，普通状态只保留最新值；更新进行中到达的事件不会互相覆盖。
        if let alert {
            pendingAlertPayloads.append((activity: activity, state: stateToSend, alert: alert))
        }
        pendingUpdatePayload = (activity: activity, state: stateToSend)
        guard !isPushingUpdate else { return }
        isPushingUpdate = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isPushingUpdate = false }
            while true {
                if !self.pendingAlertPayloads.isEmpty {
                    let next = self.pendingAlertPayloads.removeFirst()
                    guard self.currentActivity?.id == next.activity.id,
                          next.activity.activityState == .active else { continue }
                    await next.activity.update(
                        ActivityContent(state: next.state, staleDate: nil),
                        alertConfiguration: next.alert
                    )
                    if let pending = self.pendingUpdatePayload,
                       pending.activity.id == next.activity.id,
                       IslandRefreshPolicy.sameContent(pending.state, next.state) {
                        self.pendingUpdatePayload = nil
                    }
                } else if let next = self.pendingUpdatePayload {
                    self.pendingUpdatePayload = nil
                    guard self.currentActivity?.id == next.activity.id,
                          next.activity.activityState == .active else { continue }
                    await next.activity.update(ActivityContent(state: next.state, staleDate: nil))
                } else {
                    break
                }
            }
        }
    }

    private func pruneStrayActivities(keeping keepID: String) {
        let extras = Activity<NotchHarborIslandAttributes>.activities.filter { $0.id != keepID }
        guard !extras.isEmpty else { return }
        Task {
            for extra in extras {
                await extra.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func endAllActivities() async {
        scheduledPushTask?.cancel()
        scheduledPushTask = nil
        stopAnimationTimer()
        publishedState = nil
        pendingUpdatePayload = nil
        pendingAlertPayloads.removeAll()
        stateObservationTask?.cancel()
        stateObservationTask = nil
        for old in Activity<NotchHarborIslandAttributes>.activities {
            await old.end(nil, dismissalPolicy: .immediate)
        }
        currentActivity = nil
        isActivityActive = false
    }

    private func pendingAlertConfiguration(for state: NotchHarborIslandContentState) -> AlertConfiguration? {
        if state.kind == .agent && !Defaults[.nativeDynamicIslandAgentAlerts] { return nil }
        if state.kind == .weather && !Defaults[.notchWeatherWarningPopups] { return nil }
        if state.kind == .calendar && (!Defaults[.notchCalendarAlerts] || !state.activityID.hasPrefix("agenda:")) {
            return nil
        }
        let now = Date()
        alertedEventKeys = alertedEventKeys.filter { now.timeIntervalSince($0.value) < 600 }

        var titleText: String?
        var bodyText: String?
        var key: String?

        if state.kind == .agent {
            switch state.urgency {
            case .approval:
                titleText = "\(state.brand.shortBrandTitle) 请求审批"
                bodyText = state.subtitle.isEmpty ? state.title : "\(state.title)：\(state.subtitle)"
                key = "\(state.activityID):approval:\(state.approvalRequestID ?? "")"
            case .attention:
                titleText = "\(state.brand.shortBrandTitle) 等待确认"
                bodyText = state.subtitle.isEmpty ? state.title : "\(state.title)：\(state.subtitle)"
                key = "\(state.activityID):attention"
            case .done:
                titleText = "\(state.brand.shortBrandTitle) 已完成"
                bodyText = state.subtitle.isEmpty ? state.title : "\(state.title)：\(state.subtitle)"
                key = "\(state.activityID):done"
            default:
                break
            }
        } else if state.kind == .weather && state.urgency.requiresIntervention {
            titleText = "气象预警"
            bodyText = "\(state.title) · \(state.subtitle)"
            key = "\(state.activityID):weather"
        } else if state.kind == .calendar && state.urgency.requiresIntervention {
            titleText = "日程提醒"
            bodyText = "\(state.title) · \(state.subtitle)"
            key = "\(state.activityID):calendar"
        }

        guard let titleText, let bodyText, let key, alertedEventKeys[key] == nil else {
            return nil
        }
        alertedEventKeys[key] = now
        return AlertConfiguration(
            title: LocalizedStringResource(stringLiteral: titleText),
            body: LocalizedStringResource(stringLiteral: bodyText),
            sound: .default
        )
    }
    #endif

    // MARK: - 灵动岛动态效果时钟（按状态低频推进）与 TTL 自动收回调度

    private func resetAnimationClock() {
        stopAnimationTimer()
        idleTicks = 0
        armAnimationClockIfNeeded()
    }

    #if ENABLE_MACOS_NATIVE_ISLAND
    private func animationInterval(for state: NotchHarborIslandContentState, ticks: Int) -> TimeInterval? {
        if displayLocked && !GlanceLockMonitor.isScreenActuallyLocked() {
            displayLocked = false
        }
        let info = ProcessInfo.processInfo
        let saving = info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
        return IslandRefreshPolicy.nextTick(
            for: state, idleTicks: ticks,
            visible: !isSystemSuspended && !displayLocked && !displayAsleep,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, savingPower: saving
        )
    }
    #endif

    private func armAnimationClockIfNeeded() {
        #if ENABLE_MACOS_NATIVE_ISLAND
        guard animationTimer == nil, let state = publishedState,
              currentActivity?.activityState == .active,
              isModePermitted, Defaults[.nativeDynamicIslandEnabled],
              let delay = animationInterval(for: state, ticks: idleTicks) else { return }
        let timer = Timer(fire: Date().addingTimeInterval(delay), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.advanceIslandAnimation() }
        }
        timer.tolerance = state.kind == .agent ? 0.06 : min(1, delay * 0.15)
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        #endif
    }

    private func advanceIslandAnimation() {
        animationTimer = nil
        #if ENABLE_MACOS_NATIVE_ISLAND
        guard !isSystemSuspended, !displayLocked, !displayAsleep, isModePermitted,
              Defaults[.nativeDynamicIslandEnabled],
              let activity = currentActivity, activity.activityState == .active,
              var state = publishedState else { return }
        defer { armAnimationClockIfNeeded() }
        guard !isPushingUpdate, scheduledPushTask == nil, pendingAgentDismissTask == nil else { return }
        // Reuse the last approved presentation. A decorative tick must not
        // re-read transcripts, mutate alert state or recalculate the calendar.
        idleTicks = min(6, idleTicks + 1)
        guard let interval = animationInterval(for: state, ticks: idleTicks) else { return }
        animPhase = (animPhase + 1) % 240
        state.animPhase = animPhase
        if state.kind == .agent { state.orbTransitionSeconds = interval }
        publishedState = state
        enqueueUpdate(state, to: activity, alert: nil)
        #endif
    }

    private func stopAnimationTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    private func scheduleTransientExpiry(until expiry: Date?) {
        if transientExpiryTask != nil, expiry == scheduledExpiry { return }
        scheduledExpiry = expiry
        transientExpiryTask?.cancel()
        transientExpiryTask = nil
        guard let expiry else { return }
        let waitSeconds = max(0.2, expiry.timeIntervalSinceNow + 0.18)
        transientExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard !Task.isCancelled, let self else { return }
            self.transientExpiryTask = nil
            self.scheduledExpiry = nil
            self.syncDemand(allowStart: false, force: true)
        }
    }

    // MARK: - 全模块状态仲裁与构建（绝不将播放页推上原生灵动岛）

    private struct DesiredDecision {
        let state: NotchHarborIslandContentState
        let shouldBeActive: Bool
        let nextExpiry: Date?
    }

    private enum QueuedIslandNotification {
        case weather(IslandActivity)
        case calendarActivity(IslandActivity)

        var id: String {
            switch self {
            case .weather(let item): return item.id
            case .calendarActivity(let item): return item.id
            }
        }

        var kind: NativeIslandKind {
            switch self {
            case .weather: return .weather
            case .calendarActivity: return .calendar
            }
        }

        var symbolName: String {
            switch self {
            case .weather(let item):
                let t = item.title + " " + item.detail
                if t.contains("寒潮") { return "snowflake" }
                if t.contains("暴雪") || t.contains("大雪") { return "cloud.snow.fill" }
                if t.contains("台风") { return "hurricane" }
                if t.contains("暴雨") || t.contains("雨") { return "cloud.heavyrain.fill" }
                if t.contains("雷电") || t.contains("雷雨") { return "cloud.bolt.rain.fill" }
                if t.contains("大风") { return "wind" }
                if t.contains("高温") { return "thermometer.sun.fill" }
                if t.contains("大雾") || t.contains("浓雾") { return "cloud.fog.fill" }
                return "exclamationmark.triangle.fill"
            case .calendarActivity:
                return "calendar"
            }
        }

        var shortLabel: String {
            switch self {
            case .weather: return "气象预警"
            case .calendarActivity: return "日程提醒"
            }
        }

        var title: String {
            switch self {
            case .weather(let item):
                return item.title.replacingOccurrences(of: "预警信号", with: "预警").islandClipped(16)
            case .calendarActivity(let item):
                return item.title.islandClipped(16)
            }
        }

        @MainActor var subtitle: String {
            switch self {
            case .weather(let item):
                return item.detail.islandClipped(26)
            case .calendarActivity(let item):
                return item.detail.islandClipped(26)
            }
        }
    }

    private func collectQueuedNotifications(
        unified: UnifiedActivities,
        nonMusicAlerts: [IslandActivity],
        now: Date
    ) -> [QueuedIslandNotification] {
        var queued: [QueuedIslandNotification] = []
        var seen: Set<String> = []
        for alert in nonMusicAlerts where alert.kind == "weather-warning" && Defaults[.notchWeatherWarningPopups] {
            // 只有在真正展示过并超过展示时长后才过期，运行中排队时保持待查看
            if let firstShown = weatherWarningShownAt[alert.id],
               firstShown.addingTimeInterval(weatherWarningDisplayDuration) <= now {
                _ = unified.consumeWeatherPopup(alert.id)
                weatherWarningShownAt.removeValue(forKey: alert.id)
                continue
            }
            if seen.insert(alert.id).inserted {
                queued.append(.weather(alert))
            }
        }
        // The calendar manager schedules each enabled lead exactly once. A second
        // look-ahead on the displayed day would bypass disabled leads and duplicate alerts.
        for alert in nonMusicAlerts where alert.kind == "calendar" {
            guard (Defaults[.notchCalendarAlerts] || alert.id.hasPrefix("agenda:preview-")),
                  alert.expires > now.timeIntervalSince1970,
                  !dismissedCalendarEventIDs.contains(alert.id) else { continue }
            if seen.insert(alert.id).inserted {
                queued.append(.calendarActivity(alert))
            }
        }
        return queued
    }

    private func evaluateDesiredState() -> DesiredDecision {
        let now = Date()
        let unified = UnifiedActivities.shared

        trackAgentCompletions(from: unified, now: now)

        // 0. 面容解锁实时状态（扫描中 / 已解锁 / 失败）优先上原生灵动岛
        let facePhase = GlanceOverlayController.shared.phase
        if facePhase == .scanning || facePhase == .success || facePhase == .failure {
            return DesiredDecision(
                state: buildFaceUnlockState(phase: facePhase, now: now),
                shouldBeActive: true,
                nextExpiry: facePhase == .scanning ? nil : now.addingTimeInterval(3.2)
            )
        }

        // 1. 收集当前所有可见 Agent 与排队通知（气象预警、临近日程等均可排队并在岛内切换查看）
        let nonMusicAlerts = unified.proactiveAlerts.filter { $0.kind != "music" }
        let visiblePool = collectVisibleAgents(unified: unified, nonMusicAlerts: nonMusicAlerts, now: now)
        let queuedNotifications = collectQueuedNotifications(unified: unified, nonMusicAlerts: nonMusicAlerts, now: now)

        if let focusedID = focusedAgentID,
           !visiblePool.contains(where: { $0.id == focusedID }),
           !queuedNotifications.contains(where: { $0.id == focusedID }) {
            focusedAgentID = nil
        }
        let focusedCandidate = focusedAgentID.flatMap { id in visiblePool.first(where: { $0.id == id }) }
        let focusedNotification = focusedAgentID.flatMap { id in queuedNotifications.first(where: { $0.id == id }) }

        // 1.1 实时 Agent 审批 / 待输入（仅当用户未手动切到其他条目，或该审批是用户切换之后新到达的，才自动抢占焦点）
        if let urgent = nonMusicAlerts.first(where: {
            $0.hasPendingAgentApproval || $0.progress?.islandPhase == .waitingForInput
        }) {
            let urgentObserved = urgent.progress?.observedAt ?? 0
            let hasOtherFocus = (focusedCandidate != nil && focusedCandidate?.id != urgent.id) || focusedNotification != nil
            let userSwitchedAfterUrgent = hasOtherFocus && focusedAgentSetAt.timeIntervalSince1970 > urgentObserved + 0.5
            if !userSwitchedAfterUrgent {
                return DesiredDecision(
                    state: buildActivityState(for: urgent, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                    shouldBeActive: true,
                    nextExpiry: nil
                )
            }
        }

        // 2. 测试通知（设置页一键验收）
        if let exp = testNotificationExpiresAt {
            if exp > now {
                return DesiredDecision(state: buildTestNotificationState(), shouldBeActive: true, nextExpiry: exp)
            } else {
                testNotificationExpiresAt = nil
            }
        }

        // 3. 浮窗模式下，非音乐系统通知 HUD（音量 / 亮度 / 背光 / 麦克风）
        if let hudExp = hudTransientUntil {
            if hudExp > now, let hudState = buildHUDState(now: now) {
                return DesiredDecision(state: hudState, shouldBeActive: true, nextExpiry: hudExp)
            } else if hudExp <= now {
                hudTransientUntil = nil
            }
        }

        // 3.5 用户手动切换查看排队中的通知（气象预警 / 日程提醒）
        if let notif = focusedNotification {
            switch notif {
            case .weather(let weatherAlert):
                let firstShown = weatherWarningShownAt[weatherAlert.id] ?? now
                if weatherWarningShownAt[weatherAlert.id] == nil {
                    weatherWarningShownAt[weatherAlert.id] = firstShown
                }
                let expiry = firstShown.addingTimeInterval(weatherWarningDisplayDuration)
                return DesiredDecision(
                    state: buildActivityState(for: weatherAlert, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                    shouldBeActive: true,
                    nextExpiry: expiry
                )
            case .calendarActivity(let alert):
                return calendarDecision(alert, now: now, agents: visiblePool, queued: queuedNotifications)
            }
        }

        // 4. 正在活跃运行的 Agent 会话 & 用户手动焦点切换（完全尊重用户点击的焦点，不再切回去）
        let wingAgent = unified.wingActivity.flatMap { isNonMusicAgent($0) ? $0 : nil }
        let primaryAgent = unified.primary.flatMap { isNonMusicAgent($0) ? $0 : nil }
        let busyAgent = visiblePool.first { $0.progress?.islandPhase?.isTerminal == false }

        if let focused = focusedCandidate {
            lastAutoFocusedAgentID = focused.id
            let isLive = focused.progress?.islandPhase?.isTerminal == false && focused.kind != "agent-completion"
            let exp: Date? = isLive ? nil : completionExpiryDate(for: focused, now: now)
            return DesiredDecision(
                state: buildActivityState(for: focused, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                shouldBeActive: true,
                nextExpiry: exp
            )
        }

        // 若上次自动聚焦的 Agent 仍在活跃运行，则优先保持锁定，避免多会话轮询抖动导致焦点来回跳变
        let stickyAutoAgent = lastAutoFocusedAgentID.flatMap { id in
            visiblePool.first { $0.id == id && $0.progress?.islandPhase?.isTerminal == false }
        }
        if let agentFocus = stickyAutoAgent ?? wingAgent ?? primaryAgent ?? busyAgent {
            lastAutoFocusedAgentID = agentFocus.id
            return DesiredDecision(
                state: buildActivityState(for: agentFocus, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                shouldBeActive: true,
                nextExpiry: nil
            )
        }

        // 6. 刚完成的 Agent 通知暂留
        if let completionAlert = nonMusicAlerts.first(where: {
            !dismissedCompletionIDs.contains($0.id) &&
            ($0.kind == "agent-completion" || $0.kind == "agent-quota-reset" || $0.kind == "agent")
        }) {
            let exp = completionExpiryDate(for: completionAlert, now: now)
            return DesiredDecision(
                state: buildActivityState(for: completionAlert, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                shouldBeActive: true,
                nextExpiry: exp
            )
        }
        if let localDone = localAgentCompletionNotices.values
            .filter({ $0.expiresAt > now && !dismissedCompletionIDs.contains($0.item.id) })
            .sorted(by: { $0.expiresAt > $1.expiresAt })
            .first {
            return DesiredDecision(
                state: buildActivityState(for: localDone.item, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                shouldBeActive: true,
                nextExpiry: localDone.expiresAt
            )
        }

        // 7. 排队通知自动出队：无活跃 Agent 时依次展示气象预警 / 临近日程
        if let nextNotif = queuedNotifications.first {
            switch nextNotif {
            case .weather(let weatherAlert):
                let firstShown = weatherWarningShownAt[weatherAlert.id] ?? now
                if weatherWarningShownAt[weatherAlert.id] == nil {
                    weatherWarningShownAt[weatherAlert.id] = firstShown
                }
                let expiry = firstShown.addingTimeInterval(weatherWarningDisplayDuration)
                if expiry > now {
                    return DesiredDecision(
                        state: buildActivityState(for: weatherAlert, pinned: .auto, visibleAgents: visiblePool, queuedNotifications: queuedNotifications),
                        shouldBeActive: true,
                        nextExpiry: expiry
                    )
                } else {
                    _ = unified.consumeWeatherPopup(weatherAlert.id)
                    weatherWarningShownAt.removeValue(forKey: weatherAlert.id)
                }
            case .calendarActivity(let alert):
                return calendarDecision(alert, now: now, agents: visiblePool, queued: queuedNotifications)
            }
        }

        // 9. 瞬态电池 / 文件架 / 剪贴板提示（耳机弹窗与音乐播放均不由原生灵动岛托管）
        if let batExp = batteryTransientUntil {
            if batExp > now {
                return DesiredDecision(state: buildBatteryState(pinned: .auto), shouldBeActive: true, nextExpiry: batExp)
            } else {
                batteryTransientUntil = nil
            }
        }
        if let shelfExp = shelfTransientUntil {
            if shelfExp > now, Defaults[.boringShelf], let shelfState = buildShelfState(pinned: .auto) {
                return DesiredDecision(state: shelfState, shouldBeActive: true, nextExpiry: shelfExp)
            } else if shelfExp <= now {
                shelfTransientUntil = nil
            }
        }
        if let copy = clipboardReceipt {
            let expiry = copy.date.addingTimeInterval(5)
            if expiry > now, let clipState = buildClipboardState(pinned: .auto) {
                return DesiredDecision(state: clipState, shouldBeActive: true, nextExpiry: expiry)
            }
            clipboardReceipt = nil
        }

        // 10. 无活跃动态时立即收起，不保留待机岛
        return DesiredDecision(state: buildIdleSummaryState(), shouldBeActive: false, nextExpiry: nil)
    }

    private func isNonMusicAgent(_ item: IslandActivity) -> Bool {
        item.kind == "agent" || item.kind == "agent-reply-generating"
    }

    private func canonicalAgentIdentity(for item: IslandActivity) -> String? {
        guard let raw = (item.conversationID ?? item.sessionID)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let brand = NativeIslandAgentBrand(source: item.source).rawValue
        return "\(brand)|\(raw.lowercased())"
    }

    private func collectVisibleAgents(
        unified: UnifiedActivities,
        nonMusicAlerts: [IslandActivity],
        now: Date
    ) -> [IslandActivity] {
        var result: [IslandActivity] = []
        var seenIDs: Set<String> = []
        var seenCanonical: Set<String> = []
        let candidates = nonMusicAlerts.filter { isNonMusicAgent($0) && !dismissedCompletionIDs.contains($0.id) }
            + unified.activities.filter { $0.kind == "agent" }
            + localAgentCompletionNotices.values
                .filter { $0.expiresAt > now && !dismissedCompletionIDs.contains($0.item.id) }
                .sorted(by: { $0.expiresAt > $1.expiresAt })
                .map(\.item)
        for item in candidates where !seenIDs.contains(item.id) {
            if item.progress?.islandPhase?.isTerminal == true || item.kind == "agent-completion" {
                let exp = completionExpiryDate(for: item, now: now)
                if exp <= now { continue }
            }
            if let key = canonicalAgentIdentity(for: item), !seenCanonical.insert(key).inserted {
                continue
            }
            // 若该条目缺少会话 ID（如桌面审批兜底或 PTY 包装器），且同品牌已存在匹配项目/标题的活跃会话，则折叠去重
            if canonicalAgentIdentity(for: item) == nil {
                let brand = NativeIslandAgentBrand(source: item.source)
                let itemObs = item.progress?.observedAt ?? 0
                let isDuplicateFallback = result.contains { existing in
                    guard NativeIslandAgentBrand(source: existing.source) == brand else { return false }
                    let sameDetail = !item.detail.isEmpty && existing.detail == item.detail
                    let sameTitle = !(item.sessionTitle ?? "").isEmpty && existing.sessionTitle == item.sessionTitle
                    let closeInTime = abs((existing.progress?.observedAt ?? 0) - itemObs) <= 90
                    return (sameDetail || sameTitle || brand == .doubao) && closeInTime
                }
                if isDuplicateFallback { continue }
            }
            seenIDs.insert(item.id)
            result.append(item)
        }
        let activeIDs = Set(result.map(\.id))
        stableAgentOrder.removeAll { !activeIDs.contains($0) }
        for item in result where !stableAgentOrder.contains(item.id) {
            stableAgentOrder.append(item.id)
        }
        let orderIndex = Dictionary(uniqueKeysWithValues: stableAgentOrder.enumerated().map { ($1, $0) })
        result.sort { lhs, rhs in
            (orderIndex[lhs.id] ?? Int.max) < (orderIndex[rhs.id] ?? Int.max)
        }
        return result
    }

    private func completionExpiryDate(for item: IslandActivity, now: Date) -> Date {
        if let record = localAgentCompletionNotices[item.id] {
            return record.expiresAt
        }
        let anchor: Date = {
            if let obs = item.progress?.observedAt, obs > 0 {
                return Date(timeIntervalSince1970: obs)
            }
            if item.expires > now.timeIntervalSince1970 {
                return Date(timeIntervalSince1970: item.expires)
            }
            return now
        }()
        let exp = min(now.addingTimeInterval(agentCompletionRetentionSeconds), anchor.addingTimeInterval(agentCompletionRetentionSeconds))
        if exp > now {
            var completedItem = item
            if completedItem.kind == "agent" && completedItem.progress?.islandPhase?.isTerminal == true {
                completedItem.kind = "agent-completion"
            }
            localAgentCompletionNotices[item.id] = (item: completedItem, expiresAt: exp)
        }
        return exp
    }

    private func trackAgentCompletions(from unified: UnifiedActivities, now: Date) {
        localAgentCompletionNotices = localAgentCompletionNotices.filter { $0.value.expiresAt > now }
        let agentItems = unified.activities.filter { $0.kind == "agent" } + unified.completedAgentSessions

        var activeSeen = Set<String>()
        for item in agentItems {
            activeSeen.insert(item.id)
            let newUrgency = mapUrgency(item)
            if newUrgency.isBusy {
                let previous = previousAgentUrgencyByID[item.id]
                if previous?.isBusy != true && previous?.requiresIntervention != true {
                    startTimesByKey.removeValue(forKey: item.id)
                    seenStepsByKey.removeValue(forKey: item.id)
                    peakAgentProgressByKey.removeValue(forKey: item.id)
                }
                dismissedCompletionIDs.remove(item.id)
                localAgentCompletionNotices.removeValue(forKey: item.id)
            } else if let old = previousAgentUrgencyByID[item.id], old.isBusy, newUrgency == .done {
                dismissedCompletionIDs.remove(item.id)
                var finishedItem = item
                finishedItem.kind = "agent-completion"
                localAgentCompletionNotices[item.id] = (
                    item: finishedItem,
                    expiresAt: now.addingTimeInterval(agentCompletionRetentionSeconds)
                )
            } else if newUrgency == .done,
                      !dismissedCompletionIDs.contains(item.id),
                      localAgentCompletionNotices[item.id] == nil {
                let completedAt: Date = {
                    if let obs = item.progress?.observedAt, obs > 0 {
                        return Date(timeIntervalSince1970: obs)
                    }
                    return now
                }()
                let exp = completedAt.addingTimeInterval(agentCompletionRetentionSeconds)
                if exp > now {
                    var finishedItem = item
                    finishedItem.kind = "agent-completion"
                    localAgentCompletionNotices[item.id] = (item: finishedItem, expiresAt: exp)
                }
            }
            previousAgentUrgencyByID[item.id] = newUrgency
        }
        if previousAgentUrgencyByID.count > 48 {
            previousAgentUrgencyByID = previousAgentUrgencyByID.filter { activeSeen.contains($0.key) }
        }
        if peakAgentProgressByKey.count > 40 {
            peakAgentProgressByKey = peakAgentProgressByKey.filter { activeSeen.contains($0.key) }
        }
    }

    // MARK: - 语义 ThinkingOrb（完整 9 态映射）& Agent HUD 额度解析

    private func resolveOrbDesign(for item: IslandActivity, urgency: NativeIslandUrgency) -> ThinkingOrbDesign {
        let lastTool = item.progress?.recentTools?.last?.tool ?? item.progress?.lastTool
        let hasChildren = item.progress?.children.contains(where: \.active) == true
        return ThinkingOrbDesign.resolveSemantic(
            phase: item.progress?.phase,
            kind: item.kind,
            lastTool: lastTool,
            hasActiveChildren: hasChildren,
            requiresAttention: urgency.requiresIntervention,
            isTerminal: urgency == .done || urgency == .idle,
            isThinkingOnly: urgency == .thinking
        )
    }

    private func resolveQuotaLevels(for brand: NativeIslandAgentBrand) -> (Double?, Double?) {
        let now = Date().timeIntervalSince1970
        guard let provider = UnifiedActivities.shared.agentUsage.first(where: {
            AgentProviderUsage.matchesProviderID($0.id, query: brand.rawValue)
        }) else {
            return (nil, nil)
        }

        if provider.isGeminiDualPool {
            let dual = provider.geminiDualArcLevels(at: now)
            let p1 = dual.outerMajorGemini.map { min(1.0, max(0.0, $0 / 100.0)) }
            let p2 = dual.outerMinorClaudeGPT.map { min(1.0, max(0.0, $0 / 100.0)) }
            if p1 != nil || p2 != nil {
                return (p1, p2)
            }
        }

        let currentWindows = provider.windows.filter { provider.isCurrent($0, at: now) }
        if let primary = currentWindows.first {
            let p1 = min(1.0, max(0.0, primary.remaining / 100.0))
            let p2 = currentWindows.dropFirst().first.map { min(1.0, max(0.0, $0.remaining / 100.0)) }
            return (p1, p2)
        }
        return (nil, nil)
    }

    // MARK: - 各类 Activity 映射构造器

    private func buildActivityState(
        for item: IslandActivity,
        pinned: NativeIslandPinnedModule,
        visibleAgents: [IslandActivity]? = nil,
        queuedNotifications: [QueuedIslandNotification] = []
    ) -> NotchHarborIslandContentState {
        let unified = UnifiedActivities.shared
        let kind = mapKind(item)
        let brand = kind == .agent ? NativeIslandAgentBrand(source: item.source) : .generic
        let urgency = mapUrgency(item)
        let tab = targetTab(for: kind)

        let fallbackStartedAt = item.progress?.recentTools?.first?.startedAt ?? item.progress?.observedAt
        let start = startDate(for: item.id, turnStartedAt: item.progress?.turnStartedAt, observedAt: fallbackStartedAt)

        let allLiveAgents = unified.activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }
        let agentPool: [IslandActivity] = {
            if let visibleAgents, !visibleAgents.isEmpty {
                var list = visibleAgents
                if kind == .agent && !list.contains(where: { $0.id == item.id }) {
                    list.insert(item, at: 0)
                }
                return list
            }
            var list: [IslandActivity] = kind == .agent ? [item] : []
            for a in allLiveAgents where !list.contains(where: { $0.id == a.id }) {
                list.append(a)
            }
            return list
        }()

        let nonMusicAlerts = unified.proactiveAlerts.filter { $0.kind != "music" }
        let attentionCount = nonMusicAlerts.filter {
            $0.hasPendingAgentApproval || $0.progress?.islandPhase == .waitingForInput || $0.kind == "weather-warning"
        }.count

        var chipPool: [IslandActivity] = []
        var seenChipIDs: Set<String> = [item.id]
        let chipSources = agentPool + nonMusicAlerts.filter { $0.kind == "agent" } + allLiveAgents + unified.satelliteActivities(head: item)
        for candidate in chipSources {
            guard candidate.kind != "music", !seenChipIDs.contains(candidate.id) else { continue }
            if candidate.kind == "agent" || candidate.kind == "agent-completion" || candidate.hasPendingAgentApproval || candidate.progress?.islandPhase == .waitingForInput {
                seenChipIDs.insert(candidate.id)
                chipPool.append(candidate)
            }
            if chipPool.count >= 3 { break }
        }
        let sortedChipPool = chipPool.sorted { a, b in
            let aScore = (a.hasPendingAgentApproval ? 3 : (a.progress?.islandPhase == .waitingForInput ? 2 : (a.progress?.islandPhase?.isTerminal == false ? 1 : 0)))
            let bScore = (b.hasPendingAgentApproval ? 3 : (b.progress?.islandPhase == .waitingForInput ? 2 : (b.progress?.islandPhase?.isTerminal == false ? 1 : 0)))
            return aScore > bScore
        }

        var chips: [NativeIslandSecondaryChip] = sortedChipPool.map { sub in
            let subKind = mapKind(sub)
            let subBrand = subKind == .agent ? NativeIslandAgentBrand(source: sub.source) : .generic
            let subUrgency = mapUrgency(sub)
            let subOrb = resolveOrbDesign(for: sub, urgency: subUrgency)
            let subQuota = subKind == .agent ? resolveQuotaLevels(for: subBrand) : (nil, nil)
            let subTitle = (sub.sessionTitle?.isEmpty == false ? sub.sessionTitle! : sub.title).islandClipped(16)
            let subSubtitle = subKind == .agent ? compactAgentActionSummary(sub).islandClipped(28) : sub.detail.islandClipped(28)
            return NativeIslandSecondaryChip(
                id: sub.id,
                kind: subKind,
                brand: subBrand,
                title: subTitle,
                subtitle: subSubtitle,
                shortBadge: sub.kind == "headphones" ? "耳机" : subUrgency.compactLabel,
                urgency: subUrgency,
                orbDesign: subOrb,
                quotaPrimaryRemaining: subQuota.0,
                quotaSecondaryRemaining: subQuota.1,
                isAlert: sub.hasPendingAgentApproval || sub.progress?.islandPhase == .waitingForInput
            )
        }
        // 将排队中的通知（如气象预警、临近日程）追加到灵动岛底部切换胶囊，支持一键切入查看
        for notif in queuedNotifications where notif.id != item.id && !chips.contains(where: { $0.id == notif.id }) {
            if chips.count >= 3 { break }
            chips.append(
                NativeIslandSecondaryChip(
                    id: notif.id,
                    kind: notif.kind,
                    brand: .generic,
                    title: notif.title,
                    subtitle: notif.subtitle,
                    shortBadge: "排队中",
                    urgency: .attention,
                    orbDesign: .listening,
                    quotaPrimaryRemaining: nil,
                    quotaSecondaryRemaining: nil,
                    isAlert: true
                )
            )
        }

        // Only an active task can supply live steps. Approvals, questions and
        // completion summaries own their own rows even if the file watcher lags.
        let watchSnapshot = kind == .agent && urgency.isBusy
            ? NativeAgentStepWatcher.shared.snapshot(for: brand, sessionID: item.sessionID,
                                                     conversationID: item.conversationID, progress: item.progress)
            : nil
        let liveLines = kind == .agent
            ? IslandAgentProgress.lines(snapshot: watchSnapshot, progress: item.progress, urgency: urgency)
            : []
        let quota = kind == .agent ? resolveQuotaLevels(for: brand) : (nil, nil)
        let orb = resolveOrbDesign(for: item, urgency: urgency)
        let statusLabel: String = {
            if kind != .agent { return urgency.compactLabel }
            if urgency.isBusy {
                if watchSnapshot?.stuckLoopWarning != nil { return "连续失败" }
                if watchSnapshot?.isCompacting == true { return "压缩上下文" }
            }
            switch urgency {
            case .approval: return "等待审批"
            case .attention: return "等待确认"
            case .done: return "已完成"
            case .idle: return "待命中"
            case .playing: return "活跃中"
            case .runningTool: return "执行中"
            case .thinking: return orb == .breathing ? "思考中" : orb.chineseLabel
            }
        }()
        let toolText = kind == .agent ? (watchSnapshot?.latestStep?.verb ?? formattedToolSummary(for: item)) : ""
        let contextText: String = {
            guard kind == .agent, let tokens = item.progress?.tokenUsage, tokens.total > 0 else { return "" }
            let total = tokens.total
            if total >= 1_000_000 {
                return String(format: "上下文 %.1fM", Double(total) / 1_000_000.0)
            } else if total >= 1_000 {
                let k = Double(total) / 1_000.0
                return k >= 100 ? "上下文 \(Int(k.rounded()))K" : String(format: "上下文 %.1fK", k)
            }
            return "上下文 \(total)"
        }()
        let quotaOnlyText: String = {
            guard kind == .agent else { return "" }
            let nowTs = Date().timeIntervalSince1970
            if let provider = UnifiedActivities.shared.agentUsage.first(where: {
                AgentProviderUsage.matchesProviderID($0.id, query: brand.rawValue)
            }), provider.isGeminiDualPool {
                let dual = provider.geminiDualArcLevels(at: nowTs)
                let g = dual.innerMajorGemini ?? dual.outerMajorGemini
                let c = dual.innerMinorClaudeGPT ?? dual.outerMinorClaudeGPT
                if let g, let c {
                    return "额度 G \(Int(g.rounded()))% / C \(Int(c.rounded()))%"
                } else if let g {
                    return "周额度 \(Int(g.rounded()))%"
                }
            }
            if let q = quota.0 {
                return "额度 \(Int((q * 100).rounded()))%"
            }
            return ""
        }()
        let quotaText: String = [contextText, quotaOnlyText].filter { !$0.isEmpty }.joined(separator: " · ")

        let detailTrimmed = item.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        let subtitle: String
        var badgeText = urgency.compactLabel
        var reqID: String?
        var sesID: String?

        if kind == .agent {
            title = cleanAgentTitle(for: item, brand: brand).islandClipped(24)
            subtitle = liveLines.last ?? cleanAgentSubtitle(
                for: item, urgency: urgency, statusLabel: statusLabel, toolText: toolText, detail: detailTrimmed
            ).islandClipped(64)
            if urgency == .approval, let req = unified.codexApproval(for: item) {
                reqID = req.id.uuidString
                sesID = req.sessionID.uuidString
            }
        } else if kind == .headphones, let hp = unified.headphoneAlert {
            title = hp.name.islandClipped(24)
            subtitle = headphoneSubtitle(hp)
            if let b = hp.battery {
                badgeText = "\(b)%"
            }
        } else {
            title = item.title.islandClipped(24)
            subtitle = (detailTrimmed.isEmpty ? urgency.fullLabel : detailTrimmed).islandClipped(52)
        }

        let brandGroups: [NativeIslandBrandGroup] = kind == .agent
            ? buildBrandGroups(pool: agentPool, focusedItem: item)
            : []
        let switchers: [NativeIslandAgentSwitcherItem] = (kind == .agent || kind == .weather || kind == .calendar)
            ? buildUnifiedSwitchers(agents: agentPool, queuedNotifications: queuedNotifications, focusedID: item.id)
            : []

        let encodedID = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let totalConcurrentAgents = Set(
            allLiveAgents.map(\.id) + agentPool.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }.map(\.id)
        ).count
        let steps = max(stepCount(for: item), watchSnapshot?.totalStepCount ?? 0)
        let agentProgressFraction: Double? = {
            guard kind == .agent else { return nil }
            if urgency == .done {
                peakAgentProgressByKey[item.id] = 1.0
                return 1.0
            }
            if urgency == .idle {
                return nil
            }
            if let todo = watchSnapshot?.todoProgress, todo.total > 0 {
                let todoRatio = max(0.12, min(0.95, Double(todo.completed) / Double(todo.total)))
                let monotonic = min(0.95, max(todoRatio, peakAgentProgressByKey[item.id] ?? 0))
                peakAgentProgressByKey[item.id] = monotonic
                return monotonic
            }
            let recentTools = item.progress?.recentTools ?? []
            let completionRatio: Double = {
                guard !recentTools.isEmpty else { return 0 }
                let completed = recentTools.filter(\.returned).count
                return Double(completed) / Double(recentTools.count)
            }()
            let raw: Double
            switch urgency {
            case .approval, .attention:
                raw = max(0.58, min(0.90, 0.52 + Double(steps) * 0.06 + completionRatio * 0.14))
            case .runningTool:
                raw = min(0.92, 0.34 + 0.44 * (1.0 - exp(-Double(max(1, steps)) * 0.32)) + completionRatio * 0.14)
            case .thinking:
                raw = min(0.52, 0.18 + 0.08 * Double(min(steps, 3)) + completionRatio * 0.12)
            case .playing:
                raw = 0.45
            case .done, .idle:
                return nil
            }
            let monotonic = min(0.94, max(raw, peakAgentProgressByKey[item.id] ?? 0))
            peakAgentProgressByKey[item.id] = monotonic
            return monotonic
        }()
        let actionLogs = kind == .agent && liveLines.isEmpty ? [subtitle.islandClipped(46)] : liveLines
        return NotchHarborIslandContentState(
            activityID: item.id,
            targetTab: tab,
            kind: kind,
            brand: brand,
            urgency: urgency,
            title: title,
            subtitle: subtitle,
            currentToolName: toolText,
            statusSummaryLabel: statusLabel,
            quotaBadgeText: quotaText,
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: item.symbol,
            startDate: start,
            activeCount: kind == .agent ? max(totalConcurrentAgents, max(agentPool.count, 1)) : 1,
            attentionCount: attentionCount,
            stepCount: steps,
            orbDesign: orb,
            quotaPrimaryRemaining: quota.0,
            quotaSecondaryRemaining: quota.1,
            badgeValueText: badgeText,
            progressFraction: agentProgressFraction,
            approvalRequestID: reqID,
            approvalSessionID: sesID,
            actionURL: "notchharbor://workspace?tab=\(tab)&id=\(encodedID)",
            actionLabel: "打开工作台",
            pinnedModule: pinned,
            secondaryChips: (kind == .agent || switchers.count > 1) ? [] : chips,
            agentBrandGroups: brandGroups,
            agentSwitchers: switchers,
            headphonePayload: kind == .headphones ? unified.headphoneAlert.map(makeHeadphonePayload) : nil,
            recentActionLogs: actionLogs,
            animPhase: animPhase
        )
    }

    private func makeHeadphonePayload(_ hp: DeviceAlert) -> NativeIslandHeadphonePayload {
        NativeIslandHeadphonePayload(
            symbol: hp.symbol,
            status: hp.status,
            battery: hp.battery,
            leftBattery: hp.leftBattery,
            rightBattery: hp.rightBattery,
            caseBattery: hp.caseBattery,
            leftCharging: hp.leftCharging == true,
            rightCharging: hp.rightCharging == true,
            caseCharging: hp.caseCharging == true,
            isAirPods: hp.isAirPods,
            isWearing: hp.isWearing,
            isPreview: hp.isPreview
        )
    }

    private func buildHeadphoneState(_ hp: DeviceAlert, now: Date) -> NotchHarborIslandContentState {
        let badge = hp.battery.map { "\($0)%" } ?? (hp.leftBattery.map { "\($0)%" } ?? "已连接")
        return NotchHarborIslandContentState(
            activityID: "harbor:headphones:\(hp.id.uuidString)",
            targetTab: "music",
            kind: .headphones,
            brand: .generic,
            urgency: .done,
            title: hp.name.islandClipped(24),
            subtitle: headphoneSubtitle(hp),
            currentToolName: "",
            statusSummaryLabel: hp.status,
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: hp.symbol,
            startDate: now,
            activeCount: 1,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .listening,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: badge,
            progressFraction: hp.battery.map { Double($0) / 100.0 },
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: nil,
            actionLabel: nil,
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            headphonePayload: makeHeadphonePayload(hp),
            animPhase: animPhase
        )
    }

    private func buildFaceUnlockState(phase: GlanceOverlayController.Phase, now: Date) -> NotchHarborIslandContentState {
        let title: String
        let subtitle: String
        let statusLabel: String
        let urgency: NativeIslandUrgency
        let orb: ThinkingOrbDesign
        switch phase {
        case .scanning:
            title = "面容识别中"
            subtitle = "请正视屏幕摄像头"
            statusLabel = "识别中"
            urgency = .thinking
            orb = .listening
        case .success:
            title = "面容已解锁"
            subtitle = "验证通过"
            statusLabel = "已解锁"
            urgency = .done
            orb = .composing
        case .failure:
            title = "未识别到面容"
            subtitle = "请正对镜头或输入密码"
            statusLabel = "重试"
            urgency = .attention
            orb = .breathing
        default:
            title = "面容解锁"
            subtitle = "已就绪"
            statusLabel = "待命"
            urgency = .idle
            orb = .breathing
        }
        return NotchHarborIslandContentState(
            activityID: "harbor:faceunlock",
            targetTab: "agent",
            kind: .faceUnlock,
            brand: .generic,
            urgency: urgency,
            title: title,
            subtitle: subtitle,
            currentToolName: "",
            statusSummaryLabel: statusLabel,
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "faceid",
            startDate: now,
            activeCount: 1,
            attentionCount: urgency == .attention ? 1 : 0,
            stepCount: 0,
            orbDesign: orb,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: statusLabel,
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: nil,
            actionLabel: nil,
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func buildBrandGroups(pool: [IslandActivity], focusedItem: IslandActivity) -> [NativeIslandBrandGroup] {
        var orderedBrands: [NativeIslandAgentBrand] = []
        var grouped: [NativeIslandAgentBrand: [IslandActivity]] = [:]
        for item in pool {
            let b = NativeIslandAgentBrand(source: item.source)
            if grouped[b] == nil { orderedBrands.append(b) }
            grouped[b, default: []].append(item)
        }
        let focusedBrand = NativeIslandAgentBrand(source: focusedItem.source)
        return orderedBrands.prefix(3).compactMap { b in
            guard let items = grouped[b], !items.isEmpty else { return nil }
            let rep = items.first(where: { $0.id == focusedItem.id })
                ?? items.first(where: { mapUrgency($0).requiresIntervention })
                ?? items.first(where: { mapUrgency($0).isBusy })
                ?? items[0]
            let q = resolveQuotaLevels(for: b)
            return NativeIslandBrandGroup(
                brand: b,
                sessionCount: items.count,
                quotaPrimaryRemaining: q.0,
                quotaSecondaryRemaining: q.1,
                urgency: mapUrgency(rep),
                representativeActivityID: rep.id,
                isFocused: b == focusedBrand
            )
        }
    }

    private func buildUnifiedSwitchers(
        agents: [IslandActivity],
        queuedNotifications: [QueuedIslandNotification],
        focusedID: String
    ) -> [NativeIslandAgentSwitcherItem] {
        var brandCounts: [NativeIslandAgentBrand: Int] = [:]
        for item in agents {
            brandCounts[NativeIslandAgentBrand(source: item.source), default: 0] += 1
        }
        var brandSeen: [NativeIslandAgentBrand: Int] = [:]
        var items: [NativeIslandAgentSwitcherItem] = agents.map { item in
            let b = NativeIslandAgentBrand(source: item.source)
            let q = resolveQuotaLevels(for: b)
            brandSeen[b, default: 0] += 1
            let idx = (brandCounts[b] ?? 1) > 1 ? (brandSeen[b] ?? 1) : 0
            return NativeIslandAgentSwitcherItem(
                id: item.id,
                kind: .agent,
                brand: b,
                sessionIndex: idx,
                symbolName: b.taskSymbolName,
                shortLabel: b.shortBrandTitle,
                urgency: mapUrgency(item),
                quotaPrimaryRemaining: q.0,
                quotaSecondaryRemaining: q.1,
                isFocused: item.id == focusedID
            )
        }
        for notif in queuedNotifications where !items.contains(where: { $0.id == notif.id }) {
            items.append(
                NativeIslandAgentSwitcherItem(
                    id: notif.id,
                    kind: notif.kind,
                    brand: .generic,
                    sessionIndex: 0,
                    symbolName: notif.symbolName,
                    shortLabel: notif.shortLabel,
                    urgency: .attention,
                    quotaPrimaryRemaining: nil,
                    quotaSecondaryRemaining: nil,
                    isFocused: notif.id == focusedID
                )
            )
        }
        if items.count > 4 {
            var trimmed = Array(items.prefix(4))
            if !trimmed.contains(where: { $0.id == focusedID }),
               let focusedItem = items.first(where: { $0.id == focusedID }) {
                trimmed[trimmed.count - 1] = focusedItem
            }
            return trimmed
        }
        return items
    }

    private func cleanAgentTitle(for item: IslandActivity, brand: NativeIslandAgentBrand) -> String {
        var candidates = [item.sessionTitle ?? ""]
        if let convID = item.conversationID, !convID.isEmpty,
           let matched = UnifiedActivities.shared.agentSessions.first(where: {
               $0.conversationID == convID && ($0.sessionTitle?.isEmpty == false)
           })?.sessionTitle {
            candidates.append(matched)
        }
        candidates.append(item.title)
        let redundantPhrases = [
            "\(brand.shortBrandTitle) · ", "\(brand.displayName) · ",
            "\(brand.shortBrandTitle) ", "\(brand.displayName) ",
            "正在处理", "正在思考", "正在调用工具", "正在整理上下文",
            "等待审批", "等待输入", "已完成", "本轮已完成", "本轮回复结束"
        ]
        let genericTitles = Set([
            "cli", "agent", "session", "本地会话", "最近会话", "新会话", "default",
            "执行命令", "正在执行命令", "调用工具", "工具调用", "读取文件", "编辑文件", "检索代码"
        ])
        for raw in candidates {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            for phrase in redundantPhrases {
                cleaned = cleaned.replacingOccurrences(of: phrase, with: "", options: [.caseInsensitive])
            }
            cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ·-—:\n\t"))
            if !cleaned.isEmpty,
               !genericTitles.contains(cleaned.lowercased()),
               cleaned.caseInsensitiveCompare(brand.shortBrandTitle) != .orderedSame,
               cleaned.caseInsensitiveCompare(brand.displayName) != .orderedSame {
                return cleaned
            }
        }
        let projectHint = item.detail
            .components(separatedBy: " · ").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let safeHint = IslandAgentProgress.text(projectHint),
           !genericTitles.contains(projectHint.lowercased()), projectHint != "本轮回复结束" {
            return safeHint
        }
        return "\(brand.shortBrandTitle) 实时会话"
    }

    private func formattedToolSummary(for item: IslandActivity) -> String {
        guard let tool = item.progress?.recentTools?.last?.tool ?? item.progress?.lastTool else { return "" }
        return IslandAgentProgress.describe(tool).verb
    }

    private func cleanAgentSubtitle(
        for item: IslandActivity,
        urgency: NativeIslandUrgency,
        statusLabel: String,
        toolText: String,
        detail: String
    ) -> String {
        let cleanDetail = detail
            .replacingOccurrences(of: "本轮回复结束", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = Set([statusLabel, toolText, "思考中", "正在处理", "正在调用工具", "执行命令", "本地会话", "最近会话", "project"])

        if urgency == .approval || urgency == .attention {
            if let detail = IslandAgentProgress.text(cleanDetail), !generic.contains(detail) { return detail }
            return toolText.isEmpty ? "等待你的确认" : "请求操作 · \(toolText)"
        }

        if urgency == .done {
            let summary = UnifiedActivities.shared.agentCompletionSummary(for: item)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty && !generic.contains(summary) {
                return summary
            }
            if let latestSnippet = latestAgentConversationSnippet(for: item) {
                return latestSnippet
            }
            return (!cleanDetail.isEmpty && !generic.contains(cleanDetail)) ? cleanDetail : "本轮任务已完成"
        }

        if !cleanDetail.isEmpty && !generic.contains(cleanDetail) {
            return cleanDetail
        }
        return statusLabel.isEmpty ? "正在处理任务" : statusLabel
    }

    private func latestAgentConversationSnippet(for item: IslandActivity) -> String? {
        guard let source = AgentConversationSource.resolved(from: item.source),
              let id = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:)) else {
            return nil
        }
        let messages: [AgentConversationMessage]? = {
            if let snap = AgentPreviewCache.shared.snapshot(for: AgentPreviewCache.shared.key(source, id)),
               !snap.messages.isEmpty {
                return snap.messages
            }
            if source == .doubao, let cached = AgentInteraction.shared.cachedDoubaoHistory(id),
               !cached.messages.isEmpty {
                return cached.messages
            }
            return nil
        }()
        guard let latest = messages?.last(where: { $0.role == "assistant" }) ?? messages?.last else {
            return nil
        }
        let compact = stripInlineMarkdown(
            latest.text
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("```") }
                .joined(separator: " ")
        )
        return compact.isEmpty ? nil : compact
    }

    private func stripInlineMarkdown(_ text: String) -> String {
        var cleaned = text
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "### ", with: "")
            .replacingOccurrences(of: "## ", with: "")
            .replacingOccurrences(of: "# ", with: "")
        while cleaned.contains("  ") {
            cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func buildPinnedModuleState(_ module: NativeIslandPinnedModule, now: Date) -> NotchHarborIslandContentState {
        switch module {
        case .auto, .agent:
            let unified = UnifiedActivities.shared
            if let liveAgent = unified.activities.first(where: { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false })
                ?? unified.activities.first(where: { $0.kind == "agent" })
                ?? unified.completedAgentSessions.first {
                return buildActivityState(for: liveAgent, pinned: module)
            }
            return NotchHarborIslandContentState(
                activityID: "harbor:agent:standby",
                targetTab: "agent",
                kind: .agent,
                brand: .generic,
                urgency: .idle,
                title: "Agent 会话待命",
                subtitle: "暂无运行中的会话 · 在菜单栏查看配额与历史",
                currentToolName: "",
                statusSummaryLabel: "待命中",
                quotaBadgeText: "",
                thoughtSnippet: "",
                hasThought: false,
                thoughtNote: "",
                symbolName: "terminal.fill",
                startDate: now,
                activeCount: 0,
                attentionCount: 0,
                stepCount: 0,
                orbDesign: .breathing,
                quotaPrimaryRemaining: nil,
                quotaSecondaryRemaining: nil,
                badgeValueText: "待命",
                progressFraction: nil,
                approvalRequestID: nil,
                approvalSessionID: nil,
                actionURL: "notchharbor://workspace?tab=agent",
                actionLabel: "打开会话台",
                pinnedModule: module,
                secondaryChips: [],
                agentBrandGroups: [],
                agentSwitchers: [],
                animPhase: animPhase
            )
        case .shelf:
            return buildShelfState(pinned: module) ?? emptyShelfState(pinned: module, now: now)
        case .clipboard:
            return buildClipboardState(pinned: module) ?? emptyClipboardState(pinned: module, now: now)
        case .calendar:
            if let event = pinnedCalendarEvent(now: now) {
                return buildCalendarState(event: event, now: now, pinned: module)
            }
            return emptyCalendarState(pinned: module, now: now)
        case .battery:
            return buildBatteryState(pinned: module)
        }
    }

    private func buildShelfState(pinned: NativeIslandPinnedModule) -> NotchHarborIslandContentState? {
        let shelf = ShelfStateViewModel.shared
        guard Defaults[.boringShelf] else { return nil }
        let sorted = shelf.sortedItems
        guard let latest = sorted.first else { return nil }
        let count = sorted.count
        let stagedCount = sorted.lazy.filter(\.isStaged).count
        let summary: String = {
            if stagedCount > 0 {
                return "共 \(count) 项文件（含 \(stagedCount) 项剪贴板暂存）"
            }
            let others = sorted.dropFirst().prefix(2).map(\.displayName).joined(separator: "、")
            return others.isEmpty ? "已就绪，点击可打开工作台拖出使用" : "还有：\(others)".islandClipped(52)
        }()
        let symbolName: String = switch latest.kind {
        case .file: "doc.fill"
        case .text: "doc.text.fill"
        case .link: "link"
        }
        return NotchHarborIslandContentState(
            activityID: "harbor:shelf:\(latest.id.uuidString)",
            targetTab: "shelf",
            kind: .shelf,
            brand: .generic,
            urgency: .done,
            title: (latest.displayName.isEmpty ? "暂存文件" : latest.displayName).islandClipped(24),
            subtitle: summary,
            currentToolName: "",
            statusSummaryLabel: "已暂存",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: symbolName,
            startDate: latest.usageDate == .distantPast ? Date() : latest.usageDate,
            activeCount: count,
            attentionCount: 0,
            stepCount: count,
            orbDesign: .shaping,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "\(count)项",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=shelf",
            actionLabel: "打开文件架",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func emptyShelfState(pinned: NativeIslandPinnedModule, now: Date) -> NotchHarborIslandContentState {
        NotchHarborIslandContentState(
            activityID: "harbor:shelf:empty",
            targetTab: "shelf",
            kind: .shelf,
            brand: .generic,
            urgency: .idle,
            title: "文件架为空",
            subtitle: "点击打开工作台即可拖拽暂存文件、文本或链接",
            currentToolName: "",
            statusSummaryLabel: "空闲",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "tray.fill",
            startDate: now,
            activeCount: 0,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .shaping,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "0项",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=shelf",
            actionLabel: "打开文件架",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func buildClipboardState(pinned: NativeIslandPinnedModule) -> NotchHarborIslandContentState? {
        let store = ClipboardHistoryStore.shared
        guard let copy = clipboardReceipt, copy == store.latestCopy, !store.isPaused, store.isRecordingEnabled,
              let latest = store.items.first, latest.id == copy.entryID else { return nil }
        let total = store.items.count
        let title: String
        let detail: String
        if copy.selectionOnly {
            // The source row may contain private text outside the selection.
            title = "已复制所选文字"
            detail = "点击查看剪贴板"
        } else {
            switch latest.kind {
            case .text(let txt):
                let clean = latest.title.islandClipped(52)
                title = txt.url != nil ? "已复制链接" : "已复制文本"
                detail = clean.isEmpty ? "文本片段" : clean
            case .image(let img):
                title = "已复制图片 (\(img.pixelWidth)×\(img.pixelHeight))"
                let clean = img.recognizedText.map { String($0.prefix(81)).islandClipped(52) } ?? ""
                detail = clean.isEmpty ? "图片已存入历史 · 点击可再次复制" : clean
            case .files:
                let names = latest.fileDisplayNames
                title = "已复制 \(max(1, names.count)) 个文件"
                detail = names.joined(separator: "、").islandClipped(52)
            }
        }
        return NotchHarborIslandContentState(
            activityID: "harbor:clipboard:\(latest.id.uuidString)",
            targetTab: "clipboard",
            kind: .clipboard,
            brand: .generic,
            urgency: .done,
            title: title,
            subtitle: detail,
            currentToolName: "",
            statusSummaryLabel: "已复制",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "doc.on.clipboard.fill",
            startDate: latest.capturedAt,
            activeCount: total,
            attentionCount: 0,
            stepCount: total,
            orbDesign: .composing,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "✓",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: copy.selectionOnly ? "notchharbor://workspace?tab=clipboard"
                : "notchharbor://clipboard?action=copy-latest&entry=\(copy.entryID.uuidString)",
            actionLabel: copy.selectionOnly ? "查看剪贴板" : "再次复制",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func emptyClipboardState(pinned: NativeIslandPinnedModule, now: Date) -> NotchHarborIslandContentState {
        NotchHarborIslandContentState(
            activityID: "harbor:clipboard:empty",
            targetTab: "clipboard",
            kind: .clipboard,
            brand: .generic,
            urgency: .idle,
            title: "剪贴板历史为空",
            subtitle: "复制文本、截图或文件后将自动呈现在原生灵动岛",
            currentToolName: "",
            statusSummaryLabel: "空闲",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "doc.on.clipboard",
            startDate: now,
            activeCount: 0,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .composing,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "0条",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=clipboard",
            actionLabel: "打开剪贴板",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func calendarDecision(_ alert: IslandActivity, now: Date, agents: [IslandActivity],
                                  queued: [QueuedIslandNotification]) -> DesiredDecision {
        let state: NotchHarborIslandContentState
        if let event = CalendarManager.shared.deliveredAgendaEvents[alert.id], event.type.isEvent {
            state = buildCalendarState(event: event, now: now, pinned: .auto, alertID: alert.id,
                                       visibleAgents: agents, queuedNotifications: queued)
        } else {
            state = buildActivityState(for: alert, pinned: .auto, visibleAgents: agents, queuedNotifications: queued)
        }
        return DesiredDecision(state: state, shouldBeActive: true,
                               nextExpiry: Date(timeIntervalSince1970: alert.expires))
    }

    private func pinnedCalendarEvent(now: Date) -> EventModel? {
        let end = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        return CalendarManager.shared.events.first { event in
            guard !event.isAllDay, event.end > now, event.start <= end else { return false }
            switch event.type {
            case .event(.declined), .reminder(true): return false
            default: return true
            }
        }
    }

    private func buildCalendarState(
        event: EventModel,
        now: Date,
        pinned: NativeIslandPinnedModule,
        alertID: String? = nil,
        visibleAgents: [IslandActivity] = [],
        queuedNotifications: [QueuedIslandNotification] = []
    ) -> NotchHarborIslandContentState {
        let formatter = Self.hhmmFormatter
        let timeRange = "\(formatter.string(from: event.start))–\(formatter.string(from: event.end))"
        let mins = Int(ceil(event.start.timeIntervalSince(now) / 60))
        let statusTag: String
        let urgency: NativeIslandUrgency
        if event.start <= now {
            let remainMins = max(1, Int(ceil(event.end.timeIntervalSince(now) / 60)))
            if remainMins >= 60 {
                statusTag = "剩 \(remainMins / 60)h"
            } else {
                statusTag = "剩 \(remainMins)m"
            }
            urgency = .attention
        } else if mins <= 15 {
            statusTag = "\(max(1, mins))m 后"
            urgency = .attention
        } else {
            statusTag = formatter.string(from: event.start)
            urgency = .done
        }
        let loc = (event.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = loc.isEmpty ? "时间 \(timeRange)" : "\(timeRange) · \(loc)"
        let actionLink = event.url?.absoluteString ?? "notchharbor://workspace?tab=calendar"
        let actionText = event.url != nil ? "加入会议" : "查看日历"
        let todayCount = EventListView.filteredEvents(
            events: CalendarManager.shared.todaySummaryEvents,
            hideAllDay: Defaults[.hideAllDayEvents],
            hideCompleted: Defaults[.hideCompletedReminders]
        ).count

        let activityID = alertID ?? "harbor:calendar:\(event.agendaOccurrenceID)"
        let switchers = buildUnifiedSwitchers(
            agents: visibleAgents,
            queuedNotifications: queuedNotifications,
            focusedID: activityID
        )
        return NotchHarborIslandContentState(
            activityID: activityID,
            targetTab: "calendar",
            kind: .calendar,
            brand: .generic,
            urgency: alertID == nil ? urgency : .attention,
            title: event.title.islandClipped(24),
            subtitle: sub.islandClipped(52),
            currentToolName: "",
            statusSummaryLabel: statusTag,
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "calendar",
            startDate: event.start,
            activeCount: max(1, todayCount),
            attentionCount: urgency.requiresIntervention ? 1 : 0,
            stepCount: todayCount,
            orbDesign: .listening,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: statusTag,
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: actionLink,
            actionLabel: actionText,
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: switchers,
            animPhase: animPhase
        )
    }

    private func emptyCalendarState(pinned: NativeIslandPinnedModule, now: Date) -> NotchHarborIslandContentState {
        NotchHarborIslandContentState(
            activityID: "harbor:calendar:empty",
            targetTab: "calendar",
            kind: .calendar,
            brand: .generic,
            urgency: .idle,
            title: "今日暂无待办日程",
            subtitle: "点击打开工作台查看本周日程与天气概览",
            currentToolName: "",
            statusSummaryLabel: "空闲",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "calendar",
            startDate: now,
            activeCount: 0,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .breathing,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "空闲",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=calendar",
            actionLabel: "打开日历",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func buildBatteryState(pinned: NativeIslandPinnedModule) -> NotchHarborIslandContentState {
        let bat = BatteryStatusViewModel.shared
        let pct = max(0, min(100, Int(bat.levelBattery.rounded())))
        let fraction = Double(pct) / 100.0
        let urgency: NativeIslandUrgency = (!bat.isPluggedIn && pct <= 20) ? .attention : (bat.isCharging ? .playing : .done)

        let title: String
        let subtitle: String
        if bat.isCharging {
            title = "正在充电 · \(pct)%"
            subtitle = bat.timeToFullCharge > 0
                ? "预计还需 \(bat.timeToFullCharge) 分钟充满"
                : "电源已连接 · 稳定供电中"
        } else if bat.isPluggedIn {
            title = pct >= 99 ? "电池已充满 · \(pct)%" : "电源适配器供电 · \(pct)%"
            subtitle = bat.isInLowPowerMode ? "低电量模式已开启" : "已接入外接电源（未在充电）"
        } else {
            title = pct <= 20 ? "电量偏低 · \(pct)%" : "正在使用电池 · \(pct)%"
            subtitle = bat.isInLowPowerMode ? "已开启低电量模式以延长续航" : "拔出电源使用中 · 健康状态正常"
        }

        let symbol = bat.isCharging ? "bolt.fill" : (bat.isPluggedIn ? "powerplug.fill" : "battery.75percent")
        return NotchHarborIslandContentState(
            activityID: "harbor:battery",
            targetTab: "agent",
            kind: .battery,
            brand: .generic,
            urgency: urgency,
            title: title,
            subtitle: subtitle,
            currentToolName: "",
            statusSummaryLabel: "\(pct)%",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: symbol,
            startDate: Date(),
            activeCount: pct,
            attentionCount: (!bat.isPluggedIn && pct <= 20) ? 1 : 0,
            stepCount: pct,
            orbDesign: .working,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "\(pct)%",
            progressFraction: fraction,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://island?pin=auto",
            actionLabel: "返回智能",
            pinnedModule: pinned,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func buildHUDState(now: Date) -> NotchHarborIslandContentState? {
        let peek = BoringViewCoordinator.shared.sneakPeek
        guard peek.type != .music else { return nil }
        let clamped = min(1.0, max(0.0, Double(peek.value)))
        let pct = Int((clamped * 100).rounded())

        let title: String
        let symbol: String
        switch peek.type {
        case .volume:
            title = pct == 0 ? "已静音" : "系统音量"
            symbol = pct == 0 ? "speaker.slash.fill" : (pct < 40 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
        case .brightness:
            title = "屏幕亮度"
            symbol = "sun.max.fill"
        case .backlight:
            title = "键盘背光"
            symbol = "keyboard.fill"
        case .mic:
            title = pct > 0 ? "麦克风已开启" : "麦克风已静音"
            symbol = pct > 0 ? "mic.fill" : "mic.slash.fill"
        case .battery:
            return buildBatteryState(pinned: .auto)
        case .download:
            title = "文件传输"
            symbol = "arrow.down.circle.fill"
        case .music:
            return nil
        }

        return NotchHarborIslandContentState(
            activityID: "harbor:hud:\(peek.type)",
            targetTab: "agent",
            kind: .hud,
            brand: .generic,
            urgency: .playing,
            title: title,
            subtitle: "\(pct)%",
            currentToolName: "",
            statusSummaryLabel: "\(pct)%",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: peek.icon.isEmpty ? symbol : peek.icon,
            startDate: now,
            activeCount: pct,
            attentionCount: 0,
            stepCount: pct,
            orbDesign: .listening,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "\(pct)%",
            progressFraction: clamped,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: nil,
            actionLabel: nil,
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: animPhase
        )
    }

    private func buildTestNotificationState() -> NotchHarborIslandContentState {
        let quota = resolveQuotaLevels(for: testNotificationBrand)
        let qPct = Int(((quota.0 ?? 0.78) * 100).rounded())
        return NotchHarborIslandContentState(
            activityID: "harbor:test-notify:\(testNotificationBrand.rawValue)",
            targetTab: "agent",
            kind: .agent,
            brand: testNotificationBrand,
            urgency: .done,
            title: "Agent 原生通知测试",
            subtitle: "ThinkingOrbs 思考动画与 Agent HUD 额度图标工作正常",
            currentToolName: "bash → read_file",
            statusSummaryLabel: "已完成",
            quotaBadgeText: "额度 \(qPct)%",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "checkmark.circle.fill",
            startDate: startDate(for: "harbor:test-notify:\(testNotificationBrand.rawValue)", turnStartedAt: nil, observedAt: nil),
            activeCount: 1,
            attentionCount: 0,
            stepCount: 3,
            orbDesign: .composing,
            quotaPrimaryRemaining: quota.0 ?? 0.78,
            quotaSecondaryRemaining: quota.1 ?? (testNotificationBrand == .antigravity || testNotificationBrand == .gemini ? 0.92 : nil),
            badgeValueText: "完成",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=agent",
            actionLabel: "查看会话",
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [
                NativeIslandBrandGroup(
                    brand: testNotificationBrand,
                    sessionCount: 1,
                    quotaPrimaryRemaining: quota.0 ?? 0.78,
                    quotaSecondaryRemaining: quota.1 ?? (testNotificationBrand == .antigravity || testNotificationBrand == .gemini ? 0.92 : nil),
                    urgency: .done,
                    representativeActivityID: "harbor:test-notify:\(testNotificationBrand.rawValue)",
                    isFocused: true
                )
            ],
            agentSwitchers: [],
            recentActionLogs: [
                "检查灵动岛布局结构与展开区稳定性",
                "收敛全模块视觉为极简黑白层次",
                "完成编译校验并就绪展示"
            ],
            animPhase: animPhase
        )
    }

    private func encodedAlbumArtJPEG(for image: NSImage) -> Data? {
        if let cached = cachedAlbumArtImage, cached === image {
            return cachedAlbumArtJPEG
        }
        cachedAlbumArtImage = image
        let targetPx = 48
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetPx,
            pixelsHigh: targetPx,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            cachedAlbumArtJPEG = nil
            return nil
        }
        rep.size = NSSize(width: targetPx, height: targetPx)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            let srcSize = image.size
            let side = max(1, min(srcSize.width, srcSize.height))
            let srcRect = NSRect(
                x: (srcSize.width - side) / 2,
                y: (srcSize.height - side) / 2,
                width: side,
                height: side
            )
            image.draw(
                in: NSRect(x: 0, y: 0, width: targetPx, height: targetPx),
                from: srcRect,
                operation: .copy,
                fraction: 1.0
            )
        }
        NSGraphicsContext.restoreGraphicsState()

        var chosen: Data?
        for quality in [0.58, 0.42, 0.28] {
            if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               data.count <= 2200 {
                chosen = data
                break
            }
        }
        cachedAlbumArtJPEG = chosen
        return chosen
    }

    private func buildMusicState(music: MusicManager, now: Date) -> NotchHarborIslandContentState {
        let title = music.songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = music.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = music.songDuration
        let progress: Double? = (duration.isFinite && duration > 0)
            ? min(1.0, max(0.0, music.estimatedPlaybackPosition(at: now) / duration))
            : nil
        let jpeg = encodedAlbumArtJPEG(for: music.albumArt)
        return NotchHarborIslandContentState(
            activityID: "harbor:music",
            targetTab: "music",
            kind: .music,
            brand: .generic,
            urgency: music.isPlaying ? .playing : .idle,
            title: (title.isEmpty ? "正在播放" : title).islandClipped(24),
            subtitle: (artist.isEmpty ? "音乐播放中" : artist).islandClipped(40),
            currentToolName: "",
            statusSummaryLabel: music.isPlaying ? "播放中" : "已暂停",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "music.note",
            startDate: now,
            activeCount: 1,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .listening,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: music.isPlaying ? "播放" : "暂停",
            progressFraction: progress,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=music",
            actionLabel: "打开播放器",
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            albumArtJPEGData: jpeg,
            animPhase: animPhase
        )
    }

    private func buildIdleSummaryState() -> NotchHarborIslandContentState {
        let bat = Int(BatteryStatusViewModel.shared.levelBattery.rounded())
        var state = NotchHarborIslandContentState.idleDefault
        state.title = "暂无运行中任务"
        state.subtitle = "电池 \(bat)%"
        state.badgeValueText = "待机"
        state.statusSummaryLabel = "待机"
        state.pinnedModule = .auto
        state.animPhase = animPhase
        return state
    }

    // MARK: - 通用字段映射

    private func compactAgentActionSummary(_ item: IslandActivity) -> String {
        let urgency = mapUrgency(item)
        return IslandAgentProgress.lines(snapshot: nil, progress: item.progress, urgency: urgency).last
            ?? urgency.fullLabel
    }

    private func stepCount(for item: IslandActivity) -> Int {
        guard item.kind == "agent" || item.kind == "agent-reply-generating" || item.kind == "agent-completion" else {
            return max(0, item.stateCount - 1)
        }
        var seen = seenStepsByKey[item.id] ?? []
        if let tools = item.progress?.recentTools {
            for t in tools {
                if let start = item.progress?.turnStartedAt, let ts = t.startedAt, ts < start - 0.5 { continue }
                seen.insert(t.id.isEmpty ? "\(t.tool)@\(t.startedAt ?? 0)" : t.id)
            }
        }
        if seenStepsByKey.count > 40 {
            let activeKeys = Set(UnifiedActivities.shared.activities.map(\.id))
            seenStepsByKey = seenStepsByKey.filter { activeKeys.contains($0.key) || $0.key == item.id }
        }
        seenStepsByKey[item.id] = seen
        return max(seen.count, item.progress?.children.count ?? 0)
    }

    private func startDate(for id: String, turnStartedAt: Double?, observedAt: Double?) -> Date {
        if let turnStartedAt, turnStartedAt.isFinite, turnStartedAt > 1_000_000_000 {
            let exact = Date(timeIntervalSince1970: floor(turnStartedAt))
            if let old = startTimesByKey[id], exact > old {
                seenStepsByKey.removeValue(forKey: id)
                peakAgentProgressByKey.removeValue(forKey: id)
            }
            startTimesByKey[id] = exact
            return exact
        }
        if let existing = startTimesByKey[id] { return existing }
        let created = Date(timeIntervalSince1970: floor(observedAt ?? Date().timeIntervalSince1970))
        startTimesByKey[id] = created
        if startTimesByKey.count > 40 {
            startTimesByKey = startTimesByKey.filter { Date().timeIntervalSince($0.value) < 3600 }
        }
        return created
    }

    private func mapKind(_ item: IslandActivity) -> NativeIslandKind {
        switch item.kind {
        case "agent", "agent-reply-generating", "agent-completion", "agent-quota-reset":
            return .agent
        case "headphones", "headphone-lid":
            return .headphones
        case "weather-warning":
            return .weather
        case "calendar":
            return .calendar
        case "clipboard-copy":
            return .clipboard
        default:
            return .idle
        }
    }

    private func mapUrgency(_ item: IslandActivity) -> NativeIslandUrgency {
        if item.kind == "weather-warning" || item.kind == "calendar" { return .attention }
        if item.kind == "clipboard-copy" || item.kind == "headphones" || item.kind == "headphone-lid" { return .done }
        if item.kind == "agent-completion" || item.kind == "agent-quota-reset" { return .done }
        let hasActiveChildren = item.progress?.children.contains(where: \.active) == true
        let hasPendingTool = item.progress?.recentTools?.contains(where: { !$0.returned }) == true
        if let phase = item.progress?.islandPhase {
            switch phase {
            case .waitingForApproval: return .approval
            case .waitingForInput: return .attention
            case .runningTool: return .runningTool
            case .processing, .compacting: return .thinking
            case .finished:
                // 若仍有活跃子 Agent 或未返回的工具调用，绝不提前标记为“已完成”
                return (hasActiveChildren || hasPendingTool) ? .runningTool : .done
            case .failed: return .attention
            }
        }
        return .thinking
    }

    private func targetTab(for kind: NativeIslandKind) -> String {
        switch kind {
        case .agent, .battery, .hud, .faceUnlock, .idle: return "agent"
        case .shelf: return "shelf"
        case .headphones: return "music"
        case .calendar, .weather: return "calendar"
        case .clipboard: return "clipboard"
        case .music: return "music"
        }
    }

    private func statusModuleTag(_ s: NotchHarborIslandContentState) -> String {
        switch s.kind {
        case .agent: return s.brand.shortBrandTitle
        case .shelf: return "文件架"
        case .clipboard: return "剪贴板"
        case .calendar: return "日历"
        case .battery: return "电池"
        case .headphones: return "耳机"
        case .faceUnlock: return "面容"
        case .weather: return "气象"
        case .hud: return "HUD"
        case .music: return "音乐"
        case .idle: return "待命"
        }
    }

    private func headphoneSubtitle(_ hp: DeviceAlert) -> String {
        var parts: [String] = [hp.status]
        if let l = hp.leftBattery, let r = hp.rightBattery {
            parts.append("L \(l)% · R \(r)%")
        } else if let b = hp.battery {
            parts.append("电量 \(b)%")
        }
        if let c = hp.caseBattery {
            parts.append("充电盒 \(c)%")
        }
        return parts.joined(separator: " · ").islandClipped(52)
    }

    // MARK: - 启动时询问开启原生灵动岛

    func presentLaunchPromptIfNeeded() {
        guard isModePermitted, isSystemVersionSupported, isSupportedInBuild,
              Defaults[.nativeDynamicIslandPromptOnLaunch],
              !Defaults[.nativeDynamicIslandEnabled] else { return }

        DynamicEnablerPatchManager.shared.refreshStatus()
        let patchManager = DynamicEnablerPatchManager.shared

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "是否开启原生灵动岛？"
        if let targetPath = patchManager.displayPath {
            alert.informativeText = "已检测到本机 DynamicEnabler 补丁（\(targetPath)）。开启后将自动切换至边缘浮窗模式、启用 macOS 原生灵动岛扩展，并可一键启动该补丁。"
        } else {
            alert.informativeText = "开启后将自动切换至边缘浮窗模式并启用 macOS 原生灵动岛扩展，同时可选择并启动你电脑中的 DynamicEnabler 补丁。之后也可以随时在「设置 → 外观与形态」中调整。"
        }
        alert.addButton(withTitle: "开启并启动补丁")
        alert.addButton(withTitle: "仅开启灵动岛")
        alert.addButton(withTitle: "暂不开启")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "下次启动不再询问"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            Defaults[.nativeDynamicIslandPromptOnLaunch] = false
        }

        switch response {
        case .alertFirstButtonReturn:
            enableNativeIslandFromUI(launchPatch: true, promptIfPatchMissing: true)
        case .alertSecondButtonReturn:
            Defaults[.autoLaunchDynamicEnablerPatch] = false
            enableNativeIslandFromUI(launchPatch: false, promptIfPatchMissing: false)
        default:
            break
        }
    }

    func enableNativeIslandFromUI(launchPatch: Bool, promptIfPatchMissing: Bool) {
        if Defaults[.harborPresentationMode] != .floatingDock {
            Defaults[.harborPresentationMode] = .floatingDock
        }
        Defaults[.nativeDynamicIslandEnabled] = true
        setEnabled(true)
        if launchPatch {
            DynamicEnablerPatchManager.shared.launchPatch(promptIfMissing: promptIfPatchMissing)
        }
    }
}

// MARK: - DynamicEnabler 补丁自动检测与启动管理

enum DynamicEnablerDisplayMode: String, CaseIterable, Identifiable {
    case main
    case all
    case secondary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .main: "仅主屏"
        case .all: "所有屏幕"
        case .secondary: "仅副屏"
        }
    }
}

@MainActor
final class DynamicEnablerPatchManager: ObservableObject {
    static let shared = DynamicEnablerPatchManager()

    enum PatchTarget {
        case app(URL)
        case launchAgent(URL)
        case pythonScript(URL, workingDir: URL)
        case shellScript(URL, workingDir: URL)
        case executable(URL, workingDir: URL)

        var url: URL {
            switch self {
            case .app(let u), .launchAgent(let u), .pythonScript(let u, _), .shellScript(let u, _), .executable(let u, _):
                return u
            }
        }
    }

    @Published private(set) var detectedTargetURL: URL?
    @Published private(set) var isPatchRunning: Bool = false
    @Published private(set) var isLaunching: Bool = false
    @Published private(set) var lastStatusMessage: String = ""
    @Published private(set) var isAXIndicatorHidden: Bool = false
    @Published private(set) var displayMode: DynamicEnablerDisplayMode = .main
    @Published private(set) var supportsMultiDisplaySwitch: Bool = false

    private var hasRefreshedOnce: Bool = false
    private var isRefreshingStatus: Bool = false

    private init() {
        // 严禁在 singleton init（_swift_once）内同步调用 Process.waitUntilExit()：
        // waitUntilExit() 会在主线程泵送 RunLoop，容易导致并发启动任务重入 DynamicEnablerPatchManager.shared 触发 libdispatch 递归锁崩溃。
        Task { @MainActor [weak self] in
            self?.refreshStatusIfNeeded()
        }
    }

    func refreshStatusIfNeeded() {
        guard !hasRefreshedOnce else { return }
        refreshStatus()
    }

    var displayPath: String? {
        guard let url = detectedTargetURL else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    var statusSummary: String {
        if isLaunching { return "正在启动 DynamicEnabler 补丁…" }
        if !lastStatusMessage.isEmpty { return lastStatusMessage }
        if isPatchRunning {
            return displayPath.map { "补丁运行中 · \($0)" } ?? "DynamicEnabler 补丁运行中"
        }
        if let p = displayPath {
            return "已定位补丁 · \(p)"
        }
        return "未自动找到 DynamicEnabler，请点击「选择路径」"
    }

    func refreshStatus() {
        guard !isRefreshingStatus else { return }
        isRefreshingStatus = true
        defer { isRefreshingStatus = false }
        hasRefreshedOnce = true
        let target = resolvePatchTarget()
        detectedTargetURL = target?.url
        isPatchRunning = checkPatchProcessRunning()
        isAXIndicatorHidden = checkAXIndicatorHidden()
        supportsMultiDisplaySwitch = resolveDynamicEnablerScriptURL() != nil
        if let detectedMode = detectConfiguredDisplayMode() {
            displayMode = detectedMode
        }
    }

    func applyDisplayMode(_ mode: DynamicEnablerDisplayMode) {
        guard !isLaunching else { return }
        guard let scriptURL = resolveDynamicEnablerScriptURL() else {
            lastStatusMessage = "未找到 enable_dynamic_island.py，请先选择补丁路径"
            return
        }
        displayMode = mode
        isLaunching = true
        lastStatusMessage = "正在应用「\(mode.title)」并校准刘海补丁…"

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [
                scriptURL.path,
                "--enable",
                "--layout", "notch",
                "--displays", mode.rawValue,
                "--autostart"
            ]
            proc.currentDirectoryURL = scriptURL.deletingLastPathComponent()
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = outPipe
            var succeeded = false
            var tailLine = ""
            do {
                try proc.run()
                proc.waitUntilExit()
                succeeded = (proc.terminationStatus == 0)
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8) ?? ""
                tailLine = output
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .last(where: { !$0.isEmpty }) ?? ""
            } catch {
                tailLine = error.localizedDescription
            }
            let didSucceed = succeeded
            let capturedTail = tailLine
            await MainActor.run {
                let mgr = DynamicEnablerPatchManager.shared
                mgr.isLaunching = false
                mgr.refreshStatus()
                if didSucceed {
                    mgr.lastStatusMessage = "已应用「\(mode.title)」并完成灵动岛校准"
                } else {
                    mgr.lastStatusMessage = capturedTail.isEmpty ? "灵动岛校准未完成，请检查权限与日志" : capturedTail
                }
            }
        }
    }

    func setAXIndicatorHidden(_ hidden: Bool) {
        isAXIndicatorHidden = hidden
        Task.detached(priority: .userInitiated) {
            if hidden {
                _ = Self.runSync("/usr/bin/defaults", args: [
                    "write", "com.apple.liveactivitiesd", "AppAuthorizationRecords",
                    "-dict-add", "com.apple.accessibility.AXVisualSupportAgent", "-int", "0"
                ])
                _ = Self.runSync("/usr/bin/defaults", args: [
                    "-currentHost", "write", "com.apple.accessibility.AXVisualSupportAgent",
                    "NSStatusItem VisibleCC Item-0", "-bool", "false"
                ])
            } else {
                _ = Self.runSync("/usr/bin/defaults", args: [
                    "write", "com.apple.liveactivitiesd", "AppAuthorizationRecords",
                    "-dict-add", "com.apple.accessibility.AXVisualSupportAgent", "-int", "1"
                ])
                _ = Self.runSync("/usr/bin/defaults", args: [
                    "-currentHost", "delete", "com.apple.accessibility.AXVisualSupportAgent",
                    "NSStatusItem VisibleCC Item-0"
                ])
            }
            _ = Self.runSync("/usr/bin/killall", args: ["MenuBarAgent"])
            await MainActor.run {
                let mgr = DynamicEnablerPatchManager.shared
                mgr.isAXIndicatorHidden = mgr.checkAXIndicatorHidden()
                mgr.lastStatusMessage = hidden
                    ? "已隐藏蓝色「显示器使用中」指示器（若未即时消失可重启生效）"
                    : "已恢复系统蓝色控制指示器"
            }
        }
    }

    private func checkAXIndicatorHidden() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["read", "com.apple.liveactivitiesd", "AppAuthorizationRecords"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return false }
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return text.contains("\"com.apple.accessibility.AXVisualSupportAgent\" = 0")
                || text.contains("com.apple.accessibility.AXVisualSupportAgent = 0")
        } catch {
            return false
        }
    }

    @discardableResult
    func selectPatchLocation() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "选择 DynamicEnabler 补丁目录或启动文件"
        panel.message = "请选择本机 DynamicEnabler 项目文件夹、.py/.sh 脚本、.app 或 LaunchAgent .plist"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let current = detectedTargetURL {
            panel.directoryURL = current.deletingLastPathComponent()
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }

        guard panel.runModal() == .OK, let selected = panel.url else { return false }
        Defaults[.dynamicEnablerPatchPath] = selected.path
        lastStatusMessage = ""
        refreshStatus()
        return detectedTargetURL != nil
    }

    func launchPatchIfNeededSilently() {
        refreshStatus()
        guard !isPatchRunning, detectedTargetURL != nil else { return }
        launchPatch(promptIfMissing: false, force: false)
    }

    func launchPatch(promptIfMissing: Bool = true, force: Bool = false) {
        refreshStatus()
        if isPatchRunning && !force {
            lastStatusMessage = "DynamicEnabler 补丁已在运行"
            return
        }

        var target = resolvePatchTarget()
        if target == nil && promptIfMissing {
            if selectPatchLocation() {
                target = resolvePatchTarget()
            }
        }
        guard let target else {
            lastStatusMessage = "未找到 DynamicEnabler 补丁路径"
            return
        }

        detectedTargetURL = target.url
        isLaunching = true
        lastStatusMessage = "正在启动补丁…"

        switch target {
        case .app(let appURL):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, error in
                Task { @MainActor in
                    guard let self else { return }
                    self.isLaunching = false
                    if let error {
                        self.lastStatusMessage = "启动补丁失败：\(error.localizedDescription)"
                    } else {
                        self.lastStatusMessage = "已启动 \(appURL.lastPathComponent)"
                        self.isPatchRunning = true
                    }
                }
            }

        case .launchAgent(let plistURL):
            Task.detached(priority: .userInitiated) {
                let uid = getuid()
                let label = Self.readLaunchAgentLabel(from: plistURL) ?? plistURL.deletingPathExtension().lastPathComponent
                let okBootstrap = Self.runSync("/bin/launchctl", args: ["bootstrap", "gui/\(uid)", plistURL.path])
                let okKickstart = Self.runSync("/bin/launchctl", args: ["kickstart", "-k", "gui/\(uid)/\(label)"])
                try? await Task.sleep(for: .milliseconds(900))
                await MainActor.run {
                    let mgr = DynamicEnablerPatchManager.shared
                    mgr.isLaunching = false
                    mgr.isPatchRunning = mgr.checkPatchProcessRunning() || okBootstrap || okKickstart
                    mgr.lastStatusMessage = (okBootstrap || okKickstart)
                        ? "已通过 LaunchAgent 拉起 DynamicEnabler"
                        : "LaunchAgent 启动未返回成功，请检查配置"
                }
            }

        case .pythonScript(let scriptURL, let workingDir):
            if scriptURL.lastPathComponent == "enable_dynamic_island.py" {
                isLaunching = false
                applyDisplayMode(displayMode)
                return
            }
            let pythonBin = Self.resolvePythonExecutable(in: workingDir)
            let shellCmd = "cd \(Self.shellQuote(workingDir.path)) && nohup \(Self.shellQuote(pythonBin)) \(Self.shellQuote(scriptURL.path)) >/tmp/notchharbor-dynamicenabler.log 2>&1 </dev/null &"
            runElevatedShellCommand(shellCmd, label: scriptURL.lastPathComponent)

        case .shellScript(let scriptURL, let workingDir):
            let shellCmd = "cd \(Self.shellQuote(workingDir.path)) && nohup /bin/bash \(Self.shellQuote(scriptURL.path)) >/tmp/notchharbor-dynamicenabler.log 2>&1 </dev/null &"
            runElevatedShellCommand(shellCmd, label: scriptURL.lastPathComponent)

        case .executable(let binURL, let workingDir):
            let shellCmd = "cd \(Self.shellQuote(workingDir.path)) && nohup \(Self.shellQuote(binURL.path)) >/tmp/notchharbor-dynamicenabler.log 2>&1 </dev/null &"
            runElevatedShellCommand(shellCmd, label: binURL.lastPathComponent)
        }
    }

    private func runElevatedShellCommand(_ shellCmd: String, label: String) {
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            var succeeded = false
            var errText = ""
            do {
                try proc.run()
                proc.waitUntilExit()
                succeeded = (proc.terminationStatus == 0)
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                errText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                errText = error.localizedDescription
            }
            if succeeded {
                try? await Task.sleep(for: .milliseconds(1200))
            }
            let didSucceed = succeeded
            let capturedErr = errText
            await MainActor.run {
                let mgr = DynamicEnablerPatchManager.shared
                mgr.isLaunching = false
                mgr.isPatchRunning = mgr.checkPatchProcessRunning()
                if didSucceed {
                    mgr.lastStatusMessage = "已启动补丁（\(label)）"
                } else if capturedErr.contains("-128") || capturedErr.localizedCaseInsensitiveContains("cancel") {
                    mgr.lastStatusMessage = "已取消补丁授权"
                } else {
                    mgr.lastStatusMessage = "补丁启动失败，详见 /tmp/notchharbor-dynamicenabler.log"
                }
            }
        }
    }

    // MARK: - 补丁路径发现与进程检测

    private func resolvePatchTarget() -> PatchTarget? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        let customRaw = Defaults[.dynamicEnablerPatchPath].trimmingCharacters(in: .whitespacesAndNewlines)
        if !customRaw.isEmpty {
            let expanded = NSString(string: customRaw).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            if let target = inspectCandidateURL(url) {
                return target
            }
        }

        let appCandidates = [
            URL(fileURLWithPath: "/Applications/DynamicEnabler.app"),
            home.appendingPathComponent("Applications/DynamicEnabler.app")
        ]
        for appURL in appCandidates {
            if let target = inspectCandidateURL(appURL) { return target }
        }

        let dirCandidates = [
            home.appendingPathComponent("Library/Application Support/DynamicEnabler"),
            home.appendingPathComponent("DynamicEnabler"),
            home.appendingPathComponent("Downloads/DynamicEnabler"),
            home.appendingPathComponent("Desktop/DynamicEnabler"),
            home.appendingPathComponent("Documents/DynamicEnabler"),
            home.appendingPathComponent("project/DynamicEnabler"),
            home.appendingPathComponent("Projects/DynamicEnabler"),
            home.appendingPathComponent("Developer/DynamicEnabler"),
            home.appendingPathComponent("Code/DynamicEnabler"),
            home.appendingPathComponent("src/DynamicEnabler"),
            URL(fileURLWithPath: "/opt/DynamicEnabler"),
            URL(fileURLWithPath: "/usr/local/share/DynamicEnabler")
        ]
        for dir in dirCandidates {
            if let target = inspectCandidateURL(dir) { return target }
        }

        let launchAgentDirs = [
            home.appendingPathComponent("Library/LaunchAgents"),
            URL(fileURLWithPath: "/Library/LaunchAgents")
        ]
        for dir in launchAgentDirs {
            if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                if let match = entries.first(where: {
                    let name = $0.lastPathComponent.lowercased()
                    return name.hasSuffix(".plist")
                        && (name.contains("dynamicenabler")
                            || name.contains("dynamic-enabler")
                            || name == "local.dynamic-island.autostart.plist")
                }) {
                    return .launchAgent(match)
                }
            }
        }

        let binCandidates = [
            URL(fileURLWithPath: "/opt/homebrew/bin/dynamic-enabler"),
            URL(fileURLWithPath: "/usr/local/bin/dynamic-enabler"),
            home.appendingPathComponent(".local/bin/dynamic-enabler")
        ]
        for bin in binCandidates {
            if let target = inspectCandidateURL(bin) { return target }
        }

        return nil
    }

    private func inspectCandidateURL(_ url: URL) -> PatchTarget? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        let ext = url.pathExtension.lowercased()
        if ext == "app" { return .app(url) }
        if !isDir.boolValue {
            let parent = url.deletingLastPathComponent()
            if ext == "plist" { return .launchAgent(url) }
            if ext == "py" { return .pythonScript(url, workingDir: parent) }
            if ext == "sh" || ext == "zsh" || ext == "command" { return .shellScript(url, workingDir: parent) }
            if fm.isExecutableFile(atPath: url.path) { return .executable(url, workingDir: parent) }
            return nil
        }

        // 目录内按优先级自动匹配入口文件
        if let contents = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
            if let app = contents.first(where: { $0.pathExtension.lowercased() == "app" }) {
                return .app(app)
            }
            let preferredNames = [
                "enable_dynamic_island.py",
                "enable.py", "main.py", "dynamic_enabler.py", "DynamicEnabler.py",
                "run.py", "patch.py", "cli.py",
                "start.sh", "run.sh", "enable.sh", "patch.sh"
            ]
            for name in preferredNames {
                let candidate = url.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path), let found = inspectCandidateURL(candidate) {
                    return found
                }
            }
            let pyFiles = contents.filter { $0.pathExtension.lowercased() == "py" && !$0.lastPathComponent.hasPrefix("test_") }
            if pyFiles.count == 1, let only = pyFiles.first {
                return .pythonScript(only, workingDir: url)
            }
            let shFiles = contents.filter { ["sh", "zsh", "command"].contains($0.pathExtension.lowercased()) }
            if shFiles.count == 1, let only = shFiles.first {
                return .shellScript(only, workingDir: url)
            }
        }
        return nil
    }

    private func resolveDynamicEnablerScriptURL() -> URL? {
        let fm = FileManager.default
        if let target = resolvePatchTarget() {
            switch target {
            case .pythonScript(let url, _) where url.lastPathComponent == "enable_dynamic_island.py":
                return url
            case .launchAgent(let plistURL):
                if let args = Self.readLaunchAgentArguments(from: plistURL),
                   let scriptPath = args.first(where: { $0.hasSuffix("enable_dynamic_island.py") }),
                   fm.fileExists(atPath: scriptPath) {
                    return URL(fileURLWithPath: scriptPath)
                }
            default:
                break
            }
        }
        let standardCopy = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DynamicEnabler/enable_dynamic_island.py")
        if fm.fileExists(atPath: standardCopy.path) {
            return standardCopy
        }
        return nil
    }

    private func detectConfiguredDisplayMode() -> DynamicEnablerDisplayMode? {
        let autostartPlist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/local.dynamic-island.autostart.plist")
        if let args = Self.readLaunchAgentArguments(from: autostartPlist),
           let idx = args.firstIndex(of: "--displays"),
           args.indices.contains(idx + 1),
           let mode = DynamicEnablerDisplayMode(rawValue: args[idx + 1]) {
            return mode
        }
        return nil
    }

    private func checkPatchProcessRunning() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.ljmng7.DynamicEnabler").isEmpty {
            return true
        }
        return Self.runSync("/usr/bin/pgrep", args: ["-f", "enable_dynamic_island\\.py|DynamicEnabler\\.app/Contents/MacOS/|/dynamic-enabler(\\s|$)"])
    }

    private nonisolated static func readLaunchAgentArguments(from plistURL: URL) -> [String]? {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return dict["ProgramArguments"] as? [String]
    }

    private nonisolated static func resolvePythonExecutable(in workingDir: URL) -> String {
        let fm = FileManager.default
        let venvCandidates = [
            workingDir.appendingPathComponent(".venv/bin/python3").path,
            workingDir.appendingPathComponent("venv/bin/python3").path,
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        return venvCandidates.first { fm.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
    }

    private nonisolated static func readLaunchAgentLabel(from plistURL: URL) -> String? {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return dict["Label"] as? String
    }

    private nonisolated static func runSync(_ path: String, args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
