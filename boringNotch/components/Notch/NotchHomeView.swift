//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import Combine
import CoreText
import Defaults
import Pow
import SwiftUI
import WebKit

private struct MusicPageSignalKey: EnvironmentKey {
    static let defaultValue: MusicSpectrumSignal? = nil
}

extension EnvironmentValues {
    var musicPageSignal: MusicSpectrumSignal? {
        get { self[MusicPageSignalKey.self] }
        set { self[MusicPageSignalKey.self] = newValue }
    }
}


private final class LyricsDragSurface: NSView {
    var onDragBegin: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        onDragBegin?()
        window?.performDrag(with: event)
    }
}

private struct LyricsDragArea: NSViewRepresentable {
    let onDragBegin: () -> Void
    func makeNSView(context: Context) -> LyricsDragSurface {
        let view = LyricsDragSurface()
        view.onDragBegin = onDragBegin
        return view
    }
    func updateNSView(_ view: LyricsDragSurface, context: Context) { view.onDragBegin = onDragBegin }
}

private final class DesktopLyricsHoverHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

private final class DesktopLyricsPanel: NSPanel {
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc var _hasKeyAppearance: Bool { true }
    @objc var _hasActiveAppearance: Bool { true }
    @objc var _hasMainAppearance: Bool { true }
    @objc var _hasActiveControls: Bool { true }
    @objc var _hasActiveAppearanceIgnoringKeyFocus: Bool { true }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var isDragEnabled: Bool = false
    var onDragStarted: (() -> Void)?
    private var dragDownScreenPoint: NSPoint?
    private var dragDownEvent: NSEvent?

    private func isInteractiveControl(at windowPoint: NSPoint) -> Bool {
        var cursor = contentView?.hitTest(windowPoint)
        while let view = cursor {
            if view is NSControl { return true }
            cursor = view.superview
        }
        return false
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            orderFrontRegardless()
            if isDragEnabled && !isInteractiveControl(at: event.locationInWindow) {
                dragDownScreenPoint = NSEvent.mouseLocation
                dragDownEvent = event
            } else {
                dragDownScreenPoint = nil
                dragDownEvent = nil
            }
            super.sendEvent(event)
        case .leftMouseDragged:
            if isDragEnabled, let start = dragDownScreenPoint, let downEvent = dragDownEvent {
                let current = NSEvent.mouseLocation
                if hypot(current.x - start.x, current.y - start.y) >= 5.0 {
                    dragDownScreenPoint = nil
                    dragDownEvent = nil
                    onDragStarted?()
                    performDrag(with: downEvent)
                    return
                }
            }
            super.sendEvent(event)
        case .leftMouseUp:
            dragDownScreenPoint = nil
            dragDownEvent = nil
            super.sendEvent(event)
        default:
            super.sendEvent(event)
        }
    }
}

enum DesktopLyricsStyle: String, CaseIterable, Identifiable {
    case stage3d
    case kinetic
    case karaoke
    case duet
    case vertical
    case minimal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stage3d: return "莫奈流光"
        case .kinetic: return "跃动 PV"
        case .karaoke: return "浮名流光"
        case .duet: return "对位群唱"
        case .vertical: return "诗意竖排"
        case .minimal: return "极简灵动"
        }
    }

    var symbol: String {
        switch self {
        case .stage3d: return "sparkles"
        case .kinetic: return "waveform.path.ecg"
        case .karaoke: return "text.aligncenter"
        case .duet: return "rectangle.split.2x1"
        case .vertical: return "text.justify.right"
        case .minimal: return "minus.rectangle"
        }
    }

    func next() -> DesktopLyricsStyle {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .stage3d }
        return all[(idx + 1) % all.count]
    }

    func previous() -> DesktopLyricsStyle {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .stage3d }
        return all[(idx - 1 + all.count) % all.count]
    }

    static let styleKey = "desktopLyricsStyle"

    static func resolved(from defaults: UserDefaults = .standard) -> DesktopLyricsStyle {
        if let raw = defaults.string(forKey: Self.styleKey),
           let style = DesktopLyricsStyle(rawValue: raw) {
            return style
        }
        if defaults.bool(forKey: "desktopLyricsPopMode") { return .kinetic }
        if defaults.bool(forKey: "desktopLyricsHorizontal") { return .duet }
        return .stage3d
    }
}

@MainActor
final class DesktopLyricsController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = DesktopLyricsController()
    static let autoOpenKey = "desktopLyricsAutoOpen"
    static let lineCountKey = "desktopLyricsLineCount"
    nonisolated static let styleKey = DesktopLyricsStyle.styleKey
    @Published private(set) var isVisible = false
    @Published private(set) var isEditing = false
    @Published private(set) var controlsVisible = false
    @Published private(set) var isHovered = false
    @Published private(set) var controlsAbove = false
    private var panel: DesktopLyricsPanel?
    private var playbackObserver: AnyCancellable?
    private var displayObserver: AnyCancellable?
    private var appearanceObservers: Set<AnyCancellable> = []
    private var dragTracking: Task<Void, Never>?
    private var hoverHideTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private let audioSpectrum = MusicSpectrumSignal()
    private var audioPushTask: Task<Void, Never>?

    private func applyAppearance() {
        guard let panel else { return }
        let preset = Defaults[.lyricsGlassPreset]
        if preset == .pureBlack || (Defaults[.lyricsGlassUserCustomized] && preset == .siriFade) {
            panel.appearance = NSAppearance(named: .darkAqua)
            return
        }
        switch Defaults[.appAppearance] {
        case .dark: panel.appearance = NSAppearance(named: .darkAqua)
        case .light: panel.appearance = NSAppearance(named: .aqua)
        case .system: panel.appearance = nil
        }
    }

    private func reconcileAudioReactive() {
        let enabled = UserDefaults.standard.object(forKey: "desktopLyricsAudioReactive") as? Bool ?? true
        let shouldRun = isVisible && enabled && MusicManager.shared.isPlaying
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldRun {
            audioSpectrum.setActive(true)
            guard audioPushTask == nil else { return }
            audioPushTask = Task { @MainActor [weak self] in
                var wasAudible = false
                while !Task.isCancelled {
                    guard let self else { return }
                    if self.audioSpectrum.audible {
                        wasAudible = true
                        let bands = self.audioSpectrum.lightResponse()
                        var bass: Float = 0
                        for i in 0..<5 { bass += bands[i] }
                        var mid: Float = 0
                        for i in 5..<11 { mid += bands[i] }
                        let energy = min(1.0, max(0.0, Double((bass / 5.0) * 0.65 + (mid / 6.0) * 0.35)))
                        FoliaWebViewHost.desktop.pushAudioPower(energy)
                    } else if wasAudible {
                        wasAudible = false
                        FoliaWebViewHost.desktop.pushAudioPower(0)
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        } else {
            audioPushTask?.cancel()
            audioPushTask = nil
            audioSpectrum.setActive(false)
            FoliaWebViewHost.desktop.pushAudioPower(0)
        }
    }

    func refreshAudioReactiveSetting() {
        reconcileAudioReactive()
    }

    func setHovered(_ hovering: Bool) {
        guard isEditing else {
            isHovered = false
            controlsVisible = false
            return
        }
        isHovered = hovering
        if hovering {
            hoverHideTask?.cancel()
            hoverHideTask = nil
            if !controlsVisible { controlsVisible = true }
        } else {
            scheduleControlsFade(delay: 1.15)
        }
    }

    func revealControlsTemporarily(delay: TimeInterval = 2.6) {
        guard isEditing else { return }
        hoverHideTask?.cancel()
        controlsVisible = true
        scheduleControlsFade(delay: delay)
    }

    private func scheduleControlsFade(delay: TimeInterval) {
        hoverHideTask?.cancel()
        hoverHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard let self, !Task.isCancelled, self.isEditing else { return }
            if self.isHovered || self.dragTracking != nil { return }
            let hasPopupMenu = NSApp.windows.contains {
                $0.isVisible && ($0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue || $0 is NSColorPanel)
            }
            if hasPopupMenu {
                self.scheduleControlsFade(delay: 0.85)
                return
            }
            self.controlsVisible = false
        }
    }

    private static var desktopLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    func start() {
        guard playbackObserver == nil else { return }
        for name in ["NotoSansSC", "NotoSerifSC"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        playbackObserver = MusicManager.shared.$isPlaying.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                Task { @MainActor in
                    if playing && UserDefaults.standard.bool(forKey: Self.autoOpenKey) {
                        self?.show()
                    }
                    self?.reconcileAudioReactive()
                }
            }
        displayObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.updateHeightForSettings(animated: false)
                    self?.keepOnScreen(animated: false)
                }
            }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcileAudioReactive() }
            .store(in: &appearanceObservers)
        Defaults.publisher(.appAppearance)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyAppearance() }
            .store(in: &appearanceObservers)
        Defaults.publisher(.lyricsGlassPreset)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyAppearance() }
            .store(in: &appearanceObservers)
        Defaults.publisher(.lyricsGlassUserCustomized)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyAppearance() }
            .store(in: &appearanceObservers)
    }

    func autoOpenSettingChanged(_ enabled: Bool) {
        if enabled && MusicManager.shared.isPlaying { show() }
    }

    func toggle() {
        if isVisible {
            dragTracking?.cancel()
            dragTracking = nil
            hoverHideTask?.cancel()
            hoverHideTask = nil
            hideTask?.cancel()
            setEditing(false)
            isVisible = false
            reconcileAudioReactive()
            MusicManager.shared.setDesktopLyricsVisible(false)
            guard let activePanel = panel else { return }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if reduceMotion {
                activePanel.orderOut(nil)
                activePanel.alphaValue = 1.0
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.64, 1.0)
                activePanel.animator().alphaValue = 0.0
            })
            hideTask = Task { @MainActor [weak self, weak activePanel] in
                try? await Task.sleep(for: .milliseconds(190))
                guard !Task.isCancelled, let self, !self.isVisible else { return }
                self.hideTask = nil
                activePanel?.orderOut(nil)
                activePanel?.alphaValue = 1.0
            }
            return
        }
        show()
    }

    func subtitleButtonPressed() {
        if !isVisible || !isEditing { setEditing(true) }
        else { toggle() }
    }

    private static func availableFrame(_ screen: NSScreen) -> NSRect {
        var usable = screen.visibleFrame
        let reportedMenuBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let unreservedMenuBar = max(0, screen.effectiveMenuBarHeight - reportedMenuBar)
        usable.size.height = max(200, usable.size.height - unreservedMenuBar)
        var frame = usable.insetBy(dx: 12, dy: 12)
        if (CFPreferencesCopyAppValue("autohide" as CFString, "com.apple.dock" as CFString) as? Bool) == true {
            let position = CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String ?? "bottom"
            let tile = (CFPreferencesCopyAppValue("tilesize" as CFString, "com.apple.dock" as CFString) as? NSNumber)?.doubleValue ?? 48
            let magnifies = (CFPreferencesCopyAppValue("magnification" as CFString, "com.apple.dock" as CFString) as? Bool) == true
            let large = (CFPreferencesCopyAppValue("largesize" as CFString, "com.apple.dock" as CFString) as? NSNumber)?.doubleValue ?? tile
            let dimension = position == "bottom" ? frame.height : frame.width
            let reserve = min(max(0, dimension - 200), max(54, CGFloat(magnifies ? max(tile, large) : tile) + 12))
            switch position {
            case "left": frame.origin.x += reserve; frame.size.width -= reserve
            case "right": frame.size.width -= reserve
            default: frame.origin.y += reserve; frame.size.height -= reserve
            }
        }
        return frame
    }

    private static func constrained(_ rect: NSRect, to frame: NSRect) -> NSRect {
        let width = min(rect.width, max(1, frame.width))
        let height = min(rect.height, max(1, frame.height))
        return NSRect(x: min(max(rect.minX, frame.minX), frame.maxX - width),
                      y: min(max(rect.minY, frame.minY), frame.maxY - height),
                      width: width, height: height)
    }

    // The empty area opposite the controls may extend beyond the usable screen.
    // This lets the lyric viewport reach the Dock edge while the controls flip above it.
    private static func placementFrame(_ frame: NSRect) -> NSRect {
        frame.insetBy(dx: 0, dy: -80)
    }

    private static func controlsShouldBeAbove(_ current: Bool, distance: CGFloat) -> Bool {
        current ? distance < 50 : distance < 12
    }

    func keepOnScreen(animated: Bool = true) {
        guard let panel, isVisible, let screen = NSScreen.screens.max(by: { left, right in
            let l = left.frame.intersection(panel.frame), r = right.frame.intersection(panel.frame)
            return max(0, l.width) * max(0, l.height) < max(0, r.width) * max(0, r.height)
        }) else { return }
        let next = Self.constrained(panel.frame, to: Self.placementFrame(Self.availableFrame(screen)))
        if next != panel.frame {
            if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.38
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    ctx.allowsImplicitAnimation = true
                    panel.animator().setFrame(next, display: true)
                }
            } else {
                panel.setFrame(next, display: true)
            }
        }
        updateControlsPlacement()
        UserDefaults.standard.set(NSStringFromPoint(next.origin), forKey: "desktopLyricsWindowOrigin")
    }

    private func updateControlsPlacement() {
        guard let panel, let screen = NSScreen.screens.max(by: { left, right in
            let l = left.frame.intersection(panel.frame), r = right.frame.intersection(panel.frame)
            return max(0, l.width) * max(0, l.height) < max(0, r.width) * max(0, r.height)
        }) else { return }
        let distance = panel.frame.minY - Self.availableFrame(screen).minY
        // Separate thresholds keep the toolbar from oscillating near the Dock.
        let above = Self.controlsShouldBeAbove(controlsAbove, distance: distance)
        if above != controlsAbove { controlsAbove = above }
    }

    func trackDragUntilRelease() {
        hoverHideTask?.cancel()
        dragTracking?.cancel()
        dragTracking = Task { @MainActor [weak self] in
            repeat {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            } while NSEvent.pressedMouseButtons & 1 != 0
            guard let self, self.isVisible, self.isEditing else { return }
            self.keepOnScreen()
            self.dragTracking = nil
            if !self.isHovered {
                self.scheduleControlsFade(delay: 1.25)
            }
        }
    }

    static func recommendedPanelSize(style: DesktopLyricsStyle, font: Int, lineCount: Int, available: NSRect) -> NSSize {
        let f = CGFloat(max(12, min(60, font)))
        let showArt = Defaults[.desktopLyricsShowAlbumDisc]
        switch style {
        case .stage3d:
            let baseW = min(888, max(528, available.width * 0.56 + 28))
            let width = min(available.width - 48, baseW + (showArt ? 96 : 0))
            let height = min(max(244, f * 5.2 + 116), max(244, min(392, available.height * 0.42)))
            return NSSize(width: width, height: height)
        case .kinetic:
            let width = min(available.width - 48, min(888, max(508, available.width * 0.55 + 28)))
            let height = min(max(228, f * 4.4 + 112), max(228, min(368, available.height * 0.39)))
            return NSSize(width: width, height: height)
        case .vertical:
            let width = min(338, max(238, f * 4.6 + 126))
            let height = min(560, max(360, available.height * 0.56))
            return NSSize(width: width, height: height)
        case .minimal:
            let width = min(available.width - 48, min(928, max(468, available.width * 0.56 + 28)))
            let height = min(max(176, f * 2.40 + 116), max(176, min(290, available.height * 0.34)))
            return NSSize(width: width, height: height)
        case .karaoke, .duet:
            let width = min(available.width - 48, min(888, max(488, available.width * 0.55 + 28)))
            let lyricTray: CGFloat = (style == .karaoke && lineCount >= 2)
                ? max(136, f * 4.0 + 52)
                : max(128, f * 3.4 + 48)
            let maxCap = max(232, min(376, available.height * 0.40))
            let height = min(max(214, lyricTray + 98), maxCap)
            return NSSize(width: width, height: height)
        }
    }

    func updateHeightForSettings(animated: Bool = true) {
        guard let panel else { return }
        let screen = NSScreen.screens.max { left, right in
            let l = left.frame.intersection(panel.frame), r = right.frame.intersection(panel.frame)
            return max(0, l.width) * max(0, l.height) < max(0, r.width) * max(0, r.height)
        } ?? NSScreen.primaryDisplay
        guard let screen else { return }
        let defaults = UserDefaults.standard
        let font = defaults.object(forKey: "desktopLyricsFont") as? Int ?? 27
        let lineCount = defaults.object(forKey: Self.lineCountKey) as? Int ?? 2
        let style = DesktopLyricsStyle.resolved(from: defaults)
        let available = Self.availableFrame(screen)
        let targetSize = Self.recommendedPanelSize(
            style: style, font: font, lineCount: lineCount, available: available
        )
        guard abs(panel.frame.height - targetSize.height) > 1.5 || abs(panel.frame.width - targetSize.width) > 1.5 else { return }
        var next = panel.frame
        let centerX = next.midX
        let centerY = next.midY
        next.size = targetSize
        next.origin.x = centerX - targetSize.width / 2
        next.origin.y = centerY - targetSize.height / 2
        next = Self.constrained(next, to: Self.placementFrame(available))
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(next, display: true)
            }
        } else {
            panel.setFrame(next, display: true)
        }
        updateControlsPlacement()
        defaults.set(NSStringFromPoint(next.origin), forKey: "desktopLyricsWindowOrigin")
    }

    private func show() {
        guard !isVisible else { return }
        guard let screen = NSScreen.screen(containing: NSEvent.mouseLocation) ?? NSScreen.primaryDisplay else { return }
        let frame = Self.availableFrame(screen)
        let defaults = UserDefaults.standard
        let font = defaults.object(forKey: "desktopLyricsFont") as? Int ?? 27
        let lineCount = defaults.object(forKey: Self.lineCountKey) as? Int ?? 2
        let style = DesktopLyricsStyle.resolved(from: defaults)
        let size = Self.recommendedPanelSize(style: style, font: font, lineCount: lineCount, available: frame)
        var bounds = NSRect(x: frame.midX - size.width / 2, y: frame.minY + 42, width: size.width, height: size.height)
        if let saved = UserDefaults.standard.string(forKey: "desktopLyricsWindowOrigin") {
            let point = NSPointFromString(saved)
            let candidate = NSRect(origin: point, size: bounds.size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersection(candidate).width >= 120 && $0.visibleFrame.intersection(candidate).height >= 40 }) {
                bounds.origin = point
            }
        }
        let targetScreen = NSScreen.screens.max { left, right in
            let l = left.frame.intersection(bounds), r = right.frame.intersection(bounds)
            return max(0, l.width) * max(0, l.height) < max(0, r.width) * max(0, r.height)
        } ?? screen
        bounds = Self.constrained(bounds, to: Self.placementFrame(Self.availableFrame(targetScreen)))
        let window: DesktopLyricsPanel
        if let existing = panel {
            window = existing
            window.setFrame(bounds, display: true)
        } else {
            window = DesktopLyricsPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isFloatingPanel = true
            window.becomesKeyOnlyIfNeeded = true
            window.worksWhenModal = true
            window.hidesOnDeactivate = false
            window.delegate = self
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.onDragStarted = { [weak self] in
                Task { @MainActor in self?.trackDragUntilRelease() }
            }
            window.level = UserDefaults.standard.object(forKey: "desktopLyricsPinned") as? Bool == false ? Self.desktopLevel : .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let hosting = DesktopLyricsHoverHostingView(rootView: DesktopLyricsView())
            hosting.onHoverChanged = { [weak self] hovering in
                Task { @MainActor in self?.setHovered(hovering) }
            }
            window.contentView = hosting
            panel = window
        }
        hideTask?.cancel()
        hideTask = nil
        applyAppearance()
        MusicManager.shared.setDesktopLyricsVisible(true)
        isVisible = true
        setEditing(true)
        reconcileAudioReactive()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !window.isVisible {
            window.alphaValue = reduceMotion ? 1.0 : 0.0
        }
        window.orderFrontRegardless()
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.34, 1.0)
                window.animator().alphaValue = 1.0
            }
        } else {
            window.alphaValue = 1.0
        }
    }

    func setPinned(_ pinned: Bool) { panel?.level = pinned ? .floating : Self.desktopLevel }

    func setEditing(_ editing: Bool) {
        if editing && !isVisible { show() }
        guard let panel else { return }
        isEditing = editing
        panel.isDragEnabled = editing
        panel.ignoresMouseEvents = !editing
        if editing {
            keepOnScreen()
            revealControlsTemporarily(delay: 2.8)
        } else {
            hoverHideTask?.cancel()
            hoverHideTask = nil
            isHovered = false
            controlsVisible = false
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard isEditing, let panel else { return }
        updateControlsPlacement()
        UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: "desktopLyricsWindowOrigin")
    }
}

struct DesktopLyricsGlassSurface: View {
    var scheme: ColorScheme
    var isPreview = false
    @Default(.lyricsGlassPreset) private var lyricsGlassPreset
    @Default(.lyricsGlassTransparency) private var lyricsGlassTransparency
    @Default(.lyricsGlassFrost) private var glassFrost
    @Default(.lyricsGlassReadability) private var glassReadability
    @Default(.lyricsGlassEdgeHighlight) private var edgeHighlight
    @Default(.lyricsGlassBorderless) private var lyricsGlassBorderless
    @Default(.lyricsGlassCornerRadius) private var lyricsGlassCornerRadius
    @Default(.lyricsGlassUserCustomized) private var lyricsUserCustomized

    var body: some View {
        let radius = CGFloat(min(32, max(12, lyricsGlassCornerRadius)))
        HarborLiquidGlassSurface(
            shape: RoundedRectangle(cornerRadius: radius, style: .continuous),
            cornerRadius: radius,
            scheme: scheme,
            preset: lyricsGlassPreset,
            transparency: lyricsGlassTransparency,
            frost: glassFrost,
            readability: glassReadability,
            edgeHighlight: edgeHighlight,
            borderless: lyricsGlassBorderless,
            userCustomized: lyricsUserCustomized,
            controlsNativeRim: !isPreview,
            rimIntensity: scheme == .dark ? 0.90 : 1.08
        )
    }
}

private struct DesktopLyricsView: View {
    @ObservedObject private var controller = DesktopLyricsController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @AppStorage("desktopLyricsPinned") private var pinned = true
    @AppStorage("desktopLyricsFont") private var font = 27
    @AppStorage("desktopLyricsFontFamily") private var fontFamily = "system"
    @AppStorage("desktopLyricsHorizontal") private var horizontal = false
    @AppStorage("desktopLyricsPopMode") private var wordPop = false
    @AppStorage(DesktopLyricsStyle.styleKey) private var styleRaw = ""
    @AppStorage("desktopLyricsIntensity") private var intensity = "normal"
    @AppStorage("desktopLyricsColorMode") private var colorMode = "aurora"
    @AppStorage("desktopLyricsParticles") private var particles = true
    @AppStorage("desktopLyricsShowTranslation") private var showTranslation = true
    @AppStorage("desktopLyricsAudioReactive") private var audioReactive = true
    @AppStorage("desktopLyricsGlassBackdrop") private var glassBackdrop = false
    @AppStorage("desktopLyricsOpacity") private var lyricOpacity = 1.0
    @AppStorage(DesktopLyricsController.lineCountKey) private var count = 2
    @AppStorage(DesktopLyricsController.autoOpenKey) private var automatic = false
    @Default(.desktopLyricsShowAlbumDisc) private var showAlbumDisc
    @Default(.appAppearance) private var appAppearance
    @Default(.lyricsGlassPreset) private var lyricsGlassPreset
    @Default(.lyricsGlassBorderless) private var lyricsGlassBorderless
    @Default(.lyricsGlassUserCustomized) private var lyricsUserCustomized

    private var resolvedScheme: ColorScheme {
        if lyricsGlassPreset == .pureBlack || (lyricsUserCustomized && lyricsGlassPreset == .siriFade) {
            return .dark
        }
        return appAppearance.colorScheme ?? systemColorScheme
    }
    private var isDarkAppearance: Bool { resolvedScheme == .dark }

    @ObservedObject private var musicManager = MusicManager.shared
    @AppStorage("desktopLyricsInk") private var ink = ""
    private var currentStyle: DesktopLyricsStyle {
        if let style = DesktopLyricsStyle(rawValue: styleRaw) {
            return style
        }
        if wordPop { return .kinetic }
        if horizontal { return .duet }
        return .stage3d
    }

    private func selectStyle(_ style: DesktopLyricsStyle) {
        styleRaw = style.rawValue
        switch style {
        case .minimal:
            count = 1; horizontal = false; wordPop = false
        case .duet:
            count = 2; horizontal = true; wordPop = false
        case .kinetic:
            count = 1; horizontal = false; wordPop = true
        case .karaoke, .stage3d, .vertical:
            count = 2; horizontal = false; wordPop = false
        }
    }

    private var inkSelection: Binding<Color> {
        Binding(get: {
            guard let rgb = Int(ink.dropFirst(), radix: 16) else { return .white }
            return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
        }, set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            ink = String(format: "#%02X%02X%02X", Int(round(rgb.redComponent * 255)), Int(round(rgb.greenComponent * 255)), Int(round(rgb.blueComponent * 255)))
            colorMode = "custom"
        })
    }

    private var desktopOptions: some View {
        let adjustment = musicManager.lyricAdjustmentMilliseconds
        let trackKey = musicManager.lyricTimingTrackKey
        let timing = String(format: "%+.2f 秒", Double(adjustment) / 1000)
        return Menu {
            Section("Folia 悬浮形态") {
                ForEach(DesktopLyricsStyle.allCases) { style in
                    Button { selectStyle(style) } label: {
                        optionLabel(LocalizedStringKey(style.title), selected: currentStyle == style)
                    }
                }
            }
            Section("动效与光晕") {
                Menu("动画强度") {
                    Button { intensity = "calm" } label: { optionLabel("柔和", selected: intensity == "calm") }
                    Button { intensity = "normal" } label: { optionLabel("标准", selected: intensity == "normal") }
                    Button { intensity = "vivid" } label: { optionLabel("强烈", selected: intensity == "vivid") }
                }
                Menu("高亮配色") {
                    Button { colorMode = "aurora" } label: { optionLabel("极光青绿（Folia 默认）", selected: colorMode == "aurora") }
                    Button { colorMode = "album" } label: { optionLabel("跟随专辑封面", selected: colorMode == "album") }
                    Button { colorMode = "sunset" } label: { optionLabel("暮光琥珀", selected: colorMode == "sunset") }
                    Button { colorMode = "pure" } label: { optionLabel("纯白星光", selected: colorMode == "pure") }
                    if !ink.isEmpty {
                        Button { colorMode = "custom" } label: { optionLabel("自定义取色", selected: colorMode == "custom") }
                    }
                }
                Toggle("极光氛围光雾", isOn: $particles)
                Toggle("随音乐节拍律动", isOn: $audioReactive)
                Toggle("显示双语翻译", isOn: $showTranslation)
            }
            Section("外观与字体") {
                Button { fontFamily = "system" } label: { optionLabel("系统字体", selected: fontFamily == "system") }
                Button { fontFamily = "noto-sans" } label: { optionLabel("黑体（苹方）", selected: fontFamily == "noto-sans") }
                Button { fontFamily = "noto-serif" } label: { optionLabel("宋体（华文）", selected: fontFamily == "noto-serif") }
                Toggle("常驻液态玻璃舞台", isOn: $glassBackdrop)
                Toggle("显示专辑封面", isOn: $showAlbumDisc)
                Menu("歌词不透明度") {
                    Button { lyricOpacity = 1.0 } label: { optionLabel("100%", selected: lyricOpacity >= 0.95) }
                    Button { lyricOpacity = 0.85 } label: { optionLabel("85%", selected: lyricOpacity >= 0.78 && lyricOpacity < 0.95) }
                    Button { lyricOpacity = 0.70 } label: { optionLabel("70%", selected: lyricOpacity >= 0.62 && lyricOpacity < 0.78) }
                    Button { lyricOpacity = 0.55 } label: { optionLabel("55%", selected: lyricOpacity < 0.62) }
                }
                if !ink.isEmpty { Button("恢复默认配色") { ink = ""; colorMode = "aurora" } }
            }
            if let trackKey {
                Section("歌词校准 · \(timing)") {
                    Button("提前 0.25 秒") {
                        musicManager.adjustLyricTiming(to: adjustment - MusicLyricCalibration.step, for: trackKey)
                    }
                    .disabled(adjustment <= -MusicLyricCalibration.limit)
                    Button("延后 0.25 秒") {
                        musicManager.adjustLyricTiming(to: adjustment + MusicLyricCalibration.step, for: trackKey)
                    }
                    .disabled(adjustment >= MusicLyricCalibration.limit)
                    Button("恢复原始时间") { musicManager.adjustLyricTiming(to: 0, for: trackKey) }
                        .disabled(adjustment == 0)
                }
            }
            Divider()
            Toggle("置顶", isOn: $pinned)
            Toggle("播放时开启", isOn: $automatic)
        } label: {
            HarborIcon(systemName: "ellipsis")
                .harborFont(12, weight: .semibold)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("桌面歌词选项")
        .accessibilityLabel("桌面歌词选项")
    }

    @ViewBuilder
    private func optionLabel(_ title: LocalizedStringKey, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") }
        else { Text(title) }
    }

    @ViewBuilder
    private var toolbarGlassSurface: some View {
        let shape = Capsule()
        let isDark = isDarkAppearance
        let f = min(1.0, max(0.0, Defaults[.liquidGlassFrost]))
        let r = min(1.0, max(0.0, Defaults[.liquidGlassReadability]))
        if #available(macOS 26.0, *) {
            let base: Glass = f >= 0.48 ? .regular : .clear
            let pearlTint = Color(red: 0.96, green: 0.978, blue: 1.0)
            Color.clear
                .glassEffect(
                    base.tint(isDark
                        ? Color(red: 0.025, green: 0.036, blue: 0.062).opacity(min(0.34, 0.12 + r * 0.12))
                        : pearlTint.opacity(min(0.36, 0.12 + r * 0.14))),
                    in: shape
                )
                .overlay {
                    HarborLiquidRim(
                        shape: shape,
                        spec: HarborGlassSpec(dark: isDark),
                        lineWidth: 0.78,
                        sheenBand: 6,
                        contour: true,
                        dualSpecular: true,
                        intensity: isDark ? 0.94 : 1.12
                    )
                }
        } else {
            shape.fill(isDark ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.ultraThinMaterial))
                .overlay { shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6) }
        }
    }

    var body: some View {
        GeometryReader { geometry in
          // Keep the lyric viewport stable when the controls are hidden so locking
          // does not shift the chosen lyric position or restart its animation.
          let toolbarHeight: CGFloat = min(46, geometry.size.height / 4.4)
          let lyricHeight = max(0, geometry.size.height - 2 * toolbarHeight)
          let auraColor = Color(nsColor: musicManager.avgColor)
          let isBorderless = lyricsGlassBorderless || lyricsGlassPreset == .borderless
          // 仅在悬停/控制条可见或用户开启「常驻液态玻璃舞台」时展示玻璃托盘，平时让 Folia 歌词纯净漂浮
          let showsGlassTray = glassBackdrop || (controller.isEditing && controller.controlsVisible)
          let showsArt = showAlbumDisc && currentStyle != .vertical && (musicManager.hasPanelMedia || controller.isEditing)
          let useMonetArtCard = currentStyle == .stage3d
          let artSize = useMonetArtCard
              ? min(104, max(64, lyricHeight - 36))
              : min(72, max(44, lyricHeight - 40))
          let compactBar = geometry.size.width < 460
          ZStack(alignment: .top) {
            HStack(spacing: showsArt ? (useMonetArtCard ? 18 : 14) : 0) {
                if showsArt {
                    Button {
                        musicManager.togglePlay()
                    } label: {
                        if useMonetArtCard {
                            let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                            ZStack {
                                Image(nsImage: musicManager.albumArt)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: artSize, height: artSize)
                                    .clipShape(cardShape)
                                    .overlay {
                                        cardShape.strokeBorder(
                                            LinearGradient(
                                                colors: [.white.opacity(0.46), .white.opacity(0.10), .white.opacity(0.24)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.85
                                        )
                                    }
                                if !musicManager.isPlaying {
                                    cardShape
                                        .fill(.black.opacity(0.32))
                                        .overlay {
                                            HarborIcon(systemName: "play.fill")
                                                .harborFont(18, weight: .bold)
                                                .foregroundStyle(.white.opacity(0.92))
                                        }
                                }
                            }
                            .frame(width: artSize, height: artSize)
                            .shadow(color: auraColor.opacity(musicManager.isPlaying ? 0.44 : 0.16), radius: musicManager.isPlaying ? 16 : 6, y: 4)
                            .shadow(color: .black.opacity(0.36), radius: 8, y: 4)
                            .scaleEffect(musicManager.isPlaying ? 1.0 : 0.93)
                            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.80), value: musicManager.isPlaying)
                        } else {
                            RotatingAlbumDisc(image: musicManager.albumArt, isPlaying: musicManager.isPlaying, showSpindle: true)
                                .frame(width: artSize, height: artSize)
                                .overlay {
                                    Circle().strokeBorder(
                                        LinearGradient(
                                            colors: [.white.opacity(0.42), .white.opacity(0.10), .white.opacity(0.22)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 0.85
                                    )
                                }
                                .shadow(color: auraColor.opacity(musicManager.isPlaying ? 0.36 : 0.16), radius: musicManager.isPlaying ? 9 : 5, y: 2)
                                .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
                                .scaleEffect(musicManager.isPlaying ? 1.0 : 0.94)
                                .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.78), value: musicManager.isPlaying)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(musicManager.isPlaying ? "点击暂停" : "点击播放")
                    .accessibilityLabel(musicManager.isPlaying ? "暂停播放" : "继续播放")
                    .transition(.scale(scale: 0.86).combined(with: .opacity))
                }
                Group {
                    if musicManager.syncedLyrics.isEmpty {
                        let usesLightTrayInk = showsGlassTray && !isDarkAppearance
                        VStack(alignment: (useMonetArtCard && showsArt) ? .leading : .center, spacing: 5) {
                            Text(!musicManager.songTitle.isEmpty ? musicManager.songTitle : "Folia 悬浮歌词 · \(currentStyle.title)")
                                .font(fontFamily == "system" ? .system(size: CGFloat(min(font, 28)), weight: .bold)
                                      : .custom(fontFamily == "noto-sans" ? "PingFang SC" : "Songti SC", size: CGFloat(min(font, 28))).weight(.bold))
                                .foregroundStyle(usesLightTrayInk ? Color.black.opacity(0.88) : Color.white.opacity(0.94))
                                .lineLimit(1)
                                .shadow(color: usesLightTrayInk ? .white.opacity(0.55) : .black.opacity(0.65), radius: usesLightTrayInk ? 1.5 : 3, y: usesLightTrayInk ? 0.5 : 1.5)
                                .shadow(color: auraColor.opacity(usesLightTrayInk ? 0.18 : 0.38), radius: 12, y: 0)
                            Text(musicManager.isFetchingLyrics
                                 ? "正在匹配逐字时间轴…"
                                 : (!musicManager.artistName.isEmpty ? musicManager.artistName : "播放音乐即可自动同步逐字歌词"))
                                .harborFont(12.5, weight: .medium)
                                .foregroundStyle(usesLightTrayInk ? Color.black.opacity(0.58) : Color.white.opacity(0.64))
                                .lineLimit(1)
                                .shadow(color: usesLightTrayInk ? .white.opacity(0.45) : .black.opacity(0.55), radius: usesLightTrayInk ? 1 : 2, y: usesLightTrayInk ? 0.5 : 1)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: (useMonetArtCard && showsArt) ? .leading : .center)
                    } else {
                        MusicLyricsFocusView(desktop: true)
                    }
                }
            }
                .padding(.horizontal, useMonetArtCard ? 34 : 32)
                .padding(.vertical, 6)
                .frame(width: geometry.size.width, height: lyricHeight)
                .background {
                    if showsGlassTray {
                        DesktopLyricsGlassSurface(scheme: resolvedScheme)
                            .padding(.horizontal, 24)
                            .shadow(color: isBorderless ? .clear : .black.opacity(0.20), radius: isBorderless ? 0 : 11, y: isBorderless ? 0 : 4)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .opacity(lyricOpacity)
                .offset(y: toolbarHeight)
            if controller.isEditing && controller.controlsVisible {
                HStack(spacing: compactBar ? 4 : 6) {
                    if !compactBar {
                        HStack(spacing: 2) {
                            Button { musicManager.previousTrack() } label: {
                                HarborIcon(systemName: "backward.fill")
                                    .harborFont(10, weight: .semibold)
                                    .frame(width: 22, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help("上一首").accessibilityLabel("上一首")
                            Button { musicManager.togglePlay() } label: {
                                HarborIcon(systemName: musicManager.isPlaying ? "pause.fill" : "play.fill")
                                    .harborFont(11, weight: .bold)
                                    .contentTransition(.symbolEffect)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help(musicManager.isPlaying ? "暂停" : "播放").accessibilityLabel(musicManager.isPlaying ? "暂停" : "播放")
                            Button { musicManager.nextTrack() } label: {
                                HarborIcon(systemName: "forward.fill")
                                    .harborFont(10, weight: .semibold)
                                    .frame(width: 22, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help("下一首").accessibilityLabel("下一首")
                        }
                        Divider().frame(height: 14)
                    }
                    // Folia 风格形态切换胶囊：‹ 形态名 ›
                    HStack(spacing: 2) {
                        Button { selectStyle(currentStyle.previous()) } label: {
                            HarborIcon(systemName: "chevron.left")
                                .harborFont(9.5, weight: .bold)
                                .frame(width: 18, height: 22)
                                .contentShape(Rectangle())
                        }
                        .help("上一个形态").accessibilityLabel("上一个形态")
                        Menu {
                            ForEach(DesktopLyricsStyle.allCases) { style in
                                Button { selectStyle(style) } label: {
                                    optionLabel(LocalizedStringKey(style.title), selected: currentStyle == style)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                HarborIcon(systemName: currentStyle.symbol)
                                    .harborFont(10, weight: .semibold)
                                    .foregroundStyle(Color(red: 0.49, green: 0.97, blue: 0.83))
                                Text(currentStyle.title)
                                    .harborFont(10.5, weight: .semibold)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 4)
                            .frame(height: 22)
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("选择 Folia 悬浮歌词形态")
                        Button { selectStyle(currentStyle.next()) } label: {
                            HarborIcon(systemName: "chevron.right")
                                .harborFont(9.5, weight: .bold)
                                .frame(width: 18, height: 22)
                                .contentShape(Rectangle())
                        }
                        .help("下一个形态").accessibilityLabel("下一个形态")
                    }
                    .padding(.horizontal, 5)
                    .background(Color.primary.opacity(0.085), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6) }
                    if !compactBar {
                        Divider().frame(height: 14)
                        HStack(spacing: 3) {
                            Button { font = max(12, font - 2) } label: {
                                HarborIcon(systemName: "minus")
                                    .harborFont(11, weight: .semibold)
                                    .frame(width: 22, height: 22)
                                    .background(Color.primary.opacity(font > 12 ? 0.085 : 0.03), in: Circle())
                                    .contentShape(Circle())
                            }
                            .disabled(font <= 12)
                            .opacity(font <= 12 ? 0.35 : 1)
                            .help("缩小歌词字号").accessibilityLabel("缩小歌词字号")
                            Text("\(font)").monospacedDigit().frame(width: 22)
                                .contentTransition(.numericText())
                                .accessibilityLabel("歌词字号 \(font)")
                            Button { font = min(60, font + 2) } label: {
                                HarborIcon(systemName: "plus")
                                    .harborFont(11, weight: .semibold)
                                    .frame(width: 22, height: 22)
                                    .background(Color.primary.opacity(font < 60 ? 0.085 : 0.03), in: Circle())
                                    .contentShape(Circle())
                            }
                            .disabled(font >= 60)
                            .opacity(font >= 60 ? 0.35 : 1)
                            .help("放大歌词字号").accessibilityLabel("放大歌词字号")
                        }
                        Divider().frame(height: 14)
                        ColorPicker("歌词颜色", selection: inkSelection, supportsOpacity: false)
                            .labelsHidden().help("自定义高亮颜色")
                        Button { withAnimation(reduceMotion ? nil : HarborMotion.snappy) { showTranslation.toggle() } } label: {
                            HarborIcon(systemName: "captions.bubble")
                                .foregroundStyle(showTranslation ? Color.accentColor : .primary)
                                .frame(width: 22, height: 24)
                                .contentShape(Rectangle())
                        }
                        .help(showTranslation ? "隐藏双语翻译" : "显示双语翻译").accessibilityLabel("切换双语翻译")
                        Button { withAnimation(reduceMotion ? nil : HarborMotion.snappy) { showAlbumDisc.toggle() } } label: {
                            HarborIcon(systemName: "opticaldisc")
                                .foregroundStyle(showAlbumDisc ? Color.accentColor : .primary)
                                .frame(width: 22, height: 24)
                                .contentShape(Rectangle())
                        }
                        .help(showAlbumDisc ? "隐藏专辑封面" : "显示专辑封面").accessibilityLabel("切换专辑封面")
                        Button { glassBackdrop.toggle() } label: {
                            HarborIcon(systemName: glassBackdrop ? "rectangle.fill" : "rectangle")
                                .foregroundStyle(glassBackdrop ? Color.accentColor : .primary)
                                .frame(width: 22, height: 24)
                                .contentShape(Rectangle())
                        }
                        .help("常驻液态玻璃舞台").accessibilityLabel("切换常驻液态玻璃舞台")
                    }
                    desktopOptions
                    Divider().frame(height: 14)
                    Button { controller.setEditing(false) } label: {
                        HarborIcon(systemName: "lock.open")
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .help("锁定位置；点击音乐页字幕按钮可解锁").accessibilityLabel("锁定歌词位置")
                    Button { controller.toggle() } label: {
                        HarborIcon(systemName: "xmark")
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .help("关闭桌面歌词").accessibilityLabel("关闭桌面歌词")
                }
                .buttonStyle(.plain)
                .foregroundStyle(isDarkAppearance ? Color.white.opacity(0.92) : Color.primary.opacity(0.90))
                .fixedSize()
                .controlSize(.small).harborFont(11, weight: .medium)
                .padding(.horizontal, compactBar ? 8 : 12).padding(.vertical, 6)
                .background { toolbarGlassSurface }
                .shadow(color: .black.opacity(0.26), radius: 14, y: 4)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .frame(width: geometry.size.width, height: toolbarHeight, alignment: .center)
                .offset(y: controller.controlsAbove ? 0 : toolbarHeight + lyricHeight)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
          }
          .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84), value: controller.controlsAbove)
          .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: controller.controlsVisible)
          .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84), value: glassBackdrop)
          .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84), value: showAlbumDisc)
        }
        .contentShape(Rectangle())
        .onHover { controller.setHovered($0) }
        .environment(\.colorScheme, resolvedScheme)
        .onChange(of: pinned) { _, value in controller.setPinned(value) }
        .onChange(of: ink) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: font) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: fontFamily) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: count) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: horizontal) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: wordPop) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: styleRaw) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: showAlbumDisc) { _, _ in
            controller.updateHeightForSettings()
            FoliaWebViewHost.desktop.forceSyncOnAttach()
        }
        .onChange(of: intensity) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: colorMode) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: particles) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: showTranslation) { _, _ in FoliaWebViewHost.desktop.forceSyncOnAttach() }
        .onChange(of: audioReactive) { _, _ in controller.refreshAudioReactiveSetting() }
    }
}

// MARK: - Music Player Components

struct MusicPlayerView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var music = MusicManager.shared
    @ObservedObject private var desktopLyrics = DesktopLyricsController.shared
    @Default(.playerColorTinting) private var playerColorTinting
    @Default(.useMusicVisualizer) private var useMusicVisualizer
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.musicPageSignal) private var musicSignal
    @Environment(\.notchTextContrast) private var contrast
    @State private var musicViewportID = UUID()
    let albumArtNamespace: Namespace.ID
    let viewportHeight: CGFloat
    var hasUnidentifiedAudio = false
    var body: some View {
        let isLight = colorScheme == .light
        Group {
            if music.hasPanelMedia {
                MusicControlsView(albumArtNamespace: albumArtNamespace, viewportHeight: max(1, viewportHeight - 4))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background { albumAtmosphere }
            } else {
                MusicStandbyView(hasUnidentifiedAudio: hasUnidentifiedAudio)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topTrailing) {
            if music.hasPanelMedia || desktopLyrics.isVisible {
            HStack(spacing: 3) {
                Button(action: { desktopLyrics.subtitleButtonPressed() }) {
                    HarborIcon(systemName: "captions.bubble.fill")
                        .harborFont(11.5, weight: isLight ? .regular : .semibold)
                        .foregroundStyle(desktopLyrics.isVisible ? .white : (isLight ? Color.black.opacity(0.80) : .white.opacity(0.84)))
                        .frame(width: 26, height: 26)
                        .background {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: desktopLyrics.isVisible
                                            ? [Color.accentColor.opacity(0.85), Color.accentColor.opacity(0.62)]
                                            : (isLight ? [.black.opacity(0.08), .black.opacity(0.04)] : [.white.opacity(0.14), .white.opacity(0.05)]),
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .overlay {
                                    Circle().strokeBorder(
                                        LinearGradient(
                                            colors: isLight
                                                ? [.black.opacity(desktopLyrics.isVisible ? 0.16 : 0.12), .black.opacity(0.04)]
                                                : [.white.opacity(desktopLyrics.isVisible ? 0.45 : 0.24), .white.opacity(0.06)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 0.75
                                    )
                                }
                        }
                        .shadow(color: desktopLyrics.isVisible ? Color.accentColor.opacity(0.35) : .clear, radius: 5, y: 1)
                }
                .buttonStyle(NotchControlStyle())
                .help(!desktopLyrics.isVisible ? "启动桌面歌词" : desktopLyrics.isEditing ? "关闭桌面歌词" : "解锁桌面歌词")
                .accessibilityLabel(!desktopLyrics.isVisible ? "启动桌面歌词" : desktopLyrics.isEditing ? "关闭桌面歌词" : "解锁桌面歌词")

            }
            }
        }
        .environment(\.notchTextContrast, isLight ? .standard : (contrast == .bright ? .bright : .translucent))
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: music.hasPanelMedia)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: hasUnidentifiedAudio)
        .onAppear {
            guard !vm.isSettingsPreviewInstance else { return }
            MusicManager.shared.setMusicViewportVisible(true, id: musicViewportID)
            MusicManager.shared.refreshLyrics()
        }
        .onDisappear {
            guard !vm.isSettingsPreviewInstance else { return }
            MusicManager.shared.setMusicViewportVisible(false, id: musicViewportID)
        }
    }

    private var albumAtmosphere: some View {
        let tint = Color(nsColor: music.avgColor)
        let isVisible = playerColorTinting && !music.isPlayerIdle && !reduceTransparency && !music.usingAppIconForArtwork
        return Group {
            if let musicSignal {
                MusicReactiveAtmosphere(
                    tint: tint,
                    isVisible: isVisible,
                    isPlaying: music.isPlaying && useMusicVisualizer,
                    signal: musicSignal
                )
            } else {
                GeometryReader { geometry in
                    RadialGradient(stops: [
                        .init(color: tint.opacity(0.18), location: 0),
                        .init(color: tint.opacity(0.07), location: 0.45),
                        .init(color: .clear, location: 1),
                    ], center: UnitPoint(x: min(0.24, 52 / max(1, geometry.size.width)), y: 0.34),
                       startRadius: 0, endRadius: min(135, max(geometry.size.height * 0.65, 88)))
                }
                .opacity(isVisible ? 1 : 0)
            }
        }
        .animation(reduceMotion ? nil : HarborMotion.smooth, value: music.avgColor)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MusicReactiveAtmosphere: View {
    let tint: Color
    let isVisible: Bool
    let isPlaying: Bool
    @ObservedObject var signal: MusicSpectrumSignal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shouldPulse = isVisible && isPlaying && signal.audible && !reduceMotion
        GeometryReader { geometry in
            let center = UnitPoint(x: min(0.24, 52 / max(1, geometry.size.width)), y: 0.34)
            let baseRadius = min(135, max(geometry.size.height * 0.65, 88))
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 30), paused: !shouldPulse)) { _ in
                let bass: Double = {
                    guard shouldPulse else { return 0 }
                    let bands = signal.lightResponse()
                    return min(1, max(0, pow(Double(max(bands[0], bands[1])), 0.8)))
                }()
                RadialGradient(stops: [
                    .init(color: tint.opacity(0.18 + 0.14 * bass), location: 0),
                    .init(color: tint.opacity(0.07 + 0.06 * bass), location: 0.45),
                    .init(color: .clear, location: 1),
                ], center: center, startRadius: 0, endRadius: baseRadius + CGFloat(bass) * 28)
            }
        }
        .opacity(isVisible ? 1 : 0)
    }
}

private struct MusicStandbyView: View {
    let hasUnidentifiedAudio: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isLight = colorScheme == .light
        HStack(spacing: 10) {
            HarborIcon(systemName: hasUnidentifiedAudio ? "waveform" : "music.note")
                .harborFont(15, weight: isLight ? .regular : .medium)
                .foregroundStyle(isLight ? Color.black.opacity(0.84) : Color.primary)
                .frame(width: 31, height: 31)
                .background {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: isLight ? [.black.opacity(0.07), .black.opacity(0.03)] : [.white.opacity(0.14), .white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(isLight ? .black.opacity(0.10) : .white.opacity(0.18), lineWidth: 0.65)
                        }
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(hasUnidentifiedAudio ? LocalizedStringKey("未知播放器") : "尚未播放")
                    .notchReadableText()
                    .harborFont(13, weight: isLight ? .medium : .semibold)
                    .foregroundStyle(isLight ? Color.black.opacity(0.90) : Color.primary)
                Text(hasUnidentifiedAudio ? LocalizedStringKey("正在播放系统音频") : "在播放器或浏览器中开始播放")
                    .notchReadableText()
                    .harborFont(11, weight: .regular)
                    .foregroundStyle(isLight ? Color.black.opacity(0.62) : Color.secondary)
            }
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Smoothly rotating vinyl-style circular album artwork that freezes in place when paused.
struct RotatingAlbumDisc: View {
    let image: NSImage
    let isPlaying: Bool
    var showSpindle: Bool = true
    var rpm: Double = 3.6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var baseDegrees: Double = 0
    @State private var spinAnchor: Date? = nil

    private var degreesPerSecond: Double { rpm * 6.0 }

    private func currentDegrees(at date: Date) -> Double {
        guard isPlaying, !reduceMotion, let anchor = spinAnchor else { return baseDegrees }
        let elapsed = max(0, date.timeIntervalSince(anchor))
        return (baseDegrees + elapsed * degreesPerSecond).truncatingRemainder(dividingBy: 360)
    }

    var body: some View {
        GeometryReader { geo in
            let diameter = min(geo.size.width, geo.size.height)
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: !isPlaying || reduceMotion)) { timeline in
                let angle = currentDegrees(at: timeline.date)
                ZStack {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: diameter, height: diameter)
                        .clipShape(Circle())
                        .drawingGroup(opaque: false)
                        .rotationEffect(.degrees(angle))

                    if showSpindle {
                        Circle()
                            .strokeBorder(
                                AngularGradient(
                                    colors: [
                                        .white.opacity(0.28),
                                        .clear,
                                        .white.opacity(0.14),
                                        .clear,
                                        .white.opacity(0.28),
                                    ],
                                    center: .center
                                ),
                                lineWidth: 0.75
                            )
                        if diameter >= 18 {
                            let hole = max(4.0, diameter * 0.18)
                            Circle()
                                .fill(.black.opacity(0.68))
                                .frame(width: hole, height: hole)
                                .overlay {
                                    Circle()
                                        .strokeBorder(.white.opacity(0.42), lineWidth: 0.6)
                                }
                        }
                    }
                }
                .frame(width: diameter, height: diameter)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear {
            if isPlaying && !reduceMotion {
                spinAnchor = Date()
            }
        }
        .onChange(of: isPlaying) { _, playing in
            let now = Date()
            if playing && !reduceMotion {
                spinAnchor = now
            } else {
                if let anchor = spinAnchor {
                    let elapsed = max(0, now.timeIntervalSince(anchor))
                    baseDegrees = (baseDegrees + elapsed * degreesPerSecond).truncatingRemainder(dividingBy: 360)
                }
                spinAnchor = nil
            }
        }
    }
}

struct AlbumArtView: View {
    @Default(.lightingEffect) private var lightingEffect
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let auraColor = Color(nsColor: musicManager.avgColor)
        let targetScale: CGFloat = musicManager.isPlaying ? (hovering ? 1.045 : 1.0) : (hovering ? 0.965 : 0.93)

        Button(action: musicManager.openMusicApp) {
            ZStack(alignment: .bottomTrailing) {
                RotatingAlbumDisc(image: musicManager.albumArt, isPlaying: musicManager.isPlaying, showSpindle: true)
                    .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                    .overlay(glowOverlay)
                    .overlay {
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(0.46), .white.opacity(0.10), .white.opacity(0.24)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.9
                            )
                            .allowsHitTesting(false)
                    }
                    .contentShape(Circle())
            }
        }
        .buttonStyle(NotchControlStyle())
        .accessibilityLabel("打开播放应用")
        .shadow(
            color: auraColor.opacity(musicManager.isPlaying ? (hovering ? 0.48 : 0.42) : 0.14),
            radius: musicManager.isPlaying ? (hovering ? 12 : 10) : 5,
            y: 3
        )
        .scaleEffect(targetScale)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78), value: hovering)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.80), value: musicManager.isPlaying)
        .onHover { hovering = $0 }
        .harborAnimation(.spring(response: 0.42, dampingFraction: 0.78), value: musicManager.isPlaying)
        .harborAnimation(.spring(response: 0.28, dampingFraction: 0.8), value: hovering)
    }

    private var glowOverlay: some View {
        Group {
            if lightingEffect {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(nsColor: musicManager.avgColor).opacity(musicManager.isPlaying ? 0.22 : 0.0),
                                Color(nsColor: musicManager.avgColor).opacity(musicManager.isPlaying ? 0.08 : 0.0),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 2,
                            endRadius: 36
                        )
                    )
                    .scaleEffect(1.06)
                    .allowsHitTesting(false)
                    .harborAnimation(HarborMotion.quick, value: musicManager.isPlaying)
            } else {
                EmptyView()
            }
        }
    }
}

@MainActor
private enum BundleAppDisplayNameCache {
    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]

    static func displayName(for bundleIdentifier: String) -> String {
        if let cached = names[bundleIdentifier] { return cached }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            names[bundleIdentifier] = ""
            return ""
        }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        names[bundleIdentifier] = name
        return name
    }

    static func icon(for bundle: String) -> NSImage? {
        if let icon = icons[bundle] { return icon }
        guard !bundle.isEmpty, let icon = AppIconAsNSImage(for: bundle) else { return nil }
        icons[bundle] = icon
        return icon
    }
}

private struct MusicSourcePicker: View {
    @ObservedObject var music: MusicManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sources = music.sources
        let ids = sources.map(\.id)
        HarborSelectionTrack(items: ids, selection: music.selectedSourceID ?? "", height: 25, spacing: 2) {
            Capsule().fill(.white.opacity(0.18))
                .overlay { Capsule().strokeBorder(.white.opacity(0.36), lineWidth: 0.6) }
        } item: { id in
            if let source = sources.first(where: { $0.id == id }) { sourceButton(source) }
        }
        .frame(width: 27 * CGFloat(ids.count) - 2)
        .padding(2)
        .background(.black.opacity(0.42), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("播放源")
    }

    private func sourceButton(_ source: MusicManager.Source) -> some View {
        let name = BundleAppDisplayNameCache.displayName(for: source.bundleIdentifier)
        let label = name.isEmpty ? "系统播放器" : name
        let selected = source.id == music.selectedSourceID
        return Button {
            music.selectSource(source.id)
        } label: {
            Group {
                if let icon = BundleAppDisplayNameCache.icon(for: source.bundleIdentifier) {
                    Image(nsImage: icon).resizable().scaledToFit()
                        .frame(width: 15, height: 15)
                        .harborIconMotion("media-source")
                } else {
                    HarborIcon(systemName: "play.rectangle")
                        .harborFont(12, weight: .semibold)
                }
            }
            .opacity(selected || source.isPlaying ? 1 : 0.7)
            .frame(width: 25, height: 25)
            .overlay(alignment: .bottomTrailing) {
                if source.isPlaying {
                    Circle().fill(.green).frame(width: 4, height: 4)
                        .overlay { Circle().strokeBorder(.black.opacity(0.8), lineWidth: 0.5) }
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .harborShine(shape: Capsule(), active: selected, intensity: 0.24, duration: 0.3)
        .help(source.title.isEmpty ? label : "\(label) · \(source.title)")
        .accessibilityLabel(label)
        .accessibilityValue(source.isPlaying ? "正在播放" : "已暂停")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Small live ornament using the existing audio envelope, with no idle clock.
/// The per-column Canvas approach follows DSWaveformImage's SwiftUI renderer.
private struct MusicLiveMark: View {
    @ObservedObject var signal: MusicSpectrumSignal
    let playing: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barCount = 7
    private static let barWidth: CGFloat = 1.5
    private static let barSpacing: CGFloat = 1.9
    private static let envelope: [CGFloat] = [0.46, 0.72, 0.92, 1.0, 0.92, 0.72, 0.46]

    var body: some View {
        let isLight = colorScheme == .light
        let baseInk = isLight ? Color.black : Color.white
        let totalWidth = CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.barSpacing
        Group {
          if playing && signal.audible {
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 30), paused: !signal.audible || reduceMotion)) { _ in
                let levels = signal.lightResponse()
                Canvas { context, size in
                    for index in 0..<Self.barCount {
                        let env = Self.envelope[index]
                        let raw = reduceMotion || !signal.audible ? CGFloat(0.32) : CGFloat(min(1, max(0, levels[1 + index * 2])))
                        let height = 2.0 + pow(raw, 0.85) * env * (size.height - 2.0)
                        let rect = CGRect(
                            x: CGFloat(index) * (Self.barWidth + Self.barSpacing),
                            y: (size.height - height) * 0.5,
                            width: Self.barWidth,
                            height: height
                        )
                        let alpha = isLight ? (0.38 + 0.44 * Double(env)) : (0.42 + 0.44 * Double(env))
                        context.fill(Path(roundedRect: rect, cornerRadius: Self.barWidth * 0.5), with: .color(baseInk.opacity(alpha)))
                    }
                }
            }
          } else {
            Image("HarborMusicDisc")
                .resizable().scaledToFit()
                .frame(width: 14, height: 14)
                .foregroundStyle(isLight ? Color.black.opacity(0.56) : Color.white.opacity(0.67))
          }
        }
        .frame(width: totalWidth, height: 13)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: playing && signal.audible)
        .notchReadableText()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct MusicControlsView: View {
    let albumArtNamespace: Namespace.ID
    let viewportHeight: CGFloat
    @ObservedObject var musicManager = MusicManager.shared
    @EnvironmentObject private var vm: BoringViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    @Environment(\.musicPageSignal) private var musicSignal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragging: Bool = false
    @StateObject private var slotLayout = MusicSlotLayout.shared
    @Default(.enableLyrics) private var lyricsEnabled

    var body: some View {
        let sliderHeight: CGFloat = showsProgress ? 16 : 0
        let controlsHeight: CGFloat = 24
        let dockSpacing: CGFloat = showsProgress ? 2 : 0
        let bottomDockHeight: CGFloat = sliderHeight + dockSpacing + controlsHeight
        let stageBottomGap: CGFloat = 4
        let stageHeight = max(46, viewportHeight - bottomDockHeight - stageBottomGap)
        let artworkSize = max(46, min(74, stageHeight - 2))
        VStack(alignment: .leading, spacing: stageBottomGap) {
            musicStage(height: stageHeight, artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
                .frame(height: stageHeight)

            VStack(spacing: dockSpacing) {
                if showsProgress {
                    musicSlider.frame(height: sliderHeight)
                }
                GeometryReader { geometry in
                    transportControls(in: geometry.size.width)
                        .frame(width: geometry.size.width, height: controlsHeight, alignment: .center)
                        .overlay(alignment: .leading) {
                            if let musicSignal, geometry.size.width > transportWidth + 96 {
                                MusicLiveMark(signal: musicSignal, playing: musicManager.isPlaying)
                                    .padding(.leading, 8)
                            }
                        }
                }
                .frame(height: controlsHeight)
            }
        }
        .buttonStyle(NotchControlStyle())
        .onChange(of: showsProgress) { _, visible in
            if !visible { cancelScrub() }
        }
        .onChange(of: scrubTrackIdentity) { _, _ in cancelScrub() }
        .onChange(of: dragging) { _, active in vm.isMusicScrubbing = active }
        .onChange(of: vm.systemIslandPresentationActive) { _, active in
            if active { cancelScrub() }
        }
        .onDisappear { cancelScrub() }
    }

    private func musicStage(height: CGFloat, artworkSize: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 12) {
            AlbumArtView(vm: vm, albumArtNamespace: albumArtNamespace)
                .frame(width: artworkSize, height: artworkSize)
                .shadow(color: .black.opacity(0.26), radius: 6, y: 2)

            let showsLyricsStage = !trimmedTitle.isEmpty && lyricsEnabled && musicManager.isSong && height >= 40
            VStack(alignment: .leading, spacing: 2) {
                if showsLyricsStage {
                    songInfo.frame(height: 16)
                    MusicLyricsFocusView(isSettingsPreview: vm.isSettingsPreviewInstance)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                } else {
                    nonLyricTrackStage
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: height, alignment: .topLeading)

            if musicManager.sources.count > 1 {
                MusicSourcePicker(music: musicManager)
                    .transition(.opacity.combined(with: .offset(x: 5)))
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: musicManager.sources.count > 1)
    }

    private var nonLyricTrackStage: some View {
        let isLight = colorScheme == .light
        return VStack(alignment: .leading, spacing: 4) {
            Spacer(minLength: 0)
            if !trimmedTitle.isEmpty {
                Text(trimmedTitle)
                    .notchReadableText()
                    .harborFont(isLight ? 15.5 : 16, weight: isLight ? .medium : .bold)
                    .foregroundStyle(isLight ? Color.black.opacity(0.92) : Color.primary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    // A new track used to overwrite the two lines in place.
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : HarborMotion.smooth, value: trimmedTitle)
            }
            let albumText = musicManager.album.trimmingCharacters(in: .whitespacesAndNewlines)
            if !albumText.isEmpty && albumText != "Self Love" && albumText != "Unknown" {
                Text(albumText)
                    .notchReadableText()
                    .harborFont(isLight ? 11.5 : 12, weight: isLight ? .regular : .medium)
                    .foregroundStyle(isLight ? Color.black.opacity(0.66) : Color.secondary)
                    .lineLimit(2)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : HarborMotion.smooth, value: albumText)
            } else if !sourceSubtitle.isEmpty {
                Text(sourceSubtitle)
                    .notchReadableText()
                    .harborFont(isLight ? 11.5 : 12, weight: isLight ? .regular : .medium)
                    .foregroundStyle(isLight ? Color.black.opacity(0.66) : Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
    }

    private var scrubTrackIdentity: [String] {
        [musicManager.selectedSourceID ?? "", musicManager.bundleIdentifier ?? "", musicManager.songTitle,
         musicManager.artistName, musicManager.album]
    }

    private func cancelScrub() {
        dragging = false
        vm.isMusicScrubbing = false
    }

    private var songInfo: some View {
        let isLight = colorScheme == .light
        return HStack(spacing: 7) {
            if trimmedTitle.isEmpty {
                Text(musicManager.isPlaying ? "正在播放" : "已暂停")
                    .notchReadableText()
                    .harborFont(13, weight: isLight ? .medium : .semibold)
                    .foregroundStyle(isLight ? Color.black.opacity(0.92) : Color.primary)
            } else {
                Text(trimmedTitle).notchReadableText()
                    .harborFont(isLight ? 13.5 : 14, weight: isLight ? .medium : .semibold)
                    .foregroundStyle(isLight ? Color.black.opacity(0.92) : Color.primary)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : HarborMotion.smooth, value: trimmedTitle)
                    .layoutPriority(1)
            }
            if !sourceSubtitle.isEmpty {
                Text(sourceSubtitle).notchReadableText()
                    .harborFont(11, weight: isLight ? .regular : .medium)
                    .foregroundStyle(isLight ? Color.black.opacity(0.64) : Color.secondary)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : HarborMotion.smooth, value: sourceSubtitle)
            }
            Spacer(minLength: 3)

        }
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var transportWidth: CGFloat {
        let slots = activeSlots
        let buttons = slots.reduce(CGFloat.zero) { $0 + slotWidth(for: $1) }
        return buttons + CGFloat(max(0, slots.count - 1)) * 2
    }

    private func slotWidth(for slot: MusicControlButton) -> CGFloat {
        switch slot {
        case .playPause: return 32
        case .none: return Self.emptySlotWidth
        default: return 25
        }
    }

    private static let emptySlotWidth: CGFloat = 16

    @ViewBuilder
    private func transportControls(in width: CGFloat) -> some View {
        if width < transportWidth {
            ScrollView(.horizontal) { slotToolbar }
                .scrollIndicators(.never)
                .reservesHorizontalNotchScrolling()
        } else {
            slotToolbar
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    /// Pause the tick when the player is idle; lyrics and the scrubber share
    /// the same media clock when a track is playing.
    private var musicSlider: some View {
        let track = scrubTrackIdentity
        return MusicSliderView(
            duration: musicManager.songDuration,
            color: musicManager.avgColor,
            dragging: $dragging,
            timestampDate: musicManager.timestampDate,
            elapsedTime: musicManager.elapsedTime,
            playbackRate: musicManager.playbackRate,
            isPlaying: musicManager.isPlaying,
            repeatOne: musicManager.repeatMode == .one
        ) { newValue in
            guard scrubTrackIdentity == track, vm.notchState == .open, !vm.systemIslandPresentationActive else { return }
            musicManager.seek(to: newValue)
        }
        .id(track)
    }

    private var trimmedTitle: String {
        musicManager.songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedArtist: String {
        musicManager.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sourceSubtitle: String {
        if !trimmedArtist.isEmpty { return trimmedArtist }
        guard !musicManager.isSong, let bundle = musicManager.bundleIdentifier else { return "" }
        return BundleAppDisplayNameCache.displayName(for: bundle)
    }

    private var showsProgress: Bool {
        hasKnownDuration
    }

    private var hasKnownDuration: Bool {
        let duration = musicManager.songDuration
        return duration.isFinite && duration > 0
    }

    private var slotToolbar: some View {
        let slots = activeSlots
        return HStack(spacing: 2) {
            ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                slotView(for: slot)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// The settings page writes exactly the layout shown in its preview, so the
    /// island mirrors it one-to-one — empty slots become gaps instead of being
    /// filtered out, and controls that the current media cannot use stay in
    /// place instead of silently disappearing. Any implicit pruning here made a
    /// customised layout look like it had never been applied.
    private var activeSlots: [MusicControlButton] {
        let configured = slotLayout.slots
        let limit = min(
            max(configured.count, MusicControlButton.minSlotCount),
            MusicControlButton.maxSlotCount
        )
        return Array(configured.prefix(limit))
    }

    @ViewBuilder
    private func slotView(for slot: MusicControlButton) -> some View {
        switch slot {
        case .shuffle:
            MusicDeckButton(icon: "shuffle", label: "随机播放", active: musicManager.isShuffled) {
                MusicManager.shared.toggleShuffle()
            }
        case .previous:
            MusicDeckButton(icon: "backward.end.fill", label: musicManager.isSong ? "上一首" : "上一项") {
                MusicManager.shared.previousTrack()
            }
        case .playPause:
            MusicDeckButton(icon: musicManager.isPlaying ? "pause.fill" : "play.fill",
                            label: musicManager.isPlaying ? "暂停" : "播放", prominent: true) {
                MusicManager.shared.togglePlay()
            }
        case .next:
            MusicDeckButton(icon: "forward.end.fill", label: musicManager.isSong ? "下一首" : "下一项") {
                MusicManager.shared.nextTrack()
            }
        case .repeatMode:
            MusicDeckButton(icon: playbackModeIcon, label: playbackModeLabel, active: musicManager.isShuffled || musicManager.repeatMode != .off) {
                MusicManager.shared.cyclePlaybackMode()
            }
        case .volume:
            VolumeControlView()
        case .favorite:
            FavoriteControlButton()
        case .goBackward:
            MusicDeckButton(icon: "gobackward.15", label: "后退 15 秒") {
                MusicManager.shared.skip(seconds: -15)
            }
        case .goForward:
            MusicDeckButton(icon: "goforward.15", label: "前进 15 秒") {
                MusicManager.shared.skip(seconds: 15)
            }
        case .none:
            Color.clear
                .frame(width: Self.emptySlotWidth, height: 1)
                .allowsHitTesting(false)
        }
    }

    private var playbackModeIcon: String {
        if musicManager.isShuffled {
            return "shuffle"
        }
        switch musicManager.repeatMode {
        case .off:
            return "repeat"
        case .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }

    private var playbackModeLabel: String {
        if musicManager.isShuffled {
            return "随机播放（点击切换）"
        }
        switch musicManager.repeatMode {
        case .off:
            return "顺序播放（点击切换）"
        case .all:
            return "列表循环（点击切换）"
        case .one:
            return "单曲循环（点击切换）"
        }
    }

}

struct AirPodsMenuDetails: View {
    let device: DeviceAlert
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(device.name).font(.headline).lineLimit(1)
            HStack(spacing: 13) {
                if device.leftBattery != nil || device.rightBattery != nil {
                    level("左耳", value: device.leftBattery, charging: device.leftCharging)
                    level("右耳", value: device.rightBattery, charging: device.rightCharging)
                } else {
                    level("耳机", value: device.battery, charging: nil)
                }
                if device.symbol != "airpodsmax" {
                    level("充电盒", value: device.caseBattery, charging: device.caseCharging)
                }
            }
            AirPodsOutputControls(snapshotID: device.id, onOpenSettings: close)
        }
    }

    private func level(_ name: String, value: Int?, charging: Bool?) -> some View {
        VStack(spacing: 4) {
            HeadphoneBatteryRing(level: value, size: 25, label: name, charging: charging)
            Text(name).font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .frame(minWidth: 34)
    }
}

private struct AirPodsOutputControls: View {
    let snapshotID: UUID
    let onOpenSettings: () -> Void
    @ObservedObject private var volume = VolumeManager.shared
    @State private var shownVolume: Float?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let shownVolume {
                HStack(spacing: 6) {
                    HarborLabel("输出音量", systemImage: "speaker.wave.2")
                    Spacer(minLength: 4)
                    Button { adjust(-1) } label: { HarborIcon(systemName: "minus") }
                        .accessibilityLabel("降低 AirPods 音量")
                        .disabled(shownVolume <= 0)
                    Text(shownVolume, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(minWidth: 34)
                    Button { adjust(1) } label: { HarborIcon(systemName: "plus") }
                        .accessibilityLabel("提高 AirPods 音量")
                        .disabled(shownVolume >= 1)
                }
                .font(.caption)
            }
            Button {
                onOpenSettings()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.sound") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                HarborLabel("打开系统声音设置", systemImage: "gearshape")
            }
            .font(.caption)
            .help("在系统设置或控制中心管理设备和聆听模式")
        }
        .buttonStyle(HarborSystemButtonStyle(.borderless))
        .onAppear(perform: refresh)
        .onChange(of: volume.rawVolume) { _, _ in refresh() }
    }

    private func refresh() {
        let device = UnifiedActivities.shared.airPodsOutputDevice(for: snapshotID)
        shownVolume = device.flatMap { volume.adjustableOutputVolume(deviceID: $0) }
    }

    private func adjust(_ direction: Float) {
        guard let device = UnifiedActivities.shared.airPodsOutputDevice(for: snapshotID) else {
            shownVolume = nil
            return
        }
        volume.stepOutputVolume(deviceID: device, direction: direction)
        refresh()
    }
}

private struct MusicDeckButton: View {
    let icon: String
    let label: String
    var prominent = false
    var active = false
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let isLight = colorScheme == .light
        Button(action: action) {
            HarborIcon(systemName: icon, hovered: hovering)
                .harborFont(
                    prominent ? 12 : 10.5,
                    weight: isLight ? (prominent ? .medium : .regular) : (prominent ? .bold : .semibold)
                )
                .foregroundStyle(
                    isLight
                        ? Color.black.opacity(prominent || active || hovering ? 0.88 : 0.70)
                        : Color.primary.opacity(prominent || active || hovering ? 1 : 0.76)
                )
                .notchReadableText()
                .contentTransition(reduceMotion ? .identity : .symbolEffect)
                .offset(x: icon == "play.fill" ? 0.65 : 0)
                .frame(width: prominent ? 28 : 22, height: prominent ? 22 : 20)
                .frame(width: prominent ? 32 : 25, height: 24)
                // The glass covers the target, not just the glyph. Drawn on the
                // inner frame it was 6 pt narrower and 4 pt shorter than the
                // area the pointer actually clicked.
                .background {
                    if prominent || active || hovering {
                        NotchControlSurface(shape: Capsule(), emphasized: prominent || active, isHovered: hovering)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .scaleEffect(hovering ? (prominent ? 1.06 : 1.04) : 1.0)
        .changeEffect(.pulse(shape: Capsule(), style: colorScheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.18), drawingMode: .stroke),
                      value: icon, isEnabled: prominent && !reduceMotion)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: active)
        .onHover { value in
            withAnimation(reduceMotion ? nil : HarborMotion.snappy) { hovering = value }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct FavoriteControlButton: View {
    @ObservedObject var musicManager = MusicManager.shared

    var body: some View {
        MusicDeckButton(icon: iconName, label: musicManager.isFavoriteTrack ? "取消收藏" : "收藏",
                        active: musicManager.isFavoriteTrack) {
            MusicManager.shared.toggleFavoriteTrack()
        }
        .disabled(!musicManager.canFavoriteTrack)
        .opacity(musicManager.canFavoriteTrack ? 1 : 0.35)
    }

    private var iconName: String {
        musicManager.isFavoriteTrack ? "heart.fill" : "heart"
    }

}

// MARK: - Volume Control View

struct VolumeControlView: View {
    private struct Opening: Identifiable, Equatable {
        let id: UUID
        let token: MusicManager.VolumeCommandToken

        init(id: UUID = UUID(), token: MusicManager.VolumeCommandToken) {
            self.id = id
            self.token = token
        }
    }

    @ObservedObject var musicManager = MusicManager.shared
    @State private var volumeSliderValue: Double = 0.5
    @State private var dragging: Bool = false
    @State private var activeOpening: Opening? = nil
    @State private var volumeUpdateTask: Task<Void, Never>?
    @State private var volumeUpdateTaskID: UUID? = nil
    private let volumeUpdateThrottle: Duration = .milliseconds(200)
    
    @EnvironmentObject private var vm: BoringViewModel

    private var isPopoverShown: Bool {
        activeOpening != nil
    }

    private var canOpen: Bool {
        musicManager.volumeControlSupported && musicManager.volumeCommandToken != nil
    }

    private func popoverBinding(for captured: Opening?) -> Binding<Opening?> {
        Binding(
            get: {
                guard let captured, activeOpening == captured else { return nil }
                return captured
            },
            set: { next in
                guard let captured, next == nil else { return }
                closePopover(for: captured)
            }
        )
    }

    var body: some View {
        let currentOpening = activeOpening
        MusicDeckButton(icon: volumeIcon, label: "播放器音量", active: isPopoverShown) {
            if let current = activeOpening {
                closePopover(for: current)
            } else {
                openPopover()
            }
        }
        .disabled(!canOpen)
        .opacity(canOpen ? 1 : 0.35)
        .popover(item: popoverBinding(for: currentOpening), arrowEdge: .bottom) { opening in
            VStack(spacing: 6) {
                HStack {
                    HarborLabel("播放器音量", systemImage: volumeIcon)
                    Spacer(minLength: 8)
                    Text(volumeSliderValue, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
                .font(.caption.weight(.medium))
                CustomSlider(
                    value: sliderValueBinding(for: opening), range: 0...1, color: .primary,
                    dragging: sliderDraggingBinding(for: opening), lastDragged: .constant(.distantPast),
                    effectiveHeight: 22, accessibilityName: "播放器音量",
                    onValueChange: { newValue in
                        handleCommit(newValue, for: opening)
                    },
                    onDragChange: { newValue in
                        handleDragChange(newValue, for: opening)
                    },
                    onDragCancelled: {
                        handleDragCancelled(for: opening)
                    }
                )
                .frame(height: 22)
            }
            .padding(12)
            .frame(width: 174)
            .harborPopoverChrome(fillsSurface: true)
            .onDisappear {
                closePopover(for: opening)
            }
        }
        .onChange(of: musicManager.volumeCommandToken) { _, _ in
            guard let current = activeOpening else { return }
            if !musicManager.volumeControlSupported || musicManager.volumeCommandToken != current.token {
                closePopover(for: current)
            }
        }
        .onReceive(musicManager.$volume) { volume in
            if !dragging { volumeSliderValue = Self.clampedVolume(volume) }
        }
        .onChange(of: musicManager.volumeControlSupported) { _, _ in
            guard !musicManager.volumeControlSupported, let current = activeOpening else { return }
            closePopover(for: current)
        }
        .onDisappear {
            cancelAllPendingWork()
            dragging = false
            activeOpening = nil
            vm.isMusicVolumePopoverActive = false
        }
    }

    private static func clampedVolume(_ volume: Double) -> Double {
        volume.isFinite ? min(1, max(0, volume)) : 0
    }

    private func isValid(_ opening: Opening) -> Bool {
        activeOpening == opening
            && musicManager.volumeControlSupported
            && musicManager.volumeCommandToken == opening.token
    }

    private func openPopover() {
        guard musicManager.volumeControlSupported,
              let token = musicManager.volumeCommandToken
        else { return }
        cancelAllPendingWork()
        dragging = false
        volumeSliderValue = Self.clampedVolume(musicManager.volume)
        activeOpening = Opening(token: token)
        vm.isMusicVolumePopoverActive = true
    }

    private func closePopover(for opening: Opening) {
        guard activeOpening == opening else { return }
        cancelAllPendingWork()
        dragging = false
        activeOpening = nil
        vm.isMusicVolumePopoverActive = false
    }

    private func cancelAllPendingWork() {
        volumeUpdateTask?.cancel()
        volumeUpdateTask = nil
        volumeUpdateTaskID = nil
    }

    private func cancelPendingVolumeUpdate(for opening: Opening) {
        guard activeOpening == opening else { return }
        cancelAllPendingWork()
    }

    private func sliderValueBinding(for opening: Opening) -> Binding<Double> {
        let fallbackValue = volumeSliderValue
        return Binding(
            get: {
                guard isValid(opening) else { return fallbackValue }
                return volumeSliderValue
            },
            set: { newValue in
                guard isValid(opening) else { return }
                volumeSliderValue = newValue
            }
        )
    }

    private func sliderDraggingBinding(for opening: Opening) -> Binding<Bool> {
        Binding(
            get: {
                guard isValid(opening) else { return false }
                return dragging
            },
            set: { newDragging in
                guard isValid(opening) else { return }
                dragging = newDragging
            }
        )
    }

    private func handleCommit(_ newValue: Double, for opening: Opening) {
        guard isValid(opening) else { return }
        cancelPendingVolumeUpdate(for: opening)
        musicManager.setVolume(to: newValue, expected: opening.token)
    }

    private func handleDragChange(_ newValue: Double, for opening: Opening) {
        guard isValid(opening) else { return }
        cancelPendingVolumeUpdate(for: opening)
        let taskID = UUID()
        volumeUpdateTaskID = taskID
        volumeUpdateTask = Task { @MainActor in
            do {
                try await Task.sleep(for: volumeUpdateThrottle)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  volumeUpdateTaskID == taskID,
                  isValid(opening)
            else { return }
            volumeUpdateTask = nil
            volumeUpdateTaskID = nil
            musicManager.setVolume(to: newValue, expected: opening.token)
        }
    }

    private func handleDragCancelled(for opening: Opening) {
        guard isValid(opening) else { return }
        cancelPendingVolumeUpdate(for: opening)
        dragging = false
        volumeSliderValue = Self.clampedVolume(musicManager.volume)
    }

    private var volumeIcon: String {
        if !musicManager.volumeControlSupported {
            return "speaker.slash"
        } else if volumeSliderValue == 0 {
            return "speaker.slash.fill"
        } else if volumeSliderValue < 0.33 {
            return "speaker.1.fill"
        } else if volumeSliderValue < 0.66 {
            return "speaker.2.fill"
        } else {
            return "speaker.3.fill"
        }
    }
}

// MARK: - Main View

struct NotchHomeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var activities = UnifiedActivities.shared
    @Default(.notchWeatherCity) private var weatherCity
    let albumArtNamespace: Namespace.ID
    var compactMusic = false
    var viewportHeight: CGFloat = 100
    var hasUnidentifiedAudio = false
    var refreshWeather: () -> Void = {}

    var body: some View {
        mainContent
            .transition(.opacity)
    }

    private var mainContent: some View {
        let showsCalendar = !compactMusic
        return HStack(alignment: .top, spacing: 15) {
            if showsCalendar {
                HStack(alignment: .top, spacing: 10) {
                    weatherColumn.frame(width: 92)
                    CalendarView()
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .layoutPriority(1)
                }
                    .frame(maxWidth: .infinity)
                    .onHover { isHovering in
                        vm.isHoveringCalendar = isHovering
                    }
                    .environmentObject(vm)
                    .transition(.opacity)
            } else {
                MusicPlayerView(albumArtNamespace: albumArtNamespace, viewportHeight: viewportHeight,
                                hasUnidentifiedAudio: hasUnidentifiedAudio)
            }

        }
    }

    private var weatherColumn: some View {
        let warnings = activities.weatherWarnings.filter { $0.expires > Date().timeIntervalSince1970 }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                HarborLabel("天气", systemImage: "cloud.sun")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))
                    .notchReadableText()
                Spacer(minLength: 0)
                if !weatherCity.isEmpty {
                    Button(action: refreshWeather) {
                        HarborIcon(systemName: "arrow.clockwise").font(.caption2)
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .notchReadableText()
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(NotchControlStyle())
                    .help("立即刷新天气")
                    .accessibilityLabel("立即刷新天气")
                }
            }
            if let weather = activities.currentWeather {
                Link(destination: URL(string: "https://open-meteo.com/")!) {
                    VStack(alignment: .leading, spacing: 4) {
                        HarborIcon(systemName: weather.symbol).harborFont(18, weight: .medium)
                            .foregroundStyle(Color.primary.opacity(0.94))
                            .notchReadableText()
                        Text(weather.detail)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .notchReadableText()
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Text(weather.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary.opacity(0.86))
                            .notchReadableText()
                            .lineLimit(1)
                        if warnings.isEmpty, let updated = activities.weatherUpdatedAt {
                            Text("更新于 \(updated.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(Color.primary.opacity(0.78))
                                .notchReadableText()
                        }
                    }
                }
                .buttonStyle(NotchControlStyle())
                .help("天气数据：Open-Meteo")
            } else {
                Text(weatherCity.isEmpty ? "在设置中填写城市" : (activities.weatherRefreshMessage ?? "等待天气数据"))
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .notchReadableText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !warnings.isEmpty {
                WeatherWarningsButton(warnings: warnings)
            } else if activities.currentWeather != nil, let message = activities.weatherRefreshMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .notchReadableText()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
        .padding(6)
        .background {
            let isDark = colorScheme == .dark
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDark ? Color.black.opacity(0.18) : Color.white.opacity(0.38))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: isDark
                                    ? [.white.opacity(0.10), .white.opacity(0.03)]
                                    : [.white.opacity(0.45), .white.opacity(0.12)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: isDark
                                    ? [.white.opacity(0.24), .white.opacity(0.08)]
                                    : [.white.opacity(0.75), .black.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.65
                        )
                }
        }
    }
}

private struct WeatherWarningsButton: View {
    let warnings: [IslandActivity]
    @State private var open = false
    @EnvironmentObject private var vm: BoringViewModel

    var body: some View {
        Button { open.toggle() } label: {
            HarborLabel("\(warnings.count) 条预警", systemImage: "exclamationmark.triangle")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange.opacity(0.72))
                .lineLimit(1)
        }
        .buttonStyle(NotchControlStyle())
        .accessibilityIdentifier("notch-weather-warnings")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 9) {
                Text("气象预警").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(warnings) { warning in
                            if let url = warning.weatherWarningURL {
                                Link(destination: url) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(warning.title).font(.subheadline.weight(.semibold))
                                        Text(warning.detail)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let start = warning.weatherStartsAt {
                                            let date = Date(timeIntervalSince1970: start)
                                            Text(date > Date() ? "即将生效 · \(date.formatted(.dateTime.month().day().hour().minute()))"
                                                : date.formatted(.dateTime.month().day().hour().minute()))
                                                .monospacedDigit().font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(NotchControlStyle())
                            }
                        }
                    }
                }
                .frame(maxHeight: 215)
            }
            .padding(13)
            .frame(width: 292, alignment: .leading)
        }
        .onChange(of: open) { _, value in vm.isWeatherWarningListOpen = value }
        .onDisappear { vm.isWeatherWarningListOpen = false }
    }
}

private func albumLyricInk(_ color: NSColor, lightSurface: Bool = false) -> NSColor {
    if lightSurface {
        let darkBase = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.13, alpha: 1)
        guard let rgb = color.usingColorSpace(.sRGB),
              let mixed = darkBase.blended(withFraction: 0.14, of: rgb.withAlphaComponent(1)) else { return darkBase }
        return mixed
    }
    guard let rgb = color.usingColorSpace(.sRGB),
          let mixed = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            .blended(withFraction: 0.08, of: rgb.withAlphaComponent(1)) else { return .white }
    return mixed
}

private struct MusicLyricsFocusView: View {
    var desktop: Bool = false
    var isSettingsPreview = false
    @AppStorage("desktopLyricsInk") private var customInk = ""
    @AppStorage("desktopLyricsFont") private var desktopFont = 27
    @AppStorage("desktopLyricsFontFamily") private var desktopFontFamily = "system"
    @AppStorage("desktopLyricsHorizontal") private var desktopHorizontal = false
    @AppStorage("desktopLyricsPopMode") private var desktopWordPop = false
    @AppStorage(DesktopLyricsStyle.styleKey) private var desktopStyleRaw = ""
    @AppStorage("desktopLyricsIntensity") private var desktopIntensity = "normal"
    @AppStorage("desktopLyricsColorMode") private var desktopColorMode = "aurora"
    @AppStorage("desktopLyricsParticles") private var desktopParticles = true
    @AppStorage("desktopLyricsShowTranslation") private var desktopShowTranslation = true
    @Default(.desktopLyricsShowAlbumDisc) private var desktopShowAlbumDisc
    @Default(.lyricLineCount) private var notchLineCount
    @AppStorage(DesktopLyricsController.lineCountKey) private var desktopLineCount = 2
    private var resolvedDesktopStyle: DesktopLyricsStyle {
        if let style = DesktopLyricsStyle(rawValue: desktopStyleRaw) { return style }
        if desktopWordPop { return .kinetic }
        if desktopHorizontal { return .duet }
        return .stage3d
    }
    private var lineCount: Int { desktop ? (desktopWordPop ? 1 : min(2, max(1, desktopLineCount))) : notchLineCount }
    @ObservedObject private var music = MusicManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchTextContrast) private var contrast
    @State private var lineHeights: [Int: CGFloat] = [:]
    @State private var foliaRendered = false
    @State private var foliaFailed = false
    /// 音乐歌词统一采用高通透白字配柔和光晕（日间模式启用强对比柔和投影，避免黑色歌词显脏）
    private var usesLightInkSurface: Bool { false }

    private var plainLyricLines: [String] {
        music.currentLyrics
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func anchorY(for current: Int, in containerHeight: CGFloat) -> CGFloat {
        let activeHeight = max(19, lineHeights[current] ?? 20)
        let preferredCenter = lineCount == 1
            ? containerHeight * 0.48
            : (current <= 0 ? min(containerHeight * 0.30, activeHeight / 2 + 4) : containerHeight * 0.34)
        let unclamped = preferredCenter - activeHeight / 2
        guard activeHeight <= containerHeight - 4 else { return 1 }
        return min(max(2, unclamped), containerHeight - activeHeight - 2)
    }

    private func trackOffset(_ index: Int, around current: Int, in containerHeight: CGFloat) -> CGFloat {
        let base = anchorY(for: current, in: containerHeight)
        func step(_ idx: Int) -> CGFloat {
            let h = max(18, lineHeights[idx] ?? 19)
            return idx == current ? h + 4 : h * 0.86 + 3
        }
        if index == current { return base }
        if index < current {
            return base - (index..<current).reduce(CGFloat.zero) { $0 + step($1) }
        }
        return base + (current..<index).reduce(CGFloat.zero) { $0 + step($1) }
    }

    var body: some View {
        if music.syncedLyrics.isEmpty {
            if music.isFetchingLyrics {
                Text("正在匹配同步歌词…")
                    .notchReadableText()
                    .harborFont(13, weight: .medium)
                    .foregroundStyle(usesLightInkSurface ? Color.primary.opacity(0.72) : .white.opacity(0.78))
                    .shadow(color: colorScheme == .light ? Color.black.opacity(0.32) : .clear, radius: 1.5, y: 0.6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else if !plainLyricLines.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(plainLyricLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .notchReadableText()
                                .harborFont(desktop ? CGFloat(desktopFont) : 14.5, weight: .semibold)
                                .foregroundStyle(usesLightInkSurface ? Color.primary.opacity(0.88) : .white.opacity(0.88))
                                .shadow(color: colorScheme == .light ? Color.black.opacity(0.38) : .clear, radius: 1.6, y: 0.7)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .mask(LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.06),
                        .init(color: .black, location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ))
            } else {
                Text("暂无带时间轴的歌词")
                    .notchReadableText()
                    .harborFont(13, weight: .medium)
                    .foregroundStyle(usesLightInkSurface ? Color.primary.opacity(0.66) : .white.opacity(0.72))
                    .shadow(color: colorScheme == .light ? Color.black.opacity(0.32) : .clear, radius: 1.5, y: 0.6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        } else {
            let syncTrigger = "\(music.lyricsTimingRevision)|\(music.elapsedTime)|\(music.timestampDate.timeIntervalSinceReferenceDate)|\(music.isPlaying)|\(music.playbackRate)|\(music.repeatMode.rawValue)|\(lineCount)|\(desktop ? desktopFont : 0)|\(desktop ? desktopFontFamily : "")|\(desktop ? customInk : "")|\(desktop ? desktopHorizontal : false)|\(desktop ? desktopWordPop : false)|\(desktop ? resolvedDesktopStyle.rawValue : "")|\(desktop ? desktopIntensity : "")|\(desktop ? desktopColorMode : "")|\(desktop ? desktopParticles : false)|\(desktop ? desktopShowTranslation : false)|\(desktop ? desktopShowAlbumDisc : false)|\(colorScheme == .light)"
            ZStack {
                if !foliaRendered || foliaFailed { nativeRail }
                if !foliaFailed, let url = Bundle.main.url(forResource: "FoliaRail", withExtension: "html") {
                    FoliaLyricsRail(
                        file: url,
                        host: desktop ? .desktop : (isSettingsPreview ? .settingsPreview : .shared),
                        music: music,
                        reduceMotion: reduceMotion,
                        lineCount: lineCount,
                        strongContrast: !desktop && (colorScheme == .light || contrast != .standard),
                        lightSurface: false,
                        syncTrigger: syncTrigger
                    ) { rendered in
                        if foliaRendered != rendered || foliaFailed != !rendered {
                            foliaRendered = rendered
                            foliaFailed = !rendered
                        }
                    }
                    .opacity(foliaRendered ? 1 : 0.001)
                    .allowsHitTesting(foliaRendered)
                    .accessibilityHidden(!foliaRendered)
                }
            }
            .onChange(of: [music.selectedSourceID ?? "", music.songTitle, music.artistName]) { _, _ in
                lineHeights.removeAll()
            }
            .onChange(of: music.lyricsTimingRevision) { _, _ in
                lineHeights.removeAll()
            }
            .onDisappear {
                foliaRendered = false
                foliaFailed = false
            }
            .modifier(DesktopUnclippedModifier(unclipped: desktop))
        }
    }

    private static let creditLineRegex = try? NSRegularExpression(
        pattern: #"^(?:作[词詞曲]|[编編]曲|[词詞曲]|[製制]作人?)\s*[:：]"#
    )

    private static func isCreditLine(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = creditLineRegex else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    private var nativeRail: some View {
        let activeGlowColor = Color(nsColor: music.avgColor).opacity(0.50)
        return TimelineView(.animation(minimumInterval: reduceMotion ? 0.08 : HarborMotion.frameInterval(fps: 60), paused: !music.isPlaying || music.syncedLyrics.isEmpty)) { timeline in
            let elapsed = music.estimatedPlaybackPosition(at: timeline.date)
            let frame = MusicLyricTimeline.frame(lines: music.syncedLyrics, plain: music.currentLyrics, elapsed: elapsed)
            let displayed = frame.isPrelude ? "前奏" : (frame.index != nil && frame.current.isEmpty) ? "间奏" : frame.current.isEmpty
                ? (music.isFetchingLyrics ? "正在载入歌词…" : "暂无匹配歌词") : frame.current
            let current = frame.index ?? -1
            let lowerBound = lineCount == 1 ? current : max(-1, current - 1)
            let upperBound = min(music.syncedLyrics.count - 1, current + (lineCount == 1 ? 0 : 2))
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    if !music.syncedLyrics.isEmpty, lowerBound <= upperBound {
                        ForEach(lowerBound...upperBound, id: \.self) { index in
                            let distance = index - current
                            let active = distance == 0
                            let line = index < 0 ? "前奏" : music.syncedLyrics[index].text
                            let label = line.isEmpty ? "间奏" : line
                            let isCredit = Self.isCreditLine(label)
                            let start = index < 0 ? 0 : music.syncedLyrics[index].time
                            let end = index + 1 < music.syncedLyrics.count
                                ? music.syncedLyrics[index + 1].time : max(start + 0.25, music.songDuration)
                            let fraction = min(1, max(0, (elapsed - start) / max(0.25, end - start)))
                            Button {
                                if index >= 0 { music.seek(toLyric: music.syncedLyrics[index].time) }
                            } label: {
                                lyricText(label, active: active, progress: fraction)
                                    .harborFont(desktop ? CGFloat(desktopFont) * (active ? 1 : 0.78) : (active ? (isCredit ? 12.5 : 15.5) : 12.5), weight: active ? .bold : .semibold)
                                    .shadow(color: usesLightInkSurface ? .clear : Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.72), radius: usesLightInkSurface ? 0 : 1.8, y: usesLightInkSurface ? 0 : 1)
                                    .shadow(color: (active && !usesLightInkSurface) ? activeGlowColor : .clear, radius: 6, y: 0)
                                    .lineLimit(active ? nil : 3)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(width: max(1, geometry.size.width), alignment: .leading)
                                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                                        lineHeights[index] = height
                                    }
                            }
                            .buttonStyle(NotchControlStyle())
                            .scaleEffect(active ? 1 : 0.89, anchor: .topLeading)
                            .opacity(active ? 1 : distance < 0 ? 0.36 : (distance == 1 ? 0.76 : 0.42))
                            .offset(y: trackOffset(index, around: current, in: geometry.size.height))
                            .transition(.identity)
                            .allowsHitTesting(index >= 0)
                            .accessibilityHidden(index < 0)
                            .accessibilityLabel("跳到歌词：\(label)")
                        }
                    } else {
                        Text(displayed)
                            .harborFont(15, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 7)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84), value: current)
            }
            .mask(LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.06),
                    .init(color: .black, location: 0.90),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            ))
            .accessibilityValue(displayed)
        }
        .id([music.selectedSourceID ?? "", music.songTitle, music.artistName])
        .accessibilityLabel("歌词")
    }

    @ViewBuilder
    private func lyricText(_ label: String, active: Bool, progress: Double) -> some View {
        let color: Color = {
            if desktop, let rgb = Int(customInk.dropFirst(), radix: 16), customInk.hasPrefix("#") {
                return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                             green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
            }
            return Color(nsColor: albumLyricInk(music.avgColor, lightSurface: usesLightInkSurface))
        }()
        if #available(macOS 15.0, *), active, !reduceMotion {
            Text(label).notchReadableText().foregroundStyle(color)
                .textRenderer(MonetLineSweep(progress: progress))
        } else if active {
            Text(label).notchReadableText().foregroundStyle(color)
        } else {
            Text(label).notchReadableText().foregroundStyle(desktop ? color : (usesLightInkSurface ? Color.primary.opacity(0.76) : .white))
        }
    }
}

@available(macOS 15.0, *)
private struct MonetLineSweep: TextRenderer {
    var progress: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let total = layout.reduce(CGFloat.zero) { $0 + $1.typographicBounds.rect.width }
        var remaining = total * progress
        let feather: CGFloat = 14
        for line in layout {
            let rect = line.typographicBounds.rect
            var base = context
            base.opacity = 0.46
            base.draw(line)
            if remaining > 0 {
                let rtl = line.first?.layoutDirection == .rightToLeft
                let solidWidth = min(rect.width, max(0, remaining - feather))
                if solidWidth > 0 {
                    var lit = context
                    let x = rtl ? rect.maxX - solidWidth : rect.minX
                    lit.clip(to: Path(CGRect(x: x, y: rect.minY - 3, width: solidWidth, height: rect.height + 6)))
                    lit.draw(line)
                }
                // Soft feathered leading edge so karaoke sweep flows smoothly without a hard cut.
                let headStart = solidWidth
                let headEnd = min(rect.width, remaining)
                let headWidth = max(0, headEnd - headStart)
                if headWidth > 0.5 {
                    let steps = 4
                    let slice = headWidth / CGFloat(steps)
                    for step in 0..<steps {
                        var soft = context
                        let frac = 1.0 - (Double(step) + 0.5) / Double(steps)
                        soft.opacity = 0.46 + 0.54 * frac
                        let offset = headStart + CGFloat(step) * slice
                        let sx = rtl ? rect.maxX - offset - slice : rect.minX + offset
                        soft.clip(to: Path(CGRect(x: sx, y: rect.minY - 3, width: slice + 0.5, height: rect.height + 6)))
                        soft.draw(line)
                    }
                }
            }
            remaining -= rect.width
        }
    }
}

@MainActor
private final class FoliaWebViewHost: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = FoliaWebViewHost()
    static let desktop = FoliaWebViewHost(isDesktop: true)
    static let settingsPreview = FoliaWebViewHost()
    private let isDesktop: Bool

    init(isDesktop: Bool = false) {
        self.isDesktop = isDesktop
        super.init()
    }

    private(set) var webView: WKWebView?
    private var loadedFileURL: URL?
    private(set) var ready = false
    private(set) var hasRenderedOnce = false
    private var inFlight = false
    private var pendingSync = false
    private var pendingForce = false
    private var syncEpoch: UInt64 = 0
    private var activeOwnerID: UUID?
    private weak var activeContainer: NSView?
    private var timeout: Task<Void, Never>?
    private var reportRender: ((Bool) -> Void)?

    private var lineCount = 2
    private var reduced = false
    private var strongContrast = false
    private var lightSurface = false
    private var lastKey: String?
    private var lastRawElapsed: Double?
    private var lastTimestampDate: Date?
    private var lastPlaying: Bool?
    private var lastRate: Double?
    private var lastReduced: Bool?
    private var lastAlbumInk: String?
    private var lastAccentInk: String?
    private var lastStrongContrast: Bool?
    private var lastLightSurface: Bool?
    private var renderedTrackKey: String?
    private var selectedSourceID: String?

    func pushAudioPower(_ level: Double) {
        guard isDesktop, ready, hasRenderedOnce, !inFlight, let web = webView else { return }
        let clamped = min(1.0, max(0.0, level))
        let script = String(format: "window.setFoliaAudioPower&&window.setFoliaAudioPower(%.3f)", clamped)
        web.evaluateJavaScript(script, completionHandler: nil)
    }

    func ensureWebView(for file: URL) -> WKWebView {
        if let existing = webView, loadedFileURL == file {
            return existing
        }
        teardownWebView()
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "foliaReady")
        config.userContentController.add(self, name: "foliaSeek")
        config.userContentController.add(self, name: "foliaRendered")
        config.userContentController.add(self, name: "foliaTogglePlay")
        let web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        webView = web
        loadedFileURL = file
        ready = false
        hasRenderedOnce = false
        lastKey = nil
        scheduleRenderTimeout()
        return web
    }

    private func scheduleRenderTimeout() {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled, !self.hasRenderedOnce else { return }
            self.reportRender?(false)
        }
    }

    private func teardownWebView() {
        timeout?.cancel()
        syncEpoch &+= 1
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "foliaReady")
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "foliaSeek")
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "foliaRendered")
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "foliaTogglePlay")
        }
        webView = nil
        loadedFileURL = nil
        activeOwnerID = nil
        activeContainer = nil
        ready = false
        hasRenderedOnce = false
        inFlight = false
        pendingSync = false
        pendingForce = false
        lastKey = nil
        renderedTrackKey = nil
    }

    private func emitRenderStatus(_ rendered: Bool, ownerID: UUID?) {
        Task { @MainActor [weak self] in
            guard let self, ownerID == nil || self.activeOwnerID == ownerID else { return }
            self.reportRender?(rendered)
        }
    }

    func attach(owner: UUID, container: NSView, file: URL) -> WKWebView {
        let web = ensureWebView(for: file)
        activeOwnerID = owner
        activeContainer = container
        if web.superview !== container {
            web.removeFromSuperview()
            web.frame = container.bounds
            web.autoresizingMask = [.width, .height]
            container.addSubview(web)
        }
        return web
    }

    func detach(owner: UUID, container: NSView) {
        if activeOwnerID == owner {
            activeOwnerID = nil
            reportRender = nil
        }
        if activeContainer === container {
            activeContainer = nil
        }
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
    }

    func handleContainerLayout(owner: UUID, size: CGSize) {
        guard activeOwnerID == owner, size.width >= 40, size.height >= 12, let web = webView, web.window != nil else { return }
        if ready {
            web.evaluateJavaScript("window.kickFoliaLayout&&window.kickFoliaLayout()", completionHandler: nil)
            sync(force: false)
            if hasRenderedOnce {
                emitRenderStatus(true, ownerID: owner)
            }
        }
    }

    func update(owner: UUID, lineCount: Int, reduced: Bool, strongContrast: Bool, lightSurface: Bool, reportRender: @escaping (Bool) -> Void) {
        guard activeOwnerID == owner else { return }
        self.lineCount = lineCount
        self.reduced = reduced
        self.strongContrast = strongContrast
        self.lightSurface = lightSurface
        self.reportRender = reportRender
        if hasRenderedOnce, let web = webView, web.window != nil, web.bounds.width >= 40, web.bounds.height >= 12 {
            web.evaluateJavaScript("window.kickFoliaLayout&&window.kickFoliaLayout()", completionHandler: nil)
            emitRenderStatus(true, ownerID: owner)
        }
        sync(force: false)
    }

    func forceSyncOnAttach() {
        syncEpoch &+= 1
        lastRawElapsed = nil
        lastKey = nil
        sync(force: true)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        teardownWebView()
        reportRender?(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportRender?(false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportRender?(false)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        if message.name == "foliaRendered" {
            timeout?.cancel()
            hasRenderedOnce = true
            if let web = webView, web.window != nil, web.bounds.width >= 40, web.bounds.height >= 12 {
                emitRenderStatus(true, ownerID: activeOwnerID)
            }
        } else if message.name == "foliaReady" {
            ready = true
            lastKey = nil
            sync(force: true)
        } else if message.name == "foliaTogglePlay" {
            MusicManager.shared.togglePlay()
        } else if message.name == "foliaSeek", let time = message.body as? Double, time.isFinite {
            let music = MusicManager.shared
            let shownTrackKey = renderedTrackKey
            let liveTrackKey = music.lyricTimingTrackKey ?? "\(music.songTitle)|\(music.artistName)"
            guard shownTrackKey == liveTrackKey, selectedSourceID == music.selectedSourceID else { return }
            if music.syncedLyrics.contains(where: { abs($0.time - time) < 0.01 }) {
                music.seek(toLyric: time)
            }
        }
    }

    func sync(force: Bool) {
        guard ready, let web = webView else { return }
        if inFlight {
            pendingSync = true
            if force { pendingForce = true }
            return
        }
        let music = MusicManager.shared
        let now = Date()
        let elapsed = music.estimatedPlaybackPosition(at: now)
        let rawElapsed = music.elapsedTime
        let timestampDate = music.timestampDate
        let anchorWallMs: Double = timestampDate == .distantPast ? 0 : timestampDate.timeIntervalSince1970 * 1000
        let playing = music.isPlaying
        let rate = music.playbackRate.isFinite ? music.playbackRate : 1
        let rich = music.richSyncedLyrics
        let lyrics = music.syncedLyrics
        let trackKey = music.lyricTimingTrackKey ?? "\(music.songTitle)|\(music.artistName)"
        let defaults = UserDefaults.standard
        let desktopFont = defaults.object(forKey: "desktopLyricsFont") as? Int ?? 27
        let fontFamily = isDesktop ? defaults.string(forKey: "desktopLyricsFontFamily") ?? "system" : "system"
        let desktopStyle = isDesktop ? DesktopLyricsStyle.resolved(from: defaults) : .karaoke
        let animationIntensity = isDesktop ? (defaults.string(forKey: "desktopLyricsIntensity") ?? "normal") : "normal"
        let colorMode = isDesktop ? (defaults.string(forKey: "desktopLyricsColorMode") ?? "aurora") : "album"
        let particlesEnabled = isDesktop ? (defaults.object(forKey: "desktopLyricsParticles") as? Bool ?? true) : false
        let showTranslation = isDesktop ? (defaults.object(forKey: "desktopLyricsShowTranslation") as? Bool ?? true) : false
        let alignLeft = isDesktop && desktopStyle == .stage3d && Defaults[.desktopLyricsShowAlbumDisc]
        let wordPop = isDesktop && desktopStyle == .kinetic
        let horizontal = isDesktop && desktopStyle == .duet
        let sentLightSurface = !isDesktop && lightSurface
        let customInk = isDesktop ? defaults.string(forKey: "desktopLyricsInk") ?? "" : ""
        let key = "\(isDesktop ? desktopFont : 0)|\(fontFamily)|\(desktopStyle.rawValue)|\(animationIntensity)|\(colorMode)|\(customInk)|\(particlesEnabled)|\(showTranslation)|\(alignLeft)|\(horizontal)|\(wordPop)|\(sentLightSurface)|\(trackKey)|\(music.lyricsTimingRevision)|\(music.songDuration)|\(music.repeatMode.rawValue)|\(lineCount)"
        let changed = force || lastKey != key
        let rgb = albumLyricInk(music.avgColor, lightSurface: sentLightSurface).usingColorSpace(.sRGB)
        let channels = [rgb?.redComponent, rgb?.greenComponent, rgb?.blueComponent].map {
            Int((min(1, max(0, $0 ?? 1)) * 255).rounded())
        }
        let albumInk = (isDesktop && colorMode == "custom" && !customInk.isEmpty)
            ? customInk
            : String(format: "#%02x%02x%02x", channels[0], channels[1], channels[2])
        let vibrantRGB = (music.avgColor.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.49, green: 0.97, blue: 0.83, alpha: 1))
            .blended(withFraction: 0.35, of: .white) ?? .white
        let vibrantHex = String(
            format: "#%02x%02x%02x",
            Int((min(1, max(0, vibrantRGB.redComponent)) * 255).rounded()),
            Int((min(1, max(0, vibrantRGB.greenComponent)) * 255).rounded()),
            Int((min(1, max(0, vibrantRGB.blueComponent)) * 255).rounded())
        )
        let analogousHex: String = {
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            vibrantRGB.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            let shifted = NSColor(hue: (h + 0.08).truncatingRemainder(dividingBy: 1.0), saturation: min(1, max(0.35, s)), brightness: min(1, max(0.75, b)), alpha: 1)
                .usingColorSpace(.sRGB) ?? vibrantRGB
            return String(
                format: "#%02x%02x%02x",
                Int((min(1, max(0, shifted.redComponent)) * 255).rounded()),
                Int((min(1, max(0, shifted.greenComponent)) * 255).rounded()),
                Int((min(1, max(0, shifted.blueComponent)) * 255).rounded())
            )
        }()
        let accentInk: String = {
            switch colorMode {
            case "album": return vibrantHex
            case "sunset": return "#ffd89b"
            case "pure": return "#ffffff"
            case "custom": return customInk.isEmpty ? "#7ef7d4" : customInk
            default: return "#7ef7d4"
            }
        }()
        let secondaryAccentInk: String = {
            switch colorMode {
            case "album": return analogousHex
            case "sunset": return "#ff94a8"
            case "pure": return "#b8d4ff"
            case "custom": return customInk.isEmpty ? "#7ab8ff" : customInk
            default: return "#7ab8ff"
            }
        }()
        let anchorChanged = lastRawElapsed != rawElapsed || lastTimestampDate != timestampDate
            || lastPlaying != playing || lastRate != rate
        guard changed || anchorChanged || lastReduced != reduced || lastAlbumInk != albumInk || lastAccentInk != accentInk
            || lastStrongContrast != strongContrast || lastLightSurface != sentLightSurface else { return }
        let sentContrast = strongContrast

        var payload: [String: Any] = [
            "key": key,
            "trackKey": trackKey,
            "elapsed": elapsed,
            "anchorElapsed": rawElapsed.isFinite ? max(0, rawElapsed) : 0,
            "anchorWallMs": anchorWallMs,
            "rate": rate,
            "playing": playing,
            "repeatOne": music.repeatMode == .one,
            "reduced": reduced,
            "albumInk": albumInk,
            "accentInk": accentInk,
            "secondaryAccentInk": secondaryAccentInk,
            "strongContrast": sentContrast,
            "lightSurface": sentLightSurface,
            "lineCount": lineCount,
            "desktop": isDesktop,
            "desktopStyle": desktopStyle.rawValue,
            "animationIntensity": animationIntensity,
            "particles": particlesEnabled,
            "showTranslation": showTranslation,
            "alignLeft": alignLeft,
            "songTitle": music.songTitle,
            "artistName": music.artistName,
            "desktopFont": desktopFont,
            "fontFamily": fontFamily,
            "horizontal": horizontal,
            "wordPop": wordPop,
            "duration": music.songDuration.isFinite ? music.songDuration : 0,
        ]
        if changed {
            if rich.count == lyrics.count && !rich.isEmpty {
                payload["lines"] = rich.map { line -> [String: Any] in
                    var dict: [String: Any] = ["time": line.time, "text": line.text]
                    if let endTime = line.endTime, endTime.isFinite { dict["endTime"] = endTime }
                    if let translation = line.translation, !translation.isEmpty { dict["translation"] = translation }
                    if !line.words.isEmpty {
                        dict["words"] = line.words.map { [
                            "text": $0.text,
                            "startTime": $0.startTime,
                            "endTime": $0.endTime,
                        ] }
                    }
                    return dict
                }
            } else {
                payload["lines"] = lyrics.map { ["time": $0.time, "text": $0.text] }
            }
        }

        inFlight = true
        pendingSync = false
        pendingForce = false
        let sentTrackKey = trackKey
        let sentLines = changed
        let sentEpoch = syncEpoch
        let sentOwner = activeOwnerID
        self.selectedSourceID = music.selectedSourceID
        web.callAsyncJavaScript("window.updateFolia(snapshot)", arguments: ["snapshot": payload],
                                in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            self.inFlight = false
            if case .success = result, sentEpoch == self.syncEpoch {
                self.lastKey = key
                self.lastRawElapsed = rawElapsed
                self.lastTimestampDate = timestampDate
                self.lastPlaying = playing
                self.lastRate = rate
                self.lastReduced = payload["reduced"] as? Bool
                self.lastAlbumInk = albumInk
                self.lastAccentInk = accentInk
                self.lastStrongContrast = sentContrast
                self.lastLightSurface = sentLightSurface
                if sentLines { self.renderedTrackKey = sentTrackKey }
                if self.hasRenderedOnce, let web = self.webView, web.window != nil, web.bounds.width >= 40, web.bounds.height >= 12 {
                    self.emitRenderStatus(true, ownerID: sentOwner)
                }
            }
            if self.pendingSync {
                let nextForce = self.pendingForce
                self.pendingSync = false
                self.pendingForce = false
                self.sync(force: nextForce)
            }
        }
    }
}

@MainActor
private struct DesktopUnclippedModifier: ViewModifier {
    let unclipped: Bool
    func body(content: Content) -> some View {
        if unclipped { content }
        else { content.clipped() }
    }
}

@MainActor
private struct FoliaLyricsRail: NSViewRepresentable {
    let file: URL
    let host: FoliaWebViewHost
    let music: MusicManager
    let reduceMotion: Bool
    let lineCount: Int
    let strongContrast: Bool
    let lightSurface: Bool
    let syncTrigger: String
    let reportRender: (Bool) -> Void

    final class Coordinator {
        let ownerID = UUID()
        var host: FoliaWebViewHost?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class ContainerView: NSView {
        var onLayoutChange: ((CGSize) -> Void)?
        private var lastReportedSize: CGSize = .zero

        override func layout() {
            super.layout()
            for subview in subviews {
                subview.frame = bounds
            }
            if bounds.size != lastReportedSize {
                lastReportedSize = bounds.size
                onLayoutChange?(bounds.size)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, bounds.width >= 40, bounds.height >= 12 {
                onLayoutChange?(bounds.size)
            }
        }
    }

    func makeNSView(context: Context) -> ContainerView {
        let ownerID = context.coordinator.ownerID
        context.coordinator.host = host
        let container = ContainerView(frame: .zero)
        container.onLayoutChange = { [weak host] size in
            host?.handleContainerLayout(owner: ownerID, size: size)
        }
        _ = host.attach(owner: ownerID, container: container, file: file)
        host.update(owner: ownerID, lineCount: lineCount, reduced: reduceMotion, strongContrast: strongContrast, lightSurface: lightSurface, reportRender: reportRender)
        host.forceSyncOnAttach()
        return container
    }

    func updateNSView(_ container: ContainerView, context: Context) {
        let ownerID = context.coordinator.ownerID
        context.coordinator.host = host
        container.onLayoutChange = { [weak host] size in
            host?.handleContainerLayout(owner: ownerID, size: size)
        }
        _ = host.attach(owner: ownerID, container: container, file: file)
        _ = syncTrigger
        host.update(owner: ownerID, lineCount: lineCount, reduced: reduceMotion, strongContrast: strongContrast, lightSurface: lightSurface, reportRender: reportRender)
    }

    static func dismantleNSView(_ container: ContainerView, coordinator: Coordinator) {
        container.onLayoutChange = nil
        coordinator.host?.detach(owner: coordinator.ownerID, container: container)
    }
}

struct MusicSliderView: View {
    @HarborAccent private var harborAccent
    @Default(.sliderColor) private var sliderColor
    let duration: Double
    var color: NSColor
    @Binding var dragging: Bool
    let timestampDate: Date
    let elapsedTime: Double
    let playbackRate: Double
    let isPlaying: Bool
    let repeatOne: Bool
    var onValueChange: (Double) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var scrubValue: Double = 0
    @State private var lastDragged: Date = .distantPast
    @State private var hoverTime: Double?

    private var safeDuration: Double {
        duration.isFinite && duration > 0 ? duration : 0
    }

    private var resolvedSliderColor: Color {
        switch sliderColor {
        case .albumArt:
            if colorScheme == .dark {
                return Color(nsColor: color).ensureMinimumBrightness(factor: 0.86)
            } else {
                let rgb = color.usingColorSpace(.sRGB) ?? color
                var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
                rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                if s < 0.16 {
                    return Color.black.opacity(0.70)
                }
                return Color(nsColor: NSColor(hue: h, saturation: min(1.0, max(s, 0.45)), brightness: min(b, 0.52), alpha: 1.0))
            }
        case .accent:
            return harborAccent
        case .white:
            return colorScheme == .dark ? .white : Color.black.opacity(0.72)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !isPlaying || dragging)) { timeline in
            let currentValue = displayedValue(at: timeline.date)
            HStack(spacing: 9) {
                timeLabel(dragging ? currentValue : hoverTime ?? currentValue)
                    .allowsHitTesting(false)
                CustomSlider(
                    value: Binding(
                        get: { currentValue },
                        set: { scrubValue = $0 }
                    ),
                    range: 0...safeDuration,
                    color: resolvedSliderColor,
                    dragging: $dragging,
                    lastDragged: $lastDragged,
                    effectiveHeight: 16,
                    baseTrackHeight: 5.5,
                    accessibilityName: "播放进度",
                    accessibilityText: timeString(from: currentValue),
                    onValueChange: onValueChange,
                    onPreviewChange: { hoverTime = $0 }
                )
                .frame(minWidth: 24, maxWidth: .infinity)
                timeLabel(safeDuration)
                    .allowsHitTesting(false)
            }
        }
        .task(id: lastDragged) {
            guard lastDragged != .distantPast else { return }
            try? await Task.sleep(for: .seconds(MusicScrubPosition.confirmationWindow + 0.02))
            guard !Task.isCancelled else { return }
            if !dragging { lastDragged = .distantPast }
        }
    }

    private func displayedValue(at date: Date) -> Double {
        if dragging { return min(max(scrubValue, 0), safeDuration) }
        if !MusicScrubPosition.shouldFollowPlayback(
            target: scrubValue,
            observedPosition: elapsedTime,
            anchor: timestampDate,
            committedAt: lastDragged,
            now: date
        ) {
            return min(max(scrubValue, 0), safeDuration)
        }
        let estimated = PlaybackPositionClock.position(
            elapsed: elapsedTime,
            anchor: timestampDate,
            rate: playbackRate,
            playing: isPlaying,
            duration: safeDuration,
            repeatOne: repeatOne,
            now: date
        )
        guard estimated.isFinite else { return 0 }
        return min(max(estimated, 0), safeDuration)
    }

    private func timeLabel(_ seconds: Double) -> some View {
        let isLight = colorScheme == .light
        return Text(timeString(from: seconds)).notchReadableText()
            .foregroundStyle(isLight ? Color.black.opacity(0.80) : Color.primary.opacity(0.86))
            .harborFont(10, weight: isLight ? .regular : .semibold).monospacedDigit()
            .contentTransition(.numericText())
            .lineLimit(1)
            .fixedSize()
            .accessibilityHidden(true)
    }

    func timeString(from seconds: Double) -> String {
        let wholeSeconds = seconds.isFinite ? (Int(exactly: max(0, seconds).rounded(.down)) ?? 0) : 0
        let totalMinutes = wholeSeconds / 60
        let remainingSeconds = wholeSeconds % 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        } else {
            return String(format: "%d:%02d", minutes, remainingSeconds)
        }
    }
}

struct CustomSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var color: Color = .primary
    @Binding var dragging: Bool
    @Binding var lastDragged: Date
    var effectiveHeight: CGFloat = 10
    var baseTrackHeight: CGFloat = 3.5
    var accessibilityName = "进度"
    var accessibilityText: String?
    var onValueChange: ((Double) -> Void)?
    var onDragChange: ((Double) -> Void)?
    var onPreviewChange: ((Double?) -> Void)?
    var onDragCancelled: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    @State private var hoverFraction: CGFloat?
    @GestureState private var trackingDrag = false
    private var span: Double { range.upperBound - range.lowerBound }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let progress = value.isFinite && span.isFinite && span > 0
                ? min(1, max(0, (value - range.lowerBound) / span)) : 0
            let engaging = dragging || hovering
            let trackHeight = baseTrackHeight + (engaging ? 2 : 0)
            let marker = max(9, baseTrackHeight + 5)
            let fill = width * progress
            let isDark = colorScheme == .dark

            ZStack(alignment: .leading) {
                Capsule().fill(isDark ? .white.opacity(engaging ? 0.22 : 0.14) : .black.opacity(engaging ? 0.18 : 0.12))
                    .overlay { Capsule().strokeBorder(isDark ? .white.opacity(engaging ? 0.18 : 0.08) : .black.opacity(engaging ? 0.12 : 0.07), lineWidth: 0.5) }
                    .frame(height: trackHeight)
                Capsule().fill(
                    LinearGradient(
                        colors: [color.opacity(engaging ? 0.85 : 0.78), color.opacity(engaging ? 1.0 : 0.92)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                    .shadow(color: color.opacity(engaging ? 0.55 : 0.25), radius: engaging ? 5 : 2)
                    .frame(width: fill, height: trackHeight)
                if let hoverFraction, !dragging, onPreviewChange != nil {
                    Capsule().fill(isDark ? .white.opacity(0.75) : .black.opacity(0.55))
                        .frame(width: 1.5, height: 9)
                        .offset(x: min(max(width - 1.5, 0), width * hoverFraction))
                        .allowsHitTesting(false)
                }
                Circle().fill(.white)
                    .overlay { Circle().strokeBorder(color.opacity(0.65), lineWidth: 1.2) }
                    .shadow(color: color.opacity(0.55), radius: 4, y: 1)
                    .frame(width: marker, height: marker)
                    .scaleEffect(dragging ? 1.15 : (engaging ? 1.0 : 0.65))
                    .offset(x: min(max(width - marker, 0), max(0, fill - marker / 2)))
                    .opacity(engaging ? 1 : 0)
            }
            .frame(maxWidth: .infinity)
            .frame(height: effectiveHeight)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hovering = true
                    if let onPreviewChange, let position = position(point.x, width: width) {
                        hoverFraction = (position - range.lowerBound) / span
                        onPreviewChange(position)
                    }
                case .ended:
                    hovering = false
                    hoverFraction = nil
                    onPreviewChange?(nil)
                }
            }
            .highPriorityGesture(
                SpatialTapGesture().exclusively(before:
                    DragGesture(minimumDistance: 3)
                        .updating($trackingDrag) { _, tracking, _ in tracking = true }
                        .onChanged { gesture in
                            guard let target = position(gesture.location.x, width: width) else { return }
                            dragging = true
                            value = target
                            onDragChange?(target)
                        }
                )
                .onEnded { gesture in
                    let x: CGFloat
                    switch gesture {
                    case .first(let click): x = click.location.x
                    case .second(let drag): x = drag.location.x
                    }
                    defer { dragging = false }
                    guard let target = position(x, width: width) else { return }
                    commit(target)
                }
            )
            .onChange(of: trackingDrag) { _, tracking in
                if !tracking && dragging {
                    lastDragged = .distantPast
                    dragging = false
                    onDragCancelled?()
                }
            }
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: engaging)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(accessibilityText ?? (span > 0 ? ((value - range.lowerBound) / span).formatted(.percent.precision(.fractionLength(0))) : ""))
        .accessibilityAdjustableAction { direction in
            guard span.isFinite, span > 0 else { return }
            let step = span >= 10 ? min(5, span * 0.08) : span * 0.05
            let target: Double
            switch direction {
            case .increment: target = min(range.upperBound, value + step)
            case .decrement: target = max(range.lowerBound, value - step)
            @unknown default: return
            }
            commit(target)
        }
    }

    private func commit(_ target: Double) {
        value = target
        lastDragged = Date()
        onValueChange?(target)
    }

    private func position(_ x: CGFloat, width: CGFloat) -> Double? {
        MusicScrubPosition.at(x: x, width: width, range: range)
    }
}
