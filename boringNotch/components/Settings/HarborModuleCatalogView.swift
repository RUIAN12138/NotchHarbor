import AppKit
import Combine
import Foundation
import SwiftUI

public enum HarborStopwatchFormatter {
    public static func format(_ duration: Duration) -> String {
        let (hours, minutes, seconds, tenths) = components(of: duration)
        if hours > 0 {
            return "\(hours):\(twoDigits(minutes)):\(twoDigits(seconds)).\(tenths)"
        }
        return "\(twoDigits(minutes)):\(twoDigits(seconds)).\(tenths)"
    }

    public static func accessibleFormat(_ duration: Duration) -> String {
        let (hours, minutes, seconds, tenths) = components(of: duration)
        if hours > 0 {
            return "\(hours) 小时 \(minutes) 分 \(seconds).\(tenths) 秒"
        }
        if minutes > 0 {
            return "\(minutes) 分 \(seconds).\(tenths) 秒"
        }
        return "\(seconds).\(tenths) 秒"
    }

    private static func components(of duration: Duration) -> (Int64, Int64, Int64, Int) {
        let raw = duration.components
        let totalSeconds = max(Int64(0), raw.seconds)
        let attoseconds = raw.seconds < 0 ? Int64(0) : max(Int64(0), raw.attoseconds)
        let tenths = min(9, Int(attoseconds / 100_000_000_000_000_000))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return (hours, minutes, seconds, tenths)
    }

    private static func twoDigits(_ value: Int64) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }
}

@MainActor
public final class HarborModuleCatalogStore: ObservableObject {
    public typealias SelectionPreferencesFactory = @MainActor () -> HarborModuleSelectionPreferences

    public nonisolated static let selectionPreferencesKey = "com.notchharbor.localModules.enabledSelection.v3"
    public static let shared = HarborModuleCatalogStore()

    public nonisolated static func defaultSelectionStorage(
        key: String = selectionPreferencesKey
    ) -> HarborModuleSelectionPreferences.Storage {
        HarborModuleSelectionPreferences.Storage(
            load: {
                HarborModuleSelectionPreferences.decodeStoredValue(
                    UserDefaults.standard.object(forKey: key)
                )
            },
            save: { ids in
                UserDefaults.standard.set(ids, forKey: key)
            }
        )
    }

    public let registry: HarborModuleRegistry
    @Published public private(set) var revision: UInt64 = 0
    @Published public private(set) var lastRestoreResult: HarborModuleSelectionPreferences.RestoreResult?
    @Published public private(set) var lastRecordResult: HarborModuleSelectionPreferences.RecordResult?

    private let selectionPreferencesFactory: SelectionPreferencesFactory
    private var selectionPreferences: HarborModuleSelectionPreferences?
    private var visibleDisplaysByModule: [String: Set<String>] = [:]
    private var stopwatchRunningWhenHidden = false
    private var isShutDown = false

    public init(
        registry: HarborModuleRegistry,
        selectionPreferencesFactory: @escaping SelectionPreferencesFactory
    ) {
        self.registry = registry
        self.selectionPreferencesFactory = selectionPreferencesFactory
        self.registry.onChange = { [weak self] changedID in
            MainActor.assumeIsolated {
                guard let self else { return }
                if changedID == HarborStopwatch.id, let sw = self.stopwatch, sw.visible {
                    self.stopwatchRunningWhenHidden = sw.needsVisibleTicks
                }
                self.bumpRevision()
            }
        }
    }

    public convenience init(registry: HarborModuleRegistry) {
        self.init(
            registry: registry,
            selectionPreferencesFactory: {
                HarborModuleSelectionPreferences(storage: HarborModuleCatalogStore.defaultSelectionStorage())
            }
        )
    }

    public convenience init() {
        self.init(descriptors: [HarborStopwatch.descriptor(), HarborUnitConverter.descriptor(), HarborColorConverter.descriptor(), HarborRadixConverter.descriptor(), HarborTimestampConverter.descriptor()])
    }

    public convenience init(descriptors: [HarborModuleDescriptor]) {
        self.init(registry: HarborModuleRegistry(descriptors))
    }

    public convenience init(
        descriptors: [HarborModuleDescriptor],
        selectionPreferencesFactory: @escaping SelectionPreferencesFactory
    ) {
        self.init(
            registry: HarborModuleRegistry(descriptors),
            selectionPreferencesFactory: selectionPreferencesFactory
        )
    }

    public convenience init(
        descriptors: [HarborModuleDescriptor],
        selectionStorage: HarborModuleSelectionPreferences.Storage
    ) {
        self.init(
            registry: HarborModuleRegistry(descriptors),
            selectionPreferencesFactory: {
                HarborModuleSelectionPreferences(storage: selectionStorage)
            }
        )
    }

    public var hasCreatedSelectionPreferences: Bool {
        selectionPreferences != nil
    }

    public func canonicalModuleTitle(for id: String) -> String {
        switch id {
        case HarborStopwatch.id:
            return "秒表"
        case HarborUnitConverter.id:
            return "单位换算"
        case HarborColorConverter.id:
            return "色值换算"
        case HarborRadixConverter.id:
            return "进制换算"
        case HarborTimestampConverter.id:
            return "时间戳换算"
        default:
            if let title = catalog.first(where: { $0.id == id })?.title, !title.isEmpty {
                return title
            }
            return id
        }
    }

    public var preferenceRestoreNotice: String? {
        guard let result = lastRestoreResult else { return nil }
        switch result {
        case .storageUnavailable:
            return "无法读取已保存的组件启用状态，未能自动恢复；你仍可在本次会话中手动切换组件，本次会话不会写入偏好设置。"
        case .restoreFailed(_, let failed):
            guard lastRecordResult != .saved, !failed.isEmpty else { return nil }
            let names = failed.sorted().map { canonicalModuleTitle(for: $0) }.joined(separator: "、")
            if lastRecordResult == .storageUnavailable {
                return "以下已保存组件未能激活：\(names)。后续手动保存未能确认成功，下次启动可能恢复为先前选择或本次选择。"
            }
            return "以下已保存组件未能激活：\(names)。先前选择未被覆盖，若未另行手动切换保存，下次启动将再次尝试恢复。"
        case .restored, .alreadyRestored, .closed:
            return nil
        }
    }

    public var preferenceSaveNotice: String? {
        guard lastRestoreResult != .storageUnavailable,
              lastRecordResult == .storageUnavailable
        else { return nil }
        return "本次切换已在当前会话生效，但未能确认保存；下次启动可能恢复为先前选择或本次选择。后续手动切换将再次尝试保存。"
    }

    @discardableResult
    public func restoreSelectionIfNeeded() -> HarborModuleSelectionPreferences.RestoreResult {
        guard !isShutDown else { return .closed }
        let policy = resolveSelectionPreferences()
        let result = policy.restore(into: registry) { [weak self] id in
            self?.enable(id)
        }
        if result == .alreadyRestored {
            if let sharedOutcome = policy.lastRestoreResult, lastRestoreResult != sharedOutcome {
                lastRestoreResult = sharedOutcome
            }
            return .alreadyRestored
        }
        lastRestoreResult = policy.lastRestoreResult ?? result
        return result
    }

    private func resolveSelectionPreferences() -> HarborModuleSelectionPreferences {
        if let existing = selectionPreferences {
            return existing
        }
        let created = selectionPreferencesFactory()
        selectionPreferences = created
        return created
    }

    public var catalog: [HarborModuleInfo] {
        registry.catalog
    }

    public var enabledIDs: Set<String> {
        registry.enabled
    }

    public var isTerminated: Bool {
        isShutDown
    }

    public func isEnabled(_ id: String) -> Bool {
        registry.enabled.contains(id)
    }

    public func visibleDisplayCount(for id: String) -> Int {
        visibleDisplaysByModule[id]?.count ?? 0
    }

    public var stopwatch: HarborStopwatch? {
        registry.service(HarborStopwatch.id) as? HarborStopwatch
    }

    public var isStopwatchEnabled: Bool {
        stopwatch != nil
    }

    public var isStopwatchVisible: Bool {
        stopwatch?.visible ?? false
    }

    public var stopwatchNeedsVisibleTicks: Bool {
        stopwatch?.needsVisibleTicks ?? false
    }

    public var isStopwatchRunning: Bool {
        guard let sw = stopwatch else { return false }
        if sw.visible {
            return sw.needsVisibleTicks
        }
        return stopwatchRunningWhenHidden
    }

    public var stopwatchElapsed: Duration {
        stopwatch?.elapsed ?? .zero
    }

    public func enable(_ id: String) {
        guard !isShutDown else { return }
        let wasEnabled = registry.enabled.contains(id)
        registry.enable(id)
        guard registry.enabled.contains(id) else {
            if wasEnabled { bumpRevision() }
            return
        }
        if let displays = visibleDisplaysByModule[id] {
            for display in displays {
                registry.show(id, display: display, visible: true)
            }
        }
        if id == HarborStopwatch.id, let sw = stopwatch, sw.visible {
            stopwatchRunningWhenHidden = sw.needsVisibleTicks
        }
        if !wasEnabled {
            bumpRevision()
        }
    }

    public func disable(_ id: String) {
        let wasEnabled = registry.enabled.contains(id)
        registry.disable(id)
        if id == HarborStopwatch.id {
            stopwatchRunningWhenHidden = false
        }
        if wasEnabled {
            bumpRevision()
        }
    }

    public func setEnabled(_ enabled: Bool, for id: String) {
        guard !isShutDown else { return }
        _ = restoreSelectionIfNeeded()
        guard !isShutDown else { return }
        let hadExpectedState = (registry.enabled.contains(id) == enabled)
        if enabled {
            enable(id)
        } else {
            disable(id)
        }
        guard !isShutDown, registry.enabled.contains(id) == enabled else { return }
        guard let policy = selectionPreferences else { return }
        let shouldRetryUnconfirmed = (lastRecordResult == .storageUnavailable)
        guard !hadExpectedState || shouldRetryUnconfirmed else { return }
        let recordResult = policy.recordExplicitToggle(id: id, enabled: enabled, registry: registry)
        switch recordResult {
        case .saved:
            lastRecordResult = .saved
        case .storageUnavailable:
            lastRecordResult = .storageUnavailable
        case .unchanged:
            if lastRecordResult == .storageUnavailable {
                lastRecordResult = .unchanged
            }
        case .notApplicable:
            break
        }
    }

    public func setVisible(_ visible: Bool, for id: String, display: String) {
        guard !isShutDown else { return }
        if id == HarborStopwatch.id, let sw = stopwatch, sw.visible {
            stopwatchRunningWhenHidden = sw.needsVisibleTicks
        }
        var displays = visibleDisplaysByModule[id] ?? []
        let changed = visible ? displays.insert(display).inserted : (displays.remove(display) != nil)
        if displays.isEmpty {
            visibleDisplaysByModule.removeValue(forKey: id)
        } else {
            visibleDisplaysByModule[id] = displays
        }
        let wasModuleVisible = (registry.service(id) as? HarborStopwatch)?.visible ?? false
        registry.show(id, display: display, visible: visible)
        let isModuleVisible = (registry.service(id) as? HarborStopwatch)?.visible ?? false
        if changed || wasModuleVisible != isModuleVisible {
            bumpRevision()
        }
    }

    public func clearDisplay(_ display: String) {
        let moduleIDs = Array(visibleDisplaysByModule.keys)
        for id in moduleIDs where visibleDisplaysByModule[id]?.contains(display) == true {
            setVisible(false, for: id, display: display)
        }
    }

    public func startStopwatch() {
        guard !isShutDown, let sw = stopwatch else { return }
        stopwatchRunningWhenHidden = true
        sw.resume()
    }

    public func pauseStopwatch() {
        guard !isShutDown, let sw = stopwatch else { return }
        stopwatchRunningWhenHidden = false
        sw.pause()
    }

    public func toggleStopwatchRunning() {
        if isStopwatchRunning {
            pauseStopwatch()
        } else {
            startStopwatch()
        }
    }

    public func resetStopwatch() {
        guard !isShutDown, let sw = stopwatch else { return }
        stopwatchRunningWhenHidden = false
        sw.reset()
    }

    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        selectionPreferences?.shutdown()
        stopwatchRunningWhenHidden = false
        visibleDisplaysByModule.removeAll()
        registry.shutdown()
        bumpRevision()
    }

    private func bumpRevision() {
        revision &+= 1
    }
}

@MainActor
public final class HarborWindowVisibilityProbeView: NSView {
    public var onVisibilityChange: (@MainActor (Bool) -> Void)?

    private var isWindowClosing = false
    private var isTornDown = false
    private var lastReportedVisibility: Bool?
    private weak var observedWindow: NSWindow?

    public static func computeVisibility(
        hasWindow: Bool,
        isWindowClosing: Bool,
        isHiddenOrHasHiddenAncestor: Bool,
        isWindowVisible: Bool,
        isWindowMiniaturized: Bool,
        isWindowOccluded: Bool,
        isAppHidden: Bool = false
    ) -> Bool {
        hasWindow
            && !isWindowClosing
            && !isHiddenOrHasHiddenAncestor
            && isWindowVisible
            && !isWindowMiniaturized
            && !isWindowOccluded
            && !isAppHidden
    }

    public var currentVisibility: Bool {
        guard !isTornDown, let window else { return false }
        let appHidden = NSApp?.isHidden ?? false
        return Self.computeVisibility(
            hasWindow: true,
            isWindowClosing: isWindowClosing,
            isHiddenOrHasHiddenAncestor: isHiddenOrHasHiddenAncestor,
            isWindowVisible: window.isVisible,
            isWindowMiniaturized: window.isMiniaturized,
            isWindowOccluded: !window.occlusionState.contains(.visible),
            isAppHidden: appHidden
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== observedWindow {
            removeObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isTornDown else { return }
        if window !== observedWindow {
            removeObservers()
            isWindowClosing = false
            if let window {
                attachObservers(for: window)
            }
        }
        Task { @MainActor [weak self] in
            self?.evaluateVisibility()
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        evaluateVisibility()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        evaluateVisibility()
    }

    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        removeObservers()
        NotificationCenter.default.removeObserver(self)
        reportVisibility(false)
        onVisibilityChange = nil
    }

    public func evaluateVisibility() {
        reportVisibility(currentVisibility)
    }

    private func attachObservers(for window: NSWindow) {
        observedWindow = window
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleStateNotification),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
        nc.addObserver(
            self,
            selector: #selector(handleStateNotification),
            name: NSWindow.didMiniaturizeNotification,
            object: window
        )
        nc.addObserver(
            self,
            selector: #selector(handleStateNotification),
            name: NSWindow.didDeminiaturizeNotification,
            object: window
        )
        nc.addObserver(
            self,
            selector: #selector(handleWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
        nc.addObserver(
            self,
            selector: #selector(handleStateNotification),
            name: NSApplication.didHideNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleStateNotification),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        nc.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        nc.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: nil)
        nc.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: nil)
        nc.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        nc.removeObserver(self, name: NSApplication.didHideNotification, object: nil)
        nc.removeObserver(self, name: NSApplication.didUnhideNotification, object: nil)
        observedWindow = nil
    }

    @objc private func handleStateNotification(_ notification: Notification) {
        evaluateVisibility()
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        isWindowClosing = true
        evaluateVisibility()
    }

    private func reportVisibility(_ visible: Bool) {
        guard lastReportedVisibility != visible else { return }
        lastReportedVisibility = visible
        onVisibilityChange?(visible)
    }
}

private struct HarborWindowVisibilityProbe: NSViewRepresentable {
    let onVisibilityChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> HarborWindowVisibilityProbeView {
        let view = HarborWindowVisibilityProbeView(frame: .zero)
        view.onVisibilityChange = onVisibilityChange
        return view
    }

    func updateNSView(_ nsView: HarborWindowVisibilityProbeView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
    }

    static func dismantleNSView(_ nsView: HarborWindowVisibilityProbeView, coordinator: ()) {
        nsView.teardown()
    }
}

@MainActor
private struct HarborStopwatchReadout: View {
    let elapsed: @MainActor () -> Duration
    let isTicking: Bool
    let revision: UInt64

    @State private var tickCount: UInt64 = 0

    var body: some View {
        let _ = (revision, tickCount)
        let current = elapsed()
        Text(HarborStopwatchFormatter.format(current))
            .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
            .contentTransition(.identity)
            .accessibilityLabel("秒表计时")
            .accessibilityValue(HarborStopwatchFormatter.accessibleFormat(current))
            .accessibilityIdentifier("harbor.catalog.stopwatch.readout")
            .task(id: isTicking) {
                guard isTicking else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(15))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    tickCount &+= 1
                }
            }
    }
}

@MainActor
public struct HarborModuleCatalogView: View {
    private enum StopwatchPhase: Equatable {
        case disabled
        case stoppedAtZero
        case running
        case paused

        var title: String {
            switch self {
            case .disabled: "未启用"
            case .stoppedAtZero: "已停止 · 0"
            case .running: "运行中"
            case .paused: "已暂停"
            }
        }

        var symbol: String {
            switch self {
            case .disabled: "power"
            case .stoppedAtZero: "clock"
            case .running: "record.circle.fill"
            case .paused: "pause.circle.fill"
            }
        }

        var tintColor: Color {
            switch self {
            case .disabled: .secondary
            case .stoppedAtZero: .accentColor
            case .running: .green
            case .paused: .orange
            }
        }

        var badgeBackground: Color {
            switch self {
            case .disabled: Color.primary.opacity(0.06)
            case .stoppedAtZero: Color.accentColor.opacity(0.12)
            case .running: Color.green.opacity(0.14)
            case .paused: Color.orange.opacity(0.14)
            }
        }

        var borderColor: Color {
            switch self {
            case .disabled: Color(nsColor: .separatorColor).opacity(0.6)
            case .stoppedAtZero: Color(nsColor: .separatorColor)
            case .running: Color.green.opacity(0.35)
            case .paused: Color.orange.opacity(0.35)
            }
        }

        var helperText: String {
            switch self {
            case .disabled: "在上方启用“秒表”组件后即可在此试用。"
            case .stoppedAtZero: "当前已停止且归零，点击“开始”启动计时。"
            case .running: "仅在当前窗口可见时刷新显示，隐藏、最小化或被遮挡后自动停止刷新。"
            case .paused: "计时已暂停，可继续计时或重置归零。"
            }
        }
    }

    @ObservedObject private var store: HarborModuleCatalogStore
    @State private var viewerID: String
    @State private var isViewerVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    public init(store: HarborModuleCatalogStore, viewerID: String? = nil) {
        self.store = store
        _viewerID = State(initialValue: viewerID ?? UUID().uuidString)
    }

    @MainActor
    public init(viewerID: String? = nil) {
        self.init(store: HarborModuleCatalogStore.shared, viewerID: viewerID)
    }

    private var shouldRefreshStopwatch: Bool {
        isViewerVisible && store.stopwatchNeedsVisibleTicks
    }

    private var stopwatchPhase: StopwatchPhase {
        guard store.isStopwatchEnabled else { return .disabled }
        if store.isStopwatchRunning { return .running }
        return store.stopwatchElapsed == .zero ? .stoppedAtZero : .paused
    }

    private var decorativeAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.18)
    }

    private var primaryActionTitle: String {
        switch stopwatchPhase {
        case .running: "暂停"
        case .paused: "继续"
        case .stoppedAtZero, .disabled: "开始"
        }
    }

    private var primaryActionSymbol: String {
        stopwatchPhase == .running ? "pause.fill" : "play.fill"
    }

    private var primaryActionAccessibilityLabel: String {
        switch stopwatchPhase {
        case .running: "暂停秒表"
        case .paused: "继续秒表"
        case .stoppedAtZero, .disabled: "开始秒表"
        }
    }

    public var body: some View {
        Form {
            Section {
                ForEach(store.catalog, id: \.id) { info in
                    let enabled = store.isEnabled(info.id)
                    let metadata: (symbol: String, summary: String, hint: String) = {
                        switch info.id {
                        case "local.stopwatch":
                            return (
                                "stopwatch",
                                "本地单调计时，支持开始、暂停与归零",
                                "开启或关闭本地秒表，仅在窗口可见且运行时周期刷新"
                            )
                        case "local.unit-converter":
                            return (
                                "arrow.left.arrow.right",
                                "长度、质量与温度离线换算",
                                "开启或关闭离线单位换算，按需计算无后台任务"
                            )
                        case "local.color-converter":
                            return (
                                "paintpalette",
                                "HEX 与 sRGB 色值互转及透明预览（不含取色与剪贴板）",
                                "开启或关闭离线色值换算，不访问屏幕取色或剪贴板"
                            )
                        case "local.radix-converter":
                            return (
                                "number.square",
                                "无符号 64 位整数的二/八/十/十六进制离线互转",
                                "开启或关闭离线进制换算，按需计算无后台任务"
                            )
                        case "local.timestamp-converter":
                            return (
                                "clock.arrow.2.circlepath",
                                "Unix 秒、毫秒与固定 UTC (.SSSZ) 离线互转",
                                "开启或关闭离线时间戳换算，不读取系统时钟或时区"
                            )
                        default:
                            if info.capabilities.isEmpty {
                                return (
                                    "puzzlepiece.extension",
                                    "内置本地可选组件",
                                    "开启或关闭内置本地可选组件"
                                )
                            }
                            let caps = info.capabilities.sorted().joined(separator: "、")
                            return (
                                "puzzlepiece.extension",
                                "内置本地组件（\(caps)）",
                                "开启或关闭内置本地组件，能力：\(caps)"
                            )
                        }
                    }()

                    Toggle(isOn: Binding(
                        get: { store.isEnabled(info.id) },
                        set: { store.setEnabled($0, for: info.id) }
                    )) {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: metadata.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(enabled ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.06))
                                )
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(info.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(enabled ? "已启用" : "未启用")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(enabled ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.06))
                                        )
                                        .accessibilityHidden(true)
                                }

                                Text(metadata.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .disabled(store.isTerminated)
                    .accessibilityLabel("启用\(info.title)")
                    .accessibilityHint(metadata.hint)
                    .accessibilityIdentifier("harbor.catalog.toggle.\(info.id)")
                }
            } header: {
                Text("本地组件目录")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("首次使用默认关闭；仅保存启用选择，内置离线无远程插件；秒表仅在可见且运行时周期刷新。")
                        .fixedSize(horizontal: false, vertical: true)

                    if let restoreNotice = store.preferenceRestoreNotice {
                        Label(restoreNotice, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.preferences.restore-notice")
                    }

                    if let saveNotice = store.preferenceSaveNotice {
                        Label(saveNotice, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.preferences.save-notice")
                    }
                }
            }
            .onAppear {
                _ = store.restoreSelectionIfNeeded()
            }

            Section("秒表") {
                stopwatchCard
            }
            HarborConverterCatalogView(store: store)
            HarborColorCatalogView(store: store)
            HarborRadixCatalogView(store: store)
            HarborTimestampCatalogView(store: store)
        }
        .background(
            HarborWindowVisibilityProbe { visible in
                handleVisibilityChange(visible)
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .onDisappear {
            handleVisibilityChange(false)
        }
    }

    private var stopwatchCard: some View {
        let phase = stopwatchPhase
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("本地秒表", systemImage: "stopwatch")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Label(phase.title, systemImage: phase.symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(phase.tintColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(phase.badgeBackground)
                    )
                    .animation(decorativeAnimation, value: phase)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("秒表状态")
                    .accessibilityValue(phase.title)
            }

            Divider()

            if store.isStopwatchEnabled {
                VStack(alignment: .leading, spacing: 12) {
                    HarborStopwatchReadout(
                        elapsed: { store.stopwatchElapsed },
                        isTicking: shouldRefreshStopwatch,
                        revision: store.revision
                    )
                    .transaction { $0.animation = nil }

                    Text(phase.helperText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            store.toggleStopwatchRunning()
                        } label: {
                            Label(primaryActionTitle, systemImage: primaryActionSymbol)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isTerminated)
                        .accessibilityLabel(primaryActionAccessibilityLabel)
                        .accessibilityIdentifier("harbor.catalog.stopwatch.toggle")

                        Button {
                            store.resetStopwatch()
                        } label: {
                            Label("重置", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isTerminated || phase == .stoppedAtZero)
                        .accessibilityLabel("重置秒表")
                        .accessibilityIdentifier("harbor.catalog.stopwatch.reset")
                    }
                }
            } else {
                Label(phase.helperText, systemImage: "stopwatch")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.stopwatch.disabled")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(phase.borderColor, lineWidth: 1)
                .animation(decorativeAnimation, value: phase)
                .allowsHitTesting(false)
        )
    }

    private func handleVisibilityChange(_ visible: Bool) {
        if isViewerVisible != visible {
            isViewerVisible = visible
        }
        if visible {
            for info in store.catalog {
                store.setVisible(true, for: info.id, display: viewerID)
            }
        } else {
            store.clearDisplay(viewerID)
        }
    }
}
