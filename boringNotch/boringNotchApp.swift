//
//  boringNotchApp.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//

import AVFoundation
import ApplicationServices
import Combine
import Defaults
import KeyboardShortcuts
import Security
import Sparkle
import SwiftUI

private enum SystemIslandAccessibility {
    struct Snapshot: Sendable { var expanded = false; var compactWidth: CGFloat?; var reservedWidth: CGFloat? }
    static func snapshot(on display: CGRect, notchHeight: CGFloat) -> Snapshot {
        guard AXIsProcessTrusted(),
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else {
            return Snapshot()
        }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] else { return Snapshot() }
        var result = Snapshot(reservedWidth: 0)
        var incomplete = false
        for window in windows where value(window, kAXIdentifierAttribute) as? String == "ax-center-hud-window" {
            guard let children = value(window, kAXChildrenAttribute) as? [AXUIElement] else {
                incomplete = true
                continue
            }
            for child in children {
                guard let origin = value(child, kAXPositionAttribute),
                      let size = value(child, kAXSizeAttribute),
                      CFGetTypeID(origin) == AXValueGetTypeID(),
                      CFGetTypeID(size) == AXValueGetTypeID() else {
                    incomplete = true
                    continue
                }
                var point = CGPoint.zero
                var dimensions = CGSize.zero
                if AXValueGetValue(origin as! AXValue, .cgPoint, &point),
                   AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
                   abs(point.y - display.minY) <= notchHeight + 12,
                   dimensions.width > 16, dimensions.width < display.width - 40, dimensions.height > 0 {
                    let centered = abs(point.x + dimensions.width / 2 - display.midX) < 80
                    if dimensions.height > notchHeight + 8 {
                        if centered { result.expanded = true }
                    } else {
                        let reserved = 2 * max(abs(point.x - display.midX), abs(point.x + dimensions.width - display.midX))
                        result.reservedWidth = max(result.reservedWidth ?? 0, reserved)
                        if centered, dimensions.width > 100 { result.compactWidth = max(result.compactWidth ?? 0, dimensions.width) }
                    }
                }
            }
        }
        if incomplete && result.reservedWidth == 0 { result.reservedWidth = nil }
        return result
    }

    /// Public WindowServer mouse-down hit testing needs no Accessibility or capture permission.
    /// Read only owner/geometry metadata; never synthesize an event or move the pointer.
    @MainActor static func hitTestSnapshot(on screen: NSScreen, ownWindow: Int) -> Snapshot {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else {
            return Snapshot(reservedWidth: 0)
        }
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let hudIDs = Set(rows.compactMap { row -> Int? in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == agent.processIdentifier,
                  let bounds = row[kCGWindowBounds as String] as? [String: NSNumber],
                  (bounds["Height"]?.doubleValue ?? 0) > screen.safeAreaInsets.top + 8 else { return nil }
            return (row[kCGWindowNumber as String] as? NSNumber)?.intValue
        })
        guard !hudIDs.isEmpty else { return Snapshot(reservedWidth: 0) }
        func nativeHit(_ point: NSPoint) -> Bool {
            var hit = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
            if hit == ownWindow { hit = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: ownWindow) }
            return hudIDs.contains(hit)
        }
        let height = max(24, screen.safeAreaInsets.top)
        let physical = screen.auxiliaryTopRightArea.flatMap { right in screen.auxiliaryTopLeftArea.map { right.minX - $0.maxX } } ?? 185
        let y = screen.frame.maxY - height / 2
        let compact = nativeHit(NSPoint(x: screen.frame.midX - physical / 2 - 17, y: y))
            || nativeHit(NSPoint(x: screen.frame.midX + physical / 2 + 17, y: y))
        let expanded = nativeHit(NSPoint(x: screen.frame.midX, y: screen.frame.maxY - height - 20))
        return Snapshot(expanded: expanded, reservedWidth: compact ? physical + 68 : 0)
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }
}

@main
struct DynamicNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// 仅对正式 Developer ID 分发签名包开启后台静默自动下载/安装，避免本地 Apple Development / ad-hoc 调试包被线上版本自动覆盖。
    private static var isDistributionSignedBuild: Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let selfCode = code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let sCode = staticCode else { return false }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else {
            return false
        }
        var summary: CFString?
        guard SecCertificateCopyCommonName(leaf, &summary) == errSecSuccess,
              let cn = summary as String? else {
            return false
        }
        return cn.hasPrefix("Developer ID Application:")
    }

    @MainActor static let updaterController: SPUStandardUpdaterController? = {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              !feed.isEmpty else { return nil }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        let updater = controller.updater
        if isDistributionSignedBuild {
            let migrationKey = "harborAutoDownloadUpdatesDefaultV1"
            if !UserDefaults.standard.bool(forKey: migrationKey) {
                UserDefaults.standard.set(true, forKey: migrationKey)
                if updater.automaticallyChecksForUpdates {
                    updater.automaticallyDownloadsUpdates = true
                }
            }
            if updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(5))
                    if updater.canCheckForUpdates {
                        updater.checkForUpdatesInBackground()
                    }
                }
            }
        } else {
            // 本地开发签名包关闭自动静默下载，保留手动「检查更新」能力
            updater.automaticallyDownloadsUpdates = false
        }
        return controller
    }()

    init() {
        if CommandLine.arguments.contains("--prepare-identity-migration") {
            exit(EXIT_SUCCESS)
        }
        guard HarborLoginItem.acceptsLaunch() else { exit(EXIT_SUCCESS) }
        RetiredDefaults.purgeOnce()
        HarborGlassTarget.separateLyricsOpticsIfNeeded()
        SettingsWindowController.shared.setUpdaterController(Self.updaterController)
    }

    var body: some Scene {
        MenuBarExtra(isInserted: .constant(false)) {
            EmptyView()
        } label: {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    SettingsWindowController.shared.showWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Preferences left behind by features that no longer exist. Purging them once
/// matters because a stale value can still steer live UI: a machine that used
/// the old mirror kept `showMirror = 1`, which kept a camera branch armed in
/// the home layout long after the mirror was removed.
enum RetiredDefaults {
    private static let marker = "retiredDefaultsPurged"

    static func purgeOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: marker) else { return }
        for key in ["showMirror", "mirrorShape", "mirrorForm", "mirrorBubbleSize",
                    "mirrorBubbleOrigin", "mirrorBubbleVisible", "mirrorAutoStart",
                    "mirrorFlipsHorizontally", "mirrorDeviceID"] {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: marker)
    }
}

private final class HarborStatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class HarborStatusPopoverContainerView: NSView {
    weak var interactiveContentView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = interactiveContentView else { return nil }
        let local = convert(point, from: superview)
        guard target.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }
}

/// A borderless, transparent floating panel anchored to the status item so native
/// Liquid Glass refracts the live desktop directly without `NSPopover`'s frosted chrome.
@MainActor
private final class HarborStatusPopover: NSObject {
    private var panel: HarborStatusPanel?
    private var popoverHost: NSViewController?
    private weak var popoverLayerView: NSView?
    private weak var clipCanvasView: NSView?
    private var statusItem: NSStatusItem?
    private var itemVisibility: NSKeyValueObservation?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var keyMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?
    private var appearanceObserver: AnyCancellable?
    private var cornerRadiusObserver: AnyCancellable?
    private var openedAt: Date = .distantPast
    private var closedAt: Date = .distantPast
    private var presentationID: UUID?
    private var activePivot: CGPoint = .zero
    private var activeUpSign: CGFloat = -1
    private var closeTeardownTask: Task<Void, Never>?
    private var isClosing = false
    private var cpuObservation: AnyCancellable?
    private var waveObservation: AnyCancellable?
    private var quotaObservation: AnyCancellable?
    private var observers = Set<AnyCancellable>()

    private var isShown: Bool { panel?.isVisible == true && !isClosing }

    override init() {
        super.init()

        Defaults.publisher(.menubarIcon).map(\.newValue).removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.setEnabled(enabled) }
            .store(in: &observers)
        // AppStorage and the right-click menu use the same raw preference keys.
        // Avoid rebuilding a status icon for unrelated slider/clipboard writes.
        Defaults.publisher(keys: [
            Defaults.Key<String?>(HarborMenuMetric.key),
            Defaults.Key<String?>(HarborWaveMetric.key),
            Defaults.Key<String?>(AgentUsageSelection.key),
            Defaults.Key<Bool?>(AgentSuggestionAPI.enabledKey),
            Defaults.Key<Bool?>(AgentUsageStatusLabel.showsNameKey)
        ], options: [])
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.updateLabel() }
        .store(in: &observers)
        if UserDefaults.standard.string(forKey: HarborMenuMetric.key) == "memory" {
            UserDefaults.standard.set(HarborMenuMetric.cpu.rawValue, forKey: HarborMenuMetric.key)
        }
        setEnabled(Defaults[.menubarIcon])
    }

    private func setEnabled(_ enabled: Bool) {
        if enabled {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.behavior = .removalAllowed
            item.button?.target = self
            item.button?.action = #selector(toggle)
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            statusItem = item
            itemVisibility = item.observe(\.isVisible, options: [.new]) { [weak self] _, change in
                guard change.newValue == false else { return }
                Task { @MainActor in
                    guard self?.statusItem?.isVisible == false else { return }
                    Defaults[.menubarIcon] = false
                }
            }
            updateLabel()
        } else if let statusItem {
            closePanel()
            releaseUnusedSources(keeping: nil)
            itemVisibility = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func releaseUnusedSources(keeping mode: HarborMenuMetric?) {
        if mode != .wave, waveObservation != nil {
            waveObservation = nil
            HarborWaveHistory.shared.deactivate()
        }
        if mode != .cpu, cpuObservation != nil {
            cpuObservation = nil
            MenuCPUMonitor.shared.stop()
        }
        if mode != .quota { quotaObservation = nil }
    }

    private func updateLabel() {
        guard let button = statusItem?.button else { return }
        let preferences = UserDefaults.standard
        let mode = HarborMenuMetric(rawValue: preferences.string(forKey: HarborMenuMetric.key) ?? "") ?? .quota
        releaseUnusedSources(keeping: mode)
        if mode == .cpu {
            let monitor = MenuCPUMonitor.shared
            monitor.start()
            HarborMenuMetric.applyCPU(to: button, load: monitor.points.last?.load)
            if cpuObservation == nil {
                cpuObservation = monitor.$points
                    .map { $0.last.map { Int($0.load.rounded()) } }
                    .removeDuplicates()
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.updateLabel() }
            }
            return
        }
        if mode == .wave {
            let history = HarborWaveHistory.shared
            if waveObservation == nil { history.activate() }
            let metric = HarborWaveMetric(
                rawValue: preferences.string(forKey: HarborWaveMetric.key) ?? ""
            ) ?? .cpu
            let points = history.series[metric] ?? []
            HarborMenuMetric.applyWave(
                to: button, metric: metric, points: points,
                reading: metric.text(points.last?.value, totalMemory: history.latest?.memoryTotal ?? 0))
            if waveObservation == nil {
                waveObservation = history.$series
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.updateLabel() }
            }
            return
        }
        let activity = UnifiedActivities.shared
        if quotaObservation == nil {
            let activeSource = activity.$activities
                .receive(on: RunLoop.main)
                .map { _ in UnifiedActivities.shared.effectiveAutoQuotaSource }
                .removeDuplicates()
                .dropFirst()
                .map { _ in () }
            quotaObservation = Publishers.MergeMany([
                activity.$agentUsage.dropFirst().map { _ in () }.eraseToAnyPublisher(),
                activity.$autoQuotaProviderID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
                activeSource.eraseToAnyPublisher(),
                AgentAPIUsageLedger.shared.objectWillChange.eraseToAnyPublisher(),
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged).map { _ in () }.eraseToAnyPublisher()
            ])
            .receive(on: RunLoop.main)
            .throttle(for: .milliseconds(80), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.updateLabel() }
        }
        let selection = AgentUsageSelection.resolve(
            activity.agentUsage, preferred: preferences.string(forKey: AgentUsageSelection.key) ?? "",
            active: activity.effectiveAutoQuotaSource, apiEnabled: preferences.bool(forKey: AgentSuggestionAPI.enabledKey),
            today: AgentAPIUsageLedger.shared.today
        )
        AgentUsageStatusLabel.apply(to: button, selection: selection)
    }

    @objc private func toggle() {
        guard let button = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp { showNameMenu(from: button); return }
        if isShown {
            closePanel()
            return
        }
        // If resignKey/resignActive just closed the panel on mouseDown over the
        // status bar icon, do not immediately reopen on mouseUp.
        if Date().timeIntervalSince(closedAt) < 0.28 {
            return
        }
        showPopover(from: button, provider: nil)
    }

    private func showNameMenu(from button: NSStatusBarButton) {
        closePanel()
        let menu = NSMenu()
        let showName = UserDefaults.standard.object(forKey: AgentUsageStatusLabel.showsNameKey) as? Bool ?? true
        for (title, value) in [("显示 Agent 名称", true), ("仅显示图标", false)] {
            let item = NSMenuItem(title: title, action: #selector(setShowAgentName(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = showName == value ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let modeHeader = NSMenuItem(title: "主界面形态", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        let currentMode = Defaults[.harborPresentationMode]
        for mode in HarborPresentationMode.allCases {
            let label = "  \(mode.displayName)模式"
            let item = NSMenuItem(title: label, action: #selector(selectPresentationMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = currentMode == mode ? .on : .off
            menu.addItem(item)
        }

        if currentMode == .floatingDock {
            let edgeHeader = NSMenuItem(title: "浮窗吸附边缘", action: nil, keyEquivalent: "")
            edgeHeader.isEnabled = false
            menu.addItem(edgeHeader)

            let currentEdge = Defaults[.floatingDockEdge]
            for edge in HarborFloatingDockEdge.allCases {
                let item = NSMenuItem(title: "  吸附到\(edge.displayName)", action: #selector(selectFloatingDockEdge(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = edge.rawValue
                item.state = currentEdge == edge ? .on : .off
                menu.addItem(item)
            }

            let autoHideItem = NSMenuItem(title: "  闲置时贴边自动隐藏", action: #selector(toggleFloatingDockAutoHide), keyEquivalent: "")
            autoHideItem.target = self
            autoHideItem.state = Defaults[.floatingDockAutoHide] ? .on : .off
            menu.addItem(autoHideItem)

            menu.addItem(.separator())
            let testAlertItem = NSMenuItem(title: "发送 Agent 测试通知", action: #selector(sendNativeTestNotification), keyEquivalent: "")
            testAlertItem.target = self
            menu.addItem(testAlertItem)

            if NativeDynamicIslandController.shared.isActivityActive {
                let dismissItem = NSMenuItem(title: "暂时收起原生灵动岛", action: #selector(dismissNativeIsland), keyEquivalent: "")
                dismissItem.target = self
                menu.addItem(dismissItem)
            }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openAppSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "退出 Notch Harbor", action: #selector(quitApplication), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    @objc private func selectPresentationMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = HarborPresentationMode(rawValue: raw) else { return }
        Defaults[.harborPresentationMode] = mode
    }

    @objc private func selectFloatingDockEdge(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let edge = HarborFloatingDockEdge(rawValue: raw) else { return }
        HarborFloatingDockController.shared.snap(to: edge)
    }

    @objc private func toggleFloatingDockAutoHide() {
        Defaults[.floatingDockAutoHide].toggle()
    }

    @objc private func sendNativeTestNotification() {
        NativeDynamicIslandController.shared.sendTestAgentNotification()
    }

    @objc private func dismissNativeIsland() {
        NativeDynamicIslandController.shared.dismissCurrentTransient()
    }

    @objc private func openAppSettings() {
        SettingsWindowController.shared.showWindow()
    }

    @objc private func quitApplication() {
        NSApp.terminate(nil)
    }

    @objc private func setShowAgentName(_ sender: NSMenuItem) {
        guard let show = sender.representedObject as? Bool else { return }
        UserDefaults.standard.set(show, forKey: AgentUsageStatusLabel.showsNameKey)
    }

    private static let fixedPopoverSize = CGSize(width: 332, height: 632)
    private static let springSideMargin: CGFloat = 34
    private static let springBottomMargin: CGFloat = 40
    private static let springTopHeadroom: CGFloat = 26

    private static func popoverTransform(scale: CGFloat, offsetY: CGFloat, pivot: CGPoint) -> CATransform3D {
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, pivot.x, pivot.y + offsetY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -pivot.x, -pivot.y, 0)
        return t
    }

    private func installActiveObservers(for panel: NSPanel) {
        removeActiveObservers()
        appearanceObserver = Defaults.publisher(.appAppearance)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let panel = self.panel else { return }
                self.applyPanelAppearance(to: panel)
                self.updateShadowAppearance(for: panel)
            }

        cornerRadiusObserver = Defaults.publisher(.liquidGlassCornerRadius)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] radius in
                guard let self else { return }
                let r = CGFloat(radius)
                self.clipCanvasView?.layer?.cornerRadius = r
                self.popoverLayerView?.layer?.shadowPath = CGPath(
                    roundedRect: CGRect(origin: .zero, size: Self.fixedPopoverSize),
                    cornerWidth: r,
                    cornerHeight: r,
                    transform: nil
                )
            }

        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isShown,
                      Date().timeIntervalSince(self.openedAt) > 0.16,
                      !self.isOverStatusButton(NSEvent.mouseLocation) else { return }
                self.closePanel()
            }
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isShown,
                      Date().timeIntervalSince(self.openedAt) > 0.16,
                      !self.isOverStatusButton(NSEvent.mouseLocation) else { return }
                self.closePanel()
            }
        }

        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            guard let self, self.isShown,
                  Date().timeIntervalSince(self.openedAt) > 0.14,
                  !self.isInsidePanel(NSEvent.mouseLocation),
                  !self.isOverStatusButton(NSEvent.mouseLocation) else { return event }
            self.closePanel()
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            guard let self, self.isShown,
                  Date().timeIntervalSince(self.openedAt) > 0.14,
                  !self.isInsidePanel(NSEvent.mouseLocation),
                  !self.isOverStatusButton(NSEvent.mouseLocation) else { return }
            self.closePanel()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isShown else { return event }
            if event.keyCode == 53 {
                if HarborMenuPopoverShortcut.dismissOverlayIfNeeded?() == true {
                    return nil
                }
                self.closePanel()
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case ",":
                self.closePanel()
                SettingsWindowController.shared.showWindow()
                return nil
            case "r":
                HarborMenuPopoverShortcut.postRefresh()
                return nil
            case "1":
                HarborMenuPopoverShortcut.postSelectTab(0)
                return nil
            case "2":
                HarborMenuPopoverShortcut.postSelectTab(1)
                return nil
            case "3":
                HarborMenuPopoverShortcut.postSelectTab(2)
                return nil
            case "4":
                HarborMenuPopoverShortcut.postSelectTab(3)
                return nil
            case "[":
                HarborMenuPopoverShortcut.postStepTab(-1)
                return nil
            case "]":
                HarborMenuPopoverShortcut.postStepTab(1)
                return nil
            default:
                return event
            }
        }
    }

    private func removeActiveObservers() {
        appearanceObserver = nil
        cornerRadiusObserver = nil
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        resignKeyObserver = nil
        resignActiveObserver = nil
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        localClickMonitor = nil
        globalClickMonitor = nil
        keyMonitor = nil
    }

    private func runOpenSpring(on layer: CALayer, fromPresentation: Bool) {
        let fromTransform = fromPresentation
            ? (layer.presentation()?.transform ?? Self.popoverTransform(scale: 0.90, offsetY: activeUpSign * 11, pivot: activePivot))
            : Self.popoverTransform(scale: 0.90, offsetY: activeUpSign * 11, pivot: activePivot)
        let fromOpacity = fromPresentation ? (layer.presentation()?.opacity ?? 0.0) : 0.0

        layer.removeAnimation(forKey: "harborPopoverTransform")
        layer.removeAnimation(forKey: "harborPopoverOpacity")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1.0
        CATransaction.commit()

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: fromTransform)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.mass = 1.0
        spring.stiffness = 340
        spring.damping = 30
        spring.initialVelocity = 0
        spring.duration = spring.settlingDuration
        spring.fillMode = .backwards
        layer.add(spring, forKey: "harborPopoverTransform")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = 1.0
        fade.duration = 0.20
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.34, 1.0)
        layer.add(fade, forKey: "harborPopoverOpacity")
    }

    private func showPopover(from button: NSStatusBarButton?, provider: String?) {
        // Interruptible mid-close reversal: clicking while closing springs cleanly right back open.
        if isClosing, let panel, let layer = popoverLayerView?.layer {
            closeTeardownTask?.cancel()
            closeTeardownTask = nil
            isClosing = false
            presentationID = UUID()
            openedAt = Date()
            panel.orderFrontRegardless()
            panel.makeKey()
            installActiveObservers(for: panel)
            runOpenSpring(on: layer, fromPresentation: true)
            return
        }
        if isShown {
            closePanel()
            return
        }
        guard let button, let anchorWindow = button.window else { return }
        closeTeardownTask?.cancel()
        closeTeardownTask = nil
        let id = UUID()
        presentationID = id

        let content = AgentUsagePopover(initialProvider: provider,
                                        readMemoryApps: { await XPCHelperClient.shared.appMemoryRanking() },
                                        readPowerApps: { await XPCHelperClient.shared.appPowerRanking() }) { [weak self] in
            self?.closePanel()
            SettingsWindowController.shared.showWindow()
        }
        .buttonStyle(HarborJellyButtonStyle())

        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor

        let size = Self.fixedPopoverSize
        let buttonFrame = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = anchorWindow.screen ?? NSScreen.screen(containing: NSEvent.mouseLocation) ?? NSScreen.primaryDisplay
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 8
        let rawX = buttonFrame.midX - size.width / 2
        let x = min(max(visible.minX + margin, rawX), visible.maxX - size.width - margin)
        let y = max(visible.minY + margin, buttonFrame.minY - size.height - 6)

        // Static NSPanel frame with transparent breathing margins so the 120Hz CoreAnimation spring
        // never triggers WindowServer setFrame recalculation on macOS 26 .glassEffect().
        let containerSize = CGSize(
            width: size.width + Self.springSideMargin * 2,
            height: size.height + Self.springBottomMargin + Self.springTopHeadroom
        )
        let containerFrame = NSRect(
            x: x - Self.springSideMargin,
            y: y - Self.springBottomMargin,
            width: containerSize.width,
            height: containerSize.height
        )
        let container = HarborStatusPopoverContainerView(frame: NSRect(origin: .zero, size: containerSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.layer?.masksToBounds = false

        let cornerRadius = CGFloat(Defaults[.liquidGlassCornerRadius])
        let isDarkShadow = Self.isDarkAppearance(in: screen)
        // Outer wrapper keeps GPU shadowPath unclipped while inner canvas clips rounded content.
        let shadowWrapper = NSView(frame: NSRect(x: Self.springSideMargin, y: Self.springBottomMargin, width: size.width, height: size.height))
        shadowWrapper.wantsLayer = true
        shadowWrapper.layer?.backgroundColor = NSColor.clear.cgColor
        shadowWrapper.layer?.masksToBounds = false
        shadowWrapper.layer?.shadowColor = NSColor.black.cgColor
        shadowWrapper.layer?.shadowOpacity = isDarkShadow ? 0.28 : 0.13
        shadowWrapper.layer?.shadowRadius = 15
        shadowWrapper.layer?.shadowOffset = CGSize(width: 0, height: -5)
        shadowWrapper.layer?.shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: size),
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        // Non-flipped wrapper guarantees consistent bottom-left coordinates (y = height is top edge, +offsetY moves up).
        let canvas = NSView(frame: NSRect(origin: .zero, size: size))
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.clear.cgColor
        canvas.layer?.masksToBounds = true
        canvas.layer?.cornerCurve = .continuous
        canvas.layer?.cornerRadius = cornerRadius
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.autoresizingMask = [.width, .height]
        canvas.addSubview(host.view)
        shadowWrapper.addSubview(canvas)
        container.addSubview(shadowWrapper)
        container.interactiveContentView = shadowWrapper

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let panel = HarborStatusPanel(
            contentRect: containerFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        applyPanelAppearance(to: panel)
        panel.contentView = container
        panel.alphaValue = 1.0

        let pivotX = min(max(24, buttonFrame.midX - x), size.width - 24)
        activePivot = CGPoint(x: pivotX, y: size.height)
        activeUpSign = 1
        popoverHost = host
        popoverLayerView = shadowWrapper
        clipCanvasView = canvas

        openedAt = Date()
        isClosing = false
        self.panel = panel
        canvas.layoutSubtreeIfNeeded()
        if !reduceMotion, let layer = shadowWrapper.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0.0
            layer.transform = Self.popoverTransform(scale: 0.90, offsetY: activeUpSign * 11, pivot: activePivot)
            CATransaction.commit()
        }

        panel.orderFrontRegardless()
        panel.makeKey()
        if !reduceMotion {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentationID == id, !self.isClosing, let layer = self.popoverLayerView?.layer else { return }
                self.runOpenSpring(on: layer, fromPresentation: false)
            }
        }
        installActiveObservers(for: panel)
    }

    private static func isDarkAppearance(in screen: NSScreen? = nil) -> Bool {
        switch Defaults[.appAppearance] {
        case .dark: return true
        case .light: return false
        case .system:
            let app = screen.flatMap { _ in NSApp.effectiveAppearance } ?? NSApp.effectiveAppearance
            return app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    private func applyPanelAppearance(to panel: NSPanel) {
        switch Defaults[.appAppearance] {
        case .dark: panel.appearance = NSAppearance(named: .darkAqua)
        case .light: panel.appearance = NSAppearance(named: .aqua)
        case .system: panel.appearance = nil
        }
    }

    private func isInsidePanel(_ point: NSPoint) -> Bool {
        guard let panel else { return false }
        let f = panel.frame
        let popoverRect = NSRect(
            x: f.minX + Self.springSideMargin,
            y: f.minY + Self.springBottomMargin,
            width: Self.fixedPopoverSize.width,
            height: Self.fixedPopoverSize.height
        )
        return popoverRect.contains(point)
    }

    private func updateShadowAppearance(for panel: NSPanel) {
        popoverLayerView?.layer?.shadowOpacity = Self.isDarkAppearance(in: panel.screen) ? 0.28 : 0.13
    }

    private func isOverStatusButton(_ point: NSPoint) -> Bool {
        guard let button = statusItem?.button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point)
    }

    private func closePanel() {
        guard !isClosing, let closingPanel = panel else {
            if !isClosing {
                panel?.orderOut(nil)
                panel = nil
            }
            return
        }
        isClosing = true
        closedAt = Date()
        let closingToken = presentationID
        presentationID = nil
        removeActiveObservers()
        closeTeardownTask?.cancel()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion, let layer = popoverLayerView?.layer else {
            closingPanel.orderOut(nil)
            closingPanel.contentView = nil
            popoverHost = nil
            popoverLayerView = nil
            clipCanvasView = nil
            if self.panel === closingPanel { self.panel = nil }
            isClosing = false
            return
        }

        let fromTransform = layer.presentation()?.transform ?? layer.transform
        let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
        let targetTransform = Self.popoverTransform(scale: 0.925, offsetY: activeUpSign * 9, pivot: activePivot)

        layer.removeAnimation(forKey: "harborPopoverTransform")
        layer.removeAnimation(forKey: "harborPopoverOpacity")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        layer.opacity = 0.0
        CATransaction.commit()

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: fromTransform)
        spring.toValue = NSValue(caTransform3D: targetTransform)
        spring.mass = 1.0
        spring.stiffness = 460
        spring.damping = 38
        spring.initialVelocity = 0
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "harborPopoverTransform")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = 0.0
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.62, 1.0)
        layer.add(fade, forKey: "harborPopoverOpacity")

        closeTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self, self.isClosing, self.panel === closingPanel else { return }
            self.closeTeardownTask = nil
            closingPanel.orderOut(nil)
            closingPanel.contentView = nil
            self.popoverHost = nil
            self.popoverLayerView = nil
            self.clipCanvasView = nil
            self.panel = nil
            if self.presentationID == nil || self.presentationID == closingToken {
                self.isClosing = false
            }
        }
    }
}

private final class FullScreenOnboardingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

class AppDelegate: NSObject, NSApplicationDelegate {

    let isSystemIslandCompanion = !ProcessInfo.processInfo.arguments.contains("--standalone-notch")
        && (ProcessInfo.processInfo.arguments.contains("--system-island-companion")
            || Defaults[.systemIslandCompanionEnabled])
    private var companionTrackingTimer: Timer?
    private var companionTrackingSession: UUID?
    // In the original lifecycle, a created timer also recorded that the
    // click-monitor registration had been attempted (even if denied).
    // Pausing just the timer on lock must not reset that registration state.
    private var companionTrackingLifecycleActive = false
    private var companionTrackingTerminated = false
    private var companionClickMonitor: Any?
    private var companionCheckInFlight = false
    private var lastCompanionBackgroundCheck = Date.distantPast
    private var lastCompanionPoint: NSPoint?
    private var systemIslandClickUntil = Date.distantPast
    private var nativeIslandMayReleaseAt = ProcessInfo.processInfo.systemUptime
    private var nativeIslandVacancy = SystemIslandVacancy()
    private weak var sampledNativeNotchWindow: NSWindow?
    private weak var suppressedNotchWindow: NSWindow?
    private var harborStatusPopover: HarborStatusPopover?
    var statusItem: NSStatusItem?
    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: BoringViewModel] = [:] // UUID -> BoringViewModel
    var window: NSWindow?
    let vm: BoringViewModel = .init()
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    var quickShareService = QuickShareService.shared
    var whatsNewWindow: NSWindow?
    var timer: Timer?
    var closeNotchTask: Task<Void, Never>?
    private struct DisplaySnapshot: Equatable {
        let uuid: String?
        let frame: CGRect
        let visibleFrame: CGRect
        let topInset: CGFloat
        let leftInset: CGFloat
        let bottomInset: CGFloat
        let rightInset: CGFloat
        let backingScaleFactor: CGFloat

        init(_ screen: NSScreen) {
            self.uuid = screen.displayUUID
            self.frame = screen.frame
            self.visibleFrame = screen.visibleFrame
            self.topInset = screen.safeAreaInsets.top
            self.leftInset = screen.safeAreaInsets.left
            self.bottomInset = screen.safeAreaInsets.bottom
            self.rightInset = screen.safeAreaInsets.right
            self.backingScaleFactor = screen.backingScaleFactor
        }
    }

    private var previousDisplaySnapshots: [DisplaySnapshot]?
    private var onboardingWindowController: NSWindowController?
    private var screenLockedObserver: Any?
    private var screenUnlockedObserver: Any?
    @Published private var isScreenLocked = false
    private var fileDragDetector: DragDetector?
    private var clipboardRecordingCancellable: AnyCancellable?
    private var appearanceCancellable: AnyCancellable?
    private var weatherPopupPreference: AnyCancellable?
    private var presentationModeCancellable: AnyCancellable?
    private var displayPreferences = Set<AnyCancellable>()
    private var islandOfferCancellable: AnyCancellable?

    private var isFloatingDockMode: Bool {
        Defaults[.harborPresentationMode] == .floatingDock
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if coordinator.firstLaunch {
            showOnboardingWindow()
        } else {
            SettingsWindowController.shared.showWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        HarborModuleCatalogStore.shared.shutdown()
        NativeDynamicIslandController.shared.stopSync()
        HarborFloatingDockController.shared.stop(animated: false)
        companionTrackingTerminated = true
        stopCompanionTracking()
        NotificationCenter.default.removeObserver(self)
        if let observer = screenLockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenLockedObserver = nil
        }
        if let observer = screenUnlockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenUnlockedObserver = nil
        }
        MusicManager.shared.destroy()
        MainActor.assumeIsolated {
            ClipboardHistoryStore.shared.stop()
        }
        cleanupDragDetectors()
        cleanupWindows()
    }

    @MainActor
    func onScreenLocked(_ notification: Notification) {
        isScreenLocked = true
        // trackSystemIsland rejects every tick while locked; stop scheduling
        // those no-op callbacks rather than waking the main actor.
        pauseCompanionTrackingTimer()
        ClipboardHistoryStore.shared.pauseForScreenLock()
        if !Defaults[.showOnLockScreen] {
            cleanupDragDetectors()
            cleanupWindows()
        } else {
            enableSkyLightOnAllWindows()
        }
    }

    @MainActor
    func onScreenUnlocked(_ notification: Notification) {
        isScreenLocked = false
        ClipboardHistoryStore.shared.resumeFromScreenLock()
        guard !isFloatingDockMode else { return }
        if !Defaults[.showOnLockScreen] {
            adjustWindowPosition(changeAlpha: true)
            setupDragDetectors()
        } else {
            disableSkyLightOnAllWindows()
        }
        resumeCompanionTrackingTimerIfNeeded()
    }
    
    @MainActor
    private func enableSkyLightOnAllWindows() {
        if Defaults[.showOnAllDisplays] {
            windows.values.forEach { window in
                if let skyWindow = window as? BoringNotchSkyLightWindow {
                    skyWindow.enableSkyLight()
                }
            }
        } else {
            if let skyWindow = window as? BoringNotchSkyLightWindow {
                skyWindow.enableSkyLight()
            }
        }
    }
    
    @MainActor
    private func disableSkyLightOnAllWindows() {
        // Delay disabling SkyLight to avoid flicker during unlock transition
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await MainActor.run {
                if Defaults[.showOnAllDisplays] {
                    self.windows.values.forEach { window in
                        if let skyWindow = window as? BoringNotchSkyLightWindow {
                            skyWindow.disableSkyLight()
                        }
                    }
                } else {
                    if let skyWindow = self.window as? BoringNotchSkyLightWindow {
                        skyWindow.disableSkyLight()
                    }
                }
            }
        }
    }

    private func cleanupWindows(shouldInvert: Bool = false) {
        let shouldCleanupMulti = shouldInvert ? !Defaults[.showOnAllDisplays] : Defaults[.showOnAllDisplays]
        
        if shouldCleanupMulti {
            windows.values.forEach { window in
                window.close()
                NotchSpaceManager.shared.notchSpace.windows.remove(window)
            }
            windows.removeAll()
            viewModels.removeAll()
        } else if let window = window {
            window.close()
            NotchSpaceManager.shared.notchSpace.windows.remove(window)
            self.window = nil
        }
    }

    private func observeNotchGeometry() {
        // Capture writes from Settings, onboarding and restored preferences.
        // Use the final value in each frame without rebuilding global monitors.
        Defaults.publisher(keys: [
            Defaults.Keys.notchHeightMode, Defaults.Keys.notchHeight,
            Defaults.Keys.nonNotchHeightMode, Defaults.Keys.nonNotchHeight,
            Defaults.Keys.largerPanel, Defaults.Keys.musicPageExtraHeight
        ], options: [])
        .throttle(for: .milliseconds(16), scheduler: DispatchQueue.main, latest: true)
        .sink { [weak self] _ in
            guard let self else { return }
            if !self.isFloatingDockMode { self.adjustWindowPosition() }
            NotificationCenter.default.post(name: .notchHeightChanged, object: nil)
        }
        .store(in: &displayPreferences)
    }

    private func cleanupDragDetectors() {
        fileDragDetector?.stopMonitoring()
        fileDragDetector = nil
    }

    private func setupDragDetectors() {
        let allDisplays = Defaults[.showOnAllDisplays]
        let hasTarget = allDisplays ? !windows.isEmpty : window != nil && (
            Defaults[.automaticallySwitchDisplay] || NSScreen.screen(withUUID: coordinator.preferredScreenUUID ?? "") != nil)
        guard !isFloatingDockMode, Defaults[.boringShelf], hasTarget,
              !isScreenLocked || Defaults[.showOnLockScreen] else {
            cleanupDragDetectors()
            return
        }
        // Global NSEvent monitors already cover every display. Keep the same
        // monitor across resizes and route state changes to the current windows.
        if let detector = fileDragDetector {
            if detector.fileDragActive { routeFileDrag(true) }
            return
        }
        let detector = DragDetector()
        detector.onFileDragChanged = { [weak self] dragging in
            Task { @MainActor [weak self] in
                guard let self, dragging == (self.fileDragDetector?.fileDragActive ?? false) else { return }
                self.routeFileDrag(dragging)
            }
        }
        fileDragDetector = detector
        detector.startMonitoring()
    }

    private func routeFileDrag(_ active: Bool) {
        if Defaults[.showOnAllDisplays] {
            for window in windows.values {
                (window as? BoringNotchSkyLightWindow)?.setExternalFileDragActive(active)
            }
        } else {
            (window as? BoringNotchSkyLightWindow)?.setExternalFileDragActive(active)
        }
    }

    private var hasSystemIslandHost: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").isEmpty
    }

    private var effectiveSystemIslandCompanion: Bool {
        isSystemIslandCompanion && hasSystemIslandHost
    }

    private func createBoringNotchWindow(for screen: NSScreen, with viewModel: BoringViewModel) -> NSWindow {
        viewModel.usesSystemIslandTrigger = effectiveSystemIslandCompanion && screen.safeAreaInsets.top > 0
        let rect = NSRect(x: 0, y: 0, width: viewModel.requiredWindowWidth, height: viewModel.requiredWindowHeight)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        
        let window = BoringNotchSkyLightWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        if effectiveSystemIslandCompanion && screen.safeAreaInsets.top > 0 {
            window.keepsPhysicalNotchAnchor = true
            window.level = .mainMenu + 1
        }
        
        // Enable SkyLight only when screen is locked
        if isScreenLocked {
            window.enableSkyLight()
        } else {
            window.disableSkyLight()
        }

        let hostingView = NotchHostingView(
            rootView: ContentView()
                .environmentObject(viewModel)
        )
        hostingView.notchViewModel = viewModel
        // The window model owns the panel size. Hosting constraints can
        // otherwise feed animated AppKit child sizes back into the same pass.
        hostingView.sizingOptions = []
        let container = NSView(frame: window.contentView?.bounds ?? NSRect(origin: .zero, size: rect.size))
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
        window.contentView = container

        window.enableShelfFileDrops(for: viewModel)
        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)

        return window
    }

    @MainActor
    private func positionWindow(_ window: NSWindow, on screen: NSScreen, changeAlpha: Bool = false) {
        (window as? BoringNotchSkyLightWindow)?.shelfViewModel?.usesSystemIslandTrigger =
            effectiveSystemIslandCompanion && screen.safeAreaInsets.top > 0
        if let model = (window as? BoringNotchSkyLightWindow)?.shelfViewModel {
            window.setContentSize(CGSize(width: model.requiredWindowWidth, height: model.requiredWindowHeight))
            if !model.usesSystemIslandTrigger { model.systemIslandPresentationActive = false }
        }
        if effectiveSystemIslandCompanion {
            (window as? BoringNotchSkyLightWindow)?.keepsPhysicalNotchAnchor = screen.safeAreaInsets.top > 0
            window.level = screen.safeAreaInsets.top > 0 ? .mainMenu + 1 : .mainMenu + 3
        } else {
            // Keep explicit top-of-screen anchoring on notched or menu-bar displays so AppKit
            // never pushes the panel downward below the menu bar during setFrameOrigin.
            (window as? BoringNotchSkyLightWindow)?.keepsPhysicalNotchAnchor =
                screen.safeAreaInsets.top > 0 || screen.frame.maxY > screen.visibleFrame.maxY
            window.level = .mainMenu + 3
        }
        if changeAlpha {
            window.alphaValue = 0
        }

        let screenFrame = screen.frame
        window.setFrameOrigin(
            NSPoint(
                x: screenFrame.origin.x + (screenFrame.width / 2) - window.frame.width / 2,
                y: screenFrame.origin.y + screenFrame.height - window.frame.height
            ))
        window.alphaValue = 1
        (window as? BoringNotchSkyLightWindow)?.refreshMouseRouting()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme == "notchharbor" else {
                NSWorkspace.shared.open(url)
                continue
            }
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let host = (url.host ?? "open").lowercased()
            let queryItems = comps?.queryItems ?? []
            func query(_ name: String) -> String? {
                queryItems.first(where: { $0.name == name })?.value
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let activities = UnifiedActivities.shared

                switch host {
                case "settings":
                    SettingsWindowController.shared.showWindow()
                    return

                case "island":
                    if let focusID = query("focus"), !focusID.isEmpty {
                        NativeDynamicIslandController.shared.focusAgent(id: focusID)
                    } else if query("action") == "dismiss" {
                        NativeDynamicIslandController.shared.dismissCurrentTransient()
                    } else if query("action") == "test-notify" {
                        NativeDynamicIslandController.shared.sendTestAgentNotification()
                    }
                    return

                case "approve":
                    if let reqStr = query("req"),
                       let reqUUID = UUID(uuidString: reqStr),
                       let choiceStr = query("choice"),
                       let choice = CodexApprovalRequest.Choice(rawValue: choiceStr) {
                        let candidate = activities.proactiveAlerts.first(where: {
                            $0.progress?.requestID?.caseInsensitiveCompare(reqStr) == .orderedSame
                        })
                        let approvalReq = candidate.flatMap { activities.codexApproval(for: $0) }
                        if let approvalReq {
                            _ = await activities.submitCodexApproval(choice, request: approvalReq)
                        } else if let sesStr = query("session"), let sesUUID = UUID(uuidString: sesStr) {
                            _ = await XPCHelperClient.shared.submitCodexApproval(
                                id: reqUUID, sessionID: sesUUID, choice: choice.rawValue
                            )
                        }
                    }
                    return

                case "clipboard":
                    if query("action") == "copy-latest" {
                        ClipboardHistoryStore.shared.copyLatest(expectedID: query("entry"))
                        return
                    }

                case "shelf":
                    if query("action") == "clear-staged" {
                        ShelfStateViewModel.shared.clearStaged(removingFromDisk: false)
                        return
                    }

                default:
                    break
                }

                let tab = query("tab") ?? "agent"
                let activityID = query("id")
                if let activityID, activityID.hasPrefix("weather-warning:") {
                    _ = activities.consumeWeatherPopup(activityID)
                }
                let page: NotchPage = switch tab {
                case "calendar": .calendar
                case "clipboard": .clipboard
                case "shelf": .shelf
                case "music": .music
                default: .agent
                }

                if self.isFloatingDockMode {
                    HarborFloatingDockController.shared.open(page: page, selectedActivityID: activityID)
                    return
                }

                page.activate(coordinator: self.coordinator, activities: activities)
                if page == .agent, let activityID, !activityID.isEmpty {
                    activities.selectActivity(activityID)
                }

                if let (screen, model) = self.primaryNotchContext {
                    self.closeNotchTask?.cancel()
                    self.closeNotchTask = nil
                    self.systemIslandClickUntil = .distantPast
                    self.nativeIslandMayReleaseAt = 0
                    model.systemIslandPresentationActive = false
                    model.deepLinkOpenGraceUntil = Date().addingTimeInterval(1.2)
                    model.awaitingPointerEntryAfterDeepLink = true
                    if page == .agent, let activityID, !activityID.isEmpty {
                        model.selectedAgentID = activityID
                    } else if page != .agent {
                        model.selectedAgentID = nil
                    }
                    let targetWindow: NSWindow? = if Defaults[.showOnAllDisplays], let uuid = screen.displayUUID {
                        self.windows[uuid]
                    } else {
                        self.window
                    }
                    if self.suppressedNotchWindow === targetWindow {
                        self.suppressedNotchWindow = nil
                    }
                    targetWindow?.orderFrontRegardless()
                    withAnimation(NotchPanelMotion.spring(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                        if model.notchState == .closed {
                            model.open()
                        } else {
                            model.notchSize = model.expandedNotchSize
                        }
                    }
                }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if CommandLine.arguments.contains("--floating-dock-acceptance") {
            Task { @MainActor in
                await HarborFloatingDockController.shared.runFloatingDockAcceptance()
            }
            return
        }
        #endif
        SettingsWindowController.shared.previewModel = { [weak self] screen in
            guard let self else { return nil }
            if Defaults[.showOnAllDisplays], let uuid = (screen ?? NSScreen.primaryDisplay)?.displayUUID,
               let model = self.viewModels[uuid] {
                return model
            }
            return self.window.flatMap { ($0 as? BoringNotchSkyLightWindow)?.shelfViewModel }
                ?? self.viewModels.values.first ?? self.vm
        }
        SettingsWindowController.applyAppearancePreference()
        UnifiedActivities.shared.setWeatherWarningPopupsEnabled(Defaults[.notchWeatherWarningPopups])
        weatherPopupPreference = Defaults.publisher(.notchWeatherWarningPopups, options: [])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { UnifiedActivities.shared.setWeatherWarningPopupsEnabled($0) }
        harborStatusPopover = HarborStatusPopover()
        appearanceCancellable = Defaults.publisher(.appAppearance)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in SettingsWindowController.applyAppearancePreference() }
        Task { @MainActor in
            AgentInteraction.shared.startCompletionMonitoring()
            _ = CalendarManager.shared
            GlanceUnlockHost.shared.start()
            ClipboardShelfBridge.shared.start()
        }
        let previewRain = CommandLine.arguments.contains("--preview-rain-alert")
        if previewRain || CommandLine.arguments.contains("--preview-compact-alert") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !self.isScreenLocked, !Task.isCancelled else { return }
                UnifiedActivities.shared.previewCompactAlert(rain: previewRain)
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            forName: Notification.Name.selectedScreenChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition(changeAlpha: true)
                self?.setupDragDetectors()
            }
        }

        observeNotchGeometry()

        // Re-resolve the screen, rather than hiding a fallback window by comparing
        // two IDs. The original preference survives a disconnect/reconnect.
        Defaults.publisher(.automaticallySwitchDisplay, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, change.oldValue != change.newValue, !self.isFloatingDockMode,
                      !Defaults[.showOnAllDisplays] else { return }
                self.adjustWindowPosition()
                self.setupDragDetectors()
            }
            .store(in: &displayPreferences)

        Defaults.publisher(.showOnAllDisplays, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, change.oldValue != change.newValue, !self.isFloatingDockMode else { return }
                self.cleanupWindows(shouldInvert: true)
                self.adjustWindowPosition(changeAlpha: true)
                self.setupDragDetectors()
            }
            .store(in: &displayPreferences)

        Defaults.publisher(.boringShelf, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, change.oldValue != change.newValue else { return }
                if !change.newValue {
                    (self.window as? BoringNotchSkyLightWindow)?.setExternalFileDragActive(false)
                    for window in self.windows.values {
                        (window as? BoringNotchSkyLightWindow)?.setExternalFileDragActive(false)
                    }
                }
                self.setupDragDetectors()
            }
            .store(in: &displayPreferences)

        Defaults.publisher(.expandedDragDetection, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, change.oldValue != change.newValue, self.fileDragDetector?.fileDragActive == true else { return }
                self.routeFileDrag(true)
            }
            .store(in: &displayPreferences)

        // Use closure-based observers for DistributedNotificationCenter and keep tokens for removal
        screenLockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsLocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenLocked(notification)
                }
        }

        screenUnlockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenUnlocked(notification)
                }
        }

        ClipboardHistoryStore.shared.setRecordingEnabled(Defaults[.clipboardHistoryEnabled])
        ClipboardHistoryStore.shared.start()
        clipboardRecordingCancellable = Defaults.publisher(.clipboardHistoryEnabled)
            .sink { change in
                Task { @MainActor in
                    ClipboardHistoryStore.shared.setRecordingEnabled(change.newValue)
                }
            }

        DesktopLyricsController.shared.start()
        AirPodsBottomSheetController.shared.start()
        KeyboardShortcuts.onKeyUp(for: .openFoliaLyrics) {
            Task { @MainActor in DesktopLyricsController.shared.toggle() }
        }

        KeyboardShortcuts.onKeyUp(for: .agentVoiceReply) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isScreenLocked else { return }
                if self.isFloatingDockMode {
                    HarborFloatingDockController.shared.floatingVM.agentVoiceHotkey = UUID()
                    return
                }
                let editing = self.viewModels.values.first(where: \.isAgentReplyEditing)
                let screen = NSScreen.screen(containing: NSEvent.mouseLocation)
                let underPointer = screen?.displayUUID.flatMap { self.viewModels[$0] }
                let active = editing ?? underPointer ?? self.vm
                self.closeNotchTask?.cancel()
                active.agentVoiceHotkey = UUID()
            }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleNotchOpen) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.isFloatingDockMode {
                    HarborFloatingDockController.shared.toggle()
                    return
                }
                let mouseLocation = NSEvent.mouseLocation

                var viewModel = self.vm

                if Defaults[.showOnAllDisplays] {
                    if let screen = NSScreen.screen(containing: mouseLocation),
                       let uuid = screen.displayUUID,
                       let screenViewModel = self.viewModels[uuid] {
                        viewModel = screenViewModel
                    }
                }

                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil

                switch viewModel.notchState {
                case .closed:
                    await MainActor.run {
                        viewModel.open()
                    }

                    let task = Task { [weak viewModel] in
                        do {
                            try await Task.sleep(for: .seconds(3))
                            await MainActor.run {
                                guard let viewModel, !viewModel.isMouseHovering(),
                                      !viewModel.isPanelPinned,
                                      !viewModel.anyDropZoneTargeting,
                                      !ShelfSelectionModel.shared.isDragging,
                                      !ShelfStateViewModel.shared.isLoading else { return }
                                viewModel.close()
                            }
                        } catch { }
                    }
                    self.closeNotchTask = task
                case .open:
                    await MainActor.run {
                        viewModel.close()
                    }
                }
            }
        }

        if !isFloatingDockMode {
            if !Defaults[.showOnAllDisplays] {
                if let initialScreen = NSScreen.primaryDisplay ?? NSScreen.screens.first {
                    let viewModel = self.vm
                    let window = createBoringNotchWindow(for: initialScreen, with: viewModel)
                    self.window = window
                    adjustWindowPosition(changeAlpha: true)
                }
            } else {
                adjustWindowPosition(changeAlpha: true)
            }
            setupDragDetectors()
        } else {
            cleanupDragDetectors()
            cleanupWindows()
            HarborFloatingDockController.shared.start()
        }

        presentationModeCancellable = Defaults.publisher(.harborPresentationMode, options: [])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyPresentationMode()
            }

        NotchSpotlightGuideController.shared.onRequestOpenNotch = { [weak self] in
            guard let self else { return }
            self.closeNotchTask?.cancel()
            self.closeNotchTask = nil
            self.coordinator.firstLaunch = false
            self.coordinator.isOnboardingActive = false
            if let (screen, model) = self.primaryNotchContext {
                if Defaults[.showOnAllDisplays], let uuid = screen.displayUUID {
                    self.windows[uuid]?.orderFrontRegardless()
                } else {
                    self.window?.orderFrontRegardless()
                }
                withAnimation(NotchPanelMotion.spring(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    if model.notchState == .closed {
                        model.open()
                    } else {
                        model.notchSize = model.expandedNotchSize
                    }
                }
            }
        }

        NotchSpotlightGuideController.shared.onRequestCollapseNotch = { [weak self] in
            guard let self else { return }
            self.closeNotchTask?.cancel()
            self.closeNotchTask = nil
            self.coordinator.firstLaunch = false
            self.coordinator.isOnboardingActive = false
            if let (screen, model) = self.primaryNotchContext {
                if Defaults[.showOnAllDisplays], let uuid = screen.displayUUID {
                    self.windows[uuid]?.orderFrontRegardless()
                } else {
                    self.window?.orderFrontRegardless()
                }
                withAnimation(NotchPanelMotion.presentation()) {
                    model.close(allowDuringGuide: true)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.showOnboardingTutorial, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                let kind = notification.object as? String
                if kind == "permissions-wizard" {
                    self?.showOnboardingWindow(step: .welcome)
                } else if kind == "stage-spotlight" {
                    HarborFullScreenGuideController.shared.start(force: true)
                } else if self?.isFloatingDockMode == true {
                    HarborFullScreenGuideController.shared.start(force: true)
                } else {
                    SettingsWindowController.shared.close()
                    NSApp.deactivate()
                    NotchSpotlightGuideController.shared.start(force: true)
                }
            }
        }

        if CommandLine.arguments.contains("--spotlight-guide") || coordinator.firstLaunch || !HarborFullScreenGuideController.shared.hasCompleted {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(480))
                self.coordinator.firstLaunch = false
                HarborFullScreenGuideController.shared.start(force: true)
            }
            if coordinator.firstLaunch { playWelcomeSound() }
        } else if CommandLine.arguments.contains("--onboarding") {
            DispatchQueue.main.async {
                self.showOnboardingWindow()
            }
        } else if MusicManager.shared.isNowPlayingDeprecated
            && Defaults[.mediaController] == .nowPlaying
        {
            DispatchQueue.main.async {
                self.showOnboardingWindow(step: .musicPermission)
            }
        }
        previousDisplaySnapshots = NSScreen.screens.map(DisplaySnapshot.init)

        if isSystemIslandCompanion && !isFloatingDockMode {
            startCompanionTracking()
        }

        // The initial value covers a cold start in dock mode. Wait for the
        // transition (and any first-run guide) to finish before asking once.
        islandOfferCancellable = Defaults.publisher(.harborPresentationMode)
            .map(\.newValue)
            .combineLatest(HarborFullScreenGuideController.shared.$isPresented, $isScreenLocked)
            .map { mode, guiding, locked in mode == .floatingDock && !guiding && !locked }
            .removeDuplicates()
            .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
            .first(where: { $0 })
            .sink { _ in
                NativeDynamicIslandController.shared.presentLaunchPromptIfNeeded()
            }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            DynamicEnablerPatchManager.shared.refreshStatus()
            if self.isFloatingDockMode && Defaults[.nativeDynamicIslandEnabled] && Defaults[.autoLaunchDynamicEnablerPatch] {
                DynamicEnablerPatchManager.shared.launchPatchIfNeededSilently()
            }
            NativeDynamicIslandController.shared.bootstrapOnLaunch()
        }
    }

    @MainActor
    private func applyPresentationMode() {
        if isFloatingDockMode {
            stopCompanionTracking()
            cleanupDragDetectors()

            let isDetaching = HarborFloatingDockController.shared.isDetachingFromNotch
            let fadingWindows: [NSWindow] = Defaults[.showOnAllDisplays]
                ? Array(windows.values)
                : (window.map { [$0] } ?? [])
            if !fadingWindows.isEmpty {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = isDetaching ? 0.14 : 0.18
                    ctx.allowsImplicitAnimation = true
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    for w in fadingWindows {
                        w.animator().alphaValue = 0
                    }
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isFloatingDockMode else { return }
                        self.cleanupWindows()
                    }
                })
            } else {
                cleanupWindows()
            }

            if !isDetaching {
                HarborFloatingDockController.shared.start(animated: true)
            }
            NativeDynamicIslandController.shared.setEnabled(Defaults[.nativeDynamicIslandEnabled])
        } else {
            NativeDynamicIslandController.shared.setEnabled(false)
            let mergedFromDroplet = HarborFloatingDockController.shared.consumeNotchMergeFlag()

            // Pre-create and lay out the notch window strictly anchored at its exact top-of-screen frame
            // (never offset origin.y upward above screen.frame.maxY, which causes top-edge clipping).
            self.adjustWindowPosition(changeAlpha: true)
            let newWindows: [NSWindow] = Defaults[.showOnAllDisplays]
                ? Array(self.windows.values)
                : (self.window.map { [$0] } ?? [])
            for w in newWindows {
                w.alphaValue = 0
                w.layoutIfNeeded()
            }
            self.setupDragDetectors()
            if self.isSystemIslandCompanion && !self.companionTrackingLifecycleActive {
                self.startCompanionTracking()
            }

            // Overlap Dock exit and Notch entrance on the next runloop tick for silky 120Hz handoff.
            HarborFloatingDockController.shared.stop(animated: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isFloatingDockMode else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = mergedFromDroplet ? 0.18 : 0.22
                    ctx.allowsImplicitAnimation = true
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    for w in newWindows {
                        w.animator().alphaValue = 1
                    }
                }
                if mergedFromDroplet, let (_, model) = self.primaryNotchContext {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !self.isFloatingDockMode else { return }
                        withAnimation(NotchPanelMotion.spring(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                            model.open()
                        }
                    }
                }
            }
        }
    }

    func playWelcomeSound() {
        NSSound(named: "Glass")?.play()
    }

    func deviceHasNotch() -> Bool {
        if #available(macOS 12.0, *) {
            for screen in NSScreen.screens {
                if screen.safeAreaInsets.top > 0 {
                    return true
                }
            }
        }
        return false
    }

    @objc func screenConfigurationDidChange() {
        let currentSnapshots = NSScreen.screens.map(DisplaySnapshot.init)
        let previous = previousDisplaySnapshots ?? []
        let topologyChanged =
            currentSnapshots.count != previous.count
            || Set(currentSnapshots.compactMap(\.uuid)) != Set(previous.compactMap(\.uuid))
        let geometryChanged = currentSnapshots != previous

        previousDisplaySnapshots = currentSnapshots

        if topologyChanged {
            DispatchQueue.main.async { [weak self] in
                self?.cleanupWindows()
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        } else if geometryChanged {
            // Re-anchor and resize in place when only visibleFrame (Dock/menu bar/Spaces),
            // safeAreaInsets, or backingScaleFactor changes, preserving open notch state.
            DispatchQueue.main.async { [weak self] in
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        }
    }

    @objc func adjustWindowPosition(changeAlpha: Bool = false) {
        guard !isScreenLocked || Defaults[.showOnLockScreen] else { return }
        if isFloatingDockMode {
            cleanupWindows()
            cleanupDragDetectors()
            return
        }
        if Defaults[.showOnAllDisplays] {
            let currentScreenUUIDs = Set(NSScreen.screens.compactMap { $0.displayUUID })

            // Remove windows for screens that no longer exist
            for uuid in windows.keys where !currentScreenUUIDs.contains(uuid) {
                if let window = windows[uuid] {
                    window.close()
                    NotchSpaceManager.shared.notchSpace.windows.remove(window)
                    windows.removeValue(forKey: uuid)
                    viewModels.removeValue(forKey: uuid)
                }
            }

            // Create or update windows for all screens
            for screen in NSScreen.screens {
                guard let uuid = screen.displayUUID else { continue }
                
                if windows[uuid] == nil {
                    let viewModel = BoringViewModel(screenUUID: uuid)
                    let window = createBoringNotchWindow(for: screen, with: viewModel)

                    windows[uuid] = window
                    viewModels[uuid] = viewModel
                }

                if let window = windows[uuid], let viewModel = viewModels[uuid] {
                    positionWindow(window, on: screen, changeAlpha: changeAlpha)
                    viewModel.refreshNotchSize(screenUUID: uuid)
                }
            }
        } else {
            let selectedScreen: NSScreen

            if let preferredScreen = NSScreen.screen(withUUID: coordinator.preferredScreenUUID ?? "") {
                coordinator.selectedScreenUUID = coordinator.preferredScreenUUID ?? ""
                selectedScreen = preferredScreen
            } else if Defaults[.automaticallySwitchDisplay], let mainScreen = NSScreen.main,
                      let mainUUID = mainScreen.displayUUID {
                coordinator.selectedScreenUUID = mainUUID
                selectedScreen = mainScreen
            } else {
                if let window = window {
                    window.alphaValue = 0
                }
                return
            }

            vm.screenUUID = selectedScreen.displayUUID

            if window == nil {
                window = createBoringNotchWindow(for: selectedScreen, with: vm)
            }

            if let window = window {
                positionWindow(window, on: selectedScreen, changeAlpha: changeAlpha)
                vm.refreshNotchSize(screenUUID: selectedScreen.displayUUID)
            }
        }
    }

    @MainActor
    private func startCompanionTracking() {
        guard !companionTrackingTerminated, !companionTrackingLifecycleActive,
              isSystemIslandCompanion, !isFloatingDockMode else { return }
        companionTrackingLifecycleActive = true
        resumeCompanionTrackingTimerIfNeeded()
        companionClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.yieldAfterSystemIslandClick() }
        }
    }

    @MainActor
    private func resumeCompanionTrackingTimerIfNeeded() {
        // Unlock only resumes the timer. Keep the click-monitor lifecycle
        // unchanged, even if the original monitor registration failed.
        guard !companionTrackingTerminated, companionTrackingLifecycleActive,
              isSystemIslandCompanion, !isFloatingDockMode, !isScreenLocked,
              companionTrackingTimer == nil else { return }
        let session = UUID()
        companionTrackingSession = session
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.companionTrackingSession == session else { return }
                self.trackSystemIsland()
            }
        }
        timer.tolerance = 0.05
        companionTrackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor
    private func pauseCompanionTrackingTimer() {
        // A tick may have queued its MainActor Task before invalidation.
        // A later unlock cannot make that old tick current again.
        companionTrackingSession = nil
        companionTrackingTimer?.invalidate()
        companionTrackingTimer = nil
    }

    @MainActor
    private func stopCompanionTracking() {
        companionTrackingLifecycleActive = false
        pauseCompanionTrackingTimer()
        if let companionClickMonitor {
            NSEvent.removeMonitor(companionClickMonitor)
            self.companionClickMonitor = nil
        }
    }

    @MainActor
    private func notchOnBuiltInScreen() -> (NSScreen, NSWindow, BoringViewModel)? {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let id = screen.displayUUID else { return nil }
        if Defaults[.showOnAllDisplays], let window = windows[id], let model = viewModels[id] {
            return (screen, window, model)
        }
        if let window, window.screen?.displayUUID == id { return (screen, window, vm) }
        return nil
    }

    @MainActor
    private func yieldAfterSystemIslandClick() {
        guard !isScreenLocked, let (_, window, model) = notchOnBuiltInScreen(),
              model.usesSystemIslandTrigger,
              Date() >= model.deepLinkOpenGraceUntil else { return }
        let point = NSEvent.mouseLocation
        guard model.isOverNativeIsland(point) else { return }
        systemIslandClickUntil = Date().addingTimeInterval(0.65)
        yieldNotchWindow(window, model: model)
    }

    @MainActor
    private func yieldNotchWindow(_ window: NSWindow, model: BoringViewModel) {
        model.lastConfirmedNativeVacancyAt = nil
        model.systemIslandPresentationActive = true
        if model.notchState == .open {
            closeNotchTask?.cancel()
            let animation: Animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? HarborMotion.snappy
                : NotchPanelMotion.close()
            withAnimation(animation) { model.close() }
        }
        // Keep the window mounted so its closing spring can finish. The native
        // island is already above it; only interaction and reopening are gated.
        if suppressedNotchWindow !== window {
            suppressedNotchWindow = window
        }
    }

    @MainActor
    private func trackSystemIsland() {
        guard !isScreenLocked, !companionCheckInFlight,
              let (screen, window, model) = notchOnBuiltInScreen() else { return }
        if model.nativeIslandOwnsClosedShell && model.notchState == .closed && !isNearIsland(screen) {
            return
        }
        let confirmWings = model.showsRunningAgent &&
            (model.nativeWingReleaseCheckAt != nil || nativeIslandVacancy.awaitingConfirmation)
        let interactive = isNearIsland(screen) || model.notchState == .open || suppressedNotchWindow === window || confirmWings
        guard interactive || (model.showsRunningAgent && Date().timeIntervalSince(lastCompanionBackgroundCheck) >= 1),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let point = NSEvent.mouseLocation
        let stationary = lastCompanionPoint == point
        lastCompanionPoint = point
        if stationary && model.notchState == .open && !confirmWings && suppressedNotchWindow !== window
            && Date().timeIntervalSince(lastCompanionBackgroundCheck) < 0.7 { return }
        lastCompanionBackgroundCheck = Date()
        let display = CGDisplayBounds(id.uint32Value)
        let notchHeight = screen.safeAreaInsets.top
        let sampledAt = ProcessInfo.processInfo.systemUptime
        companionCheckInFlight = true
        Task { @MainActor [weak self, weak window, weak model] in
            var snapshot = await Task.detached(priority: .utility) {
                SystemIslandAccessibility.snapshot(on: display, notchHeight: notchHeight)
            }.value
            guard let self else { return }
            self.companionCheckInFlight = false
            guard let window, let model, !self.isScreenLocked,
                  self.notchOnBuiltInScreen()?.1 === window else { return }
            if self.sampledNativeNotchWindow !== window {
                self.nativeIslandVacancy = SystemIslandVacancy()
                self.sampledNativeNotchWindow = window
                model.lastConfirmedNativeVacancyAt = nil
            }
            // A transient empty Accessibility snapshot can leave the native island
            // on screen. Corroborate it before releasing the Agent wings.
            if snapshot.reservedWidth == nil || (snapshot.reservedWidth == 0 && !snapshot.expanded) {
                let hit = SystemIslandAccessibility.hitTestSnapshot(on: screen, ownWindow: window.windowNumber)
                snapshot.expanded = snapshot.expanded || hit.expanded
                snapshot.reservedWidth = hit.reservedWidth
            }
            let now = ProcessInfo.processInfo.systemUptime
            let compactActive = (snapshot.reservedWidth ?? 0) > 0
            let vacant = self.nativeIslandVacancy.observe(width: snapshot.reservedWidth,
                expanded: snapshot.expanded, at: now, since: model.nativeWingReleaseCheckAt)
            if snapshot.expanded { self.nativeIslandMayReleaseAt = now + 0.48 }
            let reservedWidth = compactActive ? snapshot.reservedWidth
                : vacant ? 0 : model.systemIslandReservedWidth
            if model.systemIslandReservedWidth != reservedWidth {
                model.systemIslandReservedWidth = reservedWidth
                if window.frame.width != model.requiredWindowWidth { self.positionWindow(window, on: screen) }
            }
            if let closeTime = model.nativeWingReleaseCheckAt,
               vacant || (compactActive && !snapshot.expanded && now - closeTime >= 0.65) {
                model.nativeWingReleaseCheckAt = nil
            }
            if let width = snapshot.compactWidth,
               width > model.systemIslandWidth + 2 || (model.notchState == .closed && abs(width - model.systemIslandWidth) > 2) {
                model.systemIslandWidth = width
                if window.frame.width != model.requiredWindowWidth { self.positionWindow(window, on: screen) }
            }
            if Date() < model.deepLinkOpenGraceUntil {
                model.systemIslandPresentationActive = false
                if self.suppressedNotchWindow === window { self.suppressedNotchWindow = nil }
            } else if snapshot.expanded || now < self.nativeIslandMayReleaseAt || Date() < self.systemIslandClickUntil {
                self.yieldNotchWindow(window, model: model)
            } else {
                // A screen/lock transition may recreate the window. Always
                // release the gate once the native presentation has ended.
                model.lastConfirmedNativeVacancyAt = vacant ? sampledAt : nil
                model.systemIslandPresentationActive = false
                if self.suppressedNotchWindow === window { self.suppressedNotchWindow = nil }
            }
        }
    }

    @MainActor
    private func isNearIsland(_ screen: NSScreen) -> Bool {
        let point = NSEvent.mouseLocation
        return screen.frame.contains(point) && abs(point.x - screen.frame.midX) <= 330
            && point.y >= screen.frame.maxY - 72
    }

    @objc func togglePopover(_ sender: Any?) {
        if window?.isVisible == true {
            window?.orderOut(nil)
        } else {
            window?.orderFrontRegardless()
        }
    }

    @objc func showMenu() {
        statusItem?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func quitAction() {
        NSApplication.shared.terminate(self)
    }

    @MainActor
    private var primaryNotchContext: (NSScreen, BoringViewModel)? {
        if let (screen, _, model) = notchOnBuiltInScreen() {
            return (screen, model)
        }
        let screen = window?.screen ?? NSScreen.primaryDisplay ?? NSScreen.screens.first
        guard let screen else { return nil }
        if Defaults[.showOnAllDisplays], let uuid = screen.displayUUID, let model = viewModels[uuid] {
            return (screen, model)
        }
        return (screen, vm)
    }

    @MainActor
    private func syncRealNotchDuringOnboarding(to page: NotchPage) {
        guard let (_, model) = primaryNotchContext else { return }
        closeNotchTask?.cancel()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(NotchPanelMotion.spring(reduceMotion: reduceMotion)) {
            let target: NotchPage = (page == .shelf && !Defaults[.boringShelf]) ? .music : page
            target.activate(coordinator: coordinator, activities: UnifiedActivities.shared)
            if model.notchState == .closed {
                model.open()
            } else {
                model.notchSize = model.expandedNotchSize
            }
        }
    }

    @MainActor
    private func showOnboardingWindow(step: OnboardingStep = .welcome) {
        coordinator.isOnboardingActive = true
        if let existing = onboardingWindowController?.window {
            existing.alphaValue = 1
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }

        let onboardingWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        onboardingWindow.center()
        onboardingWindow.title = "Notch Harbor"
        onboardingWindow.titlebarAppearsTransparent = true
        onboardingWindow.titleVisibility = .hidden
        onboardingWindow.isMovableByWindowBackground = true
        onboardingWindow.standardWindowButton(.miniaturizeButton)?.isHidden = true
        onboardingWindow.standardWindowButton(.zoomButton)?.isHidden = true
        onboardingWindow.contentView = NSHostingView(
            rootView: OnboardingView(
                step: step,
                onFinish: { [weak self, weak onboardingWindow] in
                    onboardingWindow?.orderOut(nil)
                    onboardingWindow?.close()
                    self?.onboardingWindowController = nil
                    self?.coordinator.firstLaunch = false
                    self?.coordinator.isOnboardingActive = false
                    NSApp.deactivate()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                        NotchSpotlightGuideController.shared.start(force: true)
                    }
                },
                onSkipGuide: { [weak self, weak onboardingWindow] in
                    NotchSpotlightGuideController.shared.hasCompleted = true
                    onboardingWindow?.orderOut(nil)
                    onboardingWindow?.close()
                    self?.onboardingWindowController = nil
                    self?.coordinator.firstLaunch = false
                    self?.coordinator.isOnboardingActive = false
                    NSApp.deactivate()
                },
                onOpenSettings: { [weak self, weak onboardingWindow] in
                    NotchSpotlightGuideController.shared.hasCompleted = true
                    onboardingWindow?.orderOut(nil)
                    onboardingWindow?.close()
                    self?.onboardingWindowController = nil
                    self?.coordinator.firstLaunch = false
                    self?.coordinator.isOnboardingActive = false
                    SettingsWindowController.shared.showWindow()
                }
            )
        )
        onboardingWindow.isRestorable = false
        onboardingWindow.identifier = NSUserInterfaceItemIdentifier("OnboardingWindow")

        onboardingWindowController = NSWindowController(window: onboardingWindow)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow.makeKeyAndOrderFront(nil)
        onboardingWindow.orderFrontRegardless()
    }
}

extension Notification.Name {
    static let showOnboardingTutorial = Notification.Name("ShowOnboardingTutorial")
    static let selectedScreenChanged = Notification.Name("SelectedScreenChanged")
    static let notchHeightChanged = Notification.Name("NotchHeightChanged")
}

extension CGRect: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(origin.x)
        hasher.combine(origin.y)
        hasher.combine(size.width)
        hasher.combine(size.height)
    }

    public static func == (lhs: CGRect, rhs: CGRect) -> Bool {
        return lhs.origin == rhs.origin && lhs.size == rhs.size
    }
}
