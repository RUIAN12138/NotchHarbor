//
//  BoringNotchSkyLightWindow.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-20.
//

import Cocoa
import SkyLightWindow
import Defaults
import Combine
import SwiftUI

extension SkyLightOperator {
    func undelegateWindow(_ window: NSWindow) {
        typealias F_SLSRemoveWindowsFromSpaces = @convention(c) (Int32, CFArray, CFArray) -> Int32
        
        let handler = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW)
        guard let SLSRemoveWindowsFromSpaces = unsafeBitCast(
            dlsym(handler, "SLSRemoveWindowsFromSpaces"),
            to: F_SLSRemoveWindowsFromSpaces?.self
        ) else {
            return
        }
        
        // Remove the window from the SkyLight space
        _ = SLSRemoveWindowsFromSpaces(
            connection,
            [window.windowNumber] as CFArray,
            [space] as CFArray
        )
    }
}

/// Hosting view that accepts the first click even while the panel is not key.
final class NotchHostingView<Content: View>: NSHostingView<Content> {
    weak var notchViewModel: BoringViewModel?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // AppKit passes the point in the superview's coordinates. Using the
        // hosting view's flipped coordinates can move a top click below the panel.
        let windowPoint = superview?.convert(point, to: nil) ?? point
        guard let model = notchViewModel, let window,
              model.acceptsWindowPointer(at: window.convertPoint(toScreen: windowPoint)) else { return nil }
        if let hit = super.hitTest(point) { return hit }
        return model.notchState == .open ? self : nil
    }
}

class BoringNotchSkyLightWindow: NSPanel, NSWindowDelegate {
    var keepsPhysicalNotchAnchor = false
    private var isSkyLightEnabled: Bool = false
    private var pendingDragClearTask: Task<Void, Never>?
    private var globalPointerMonitor: Any?
    private var localPointerMonitor: Any?
    private var pointerState: AnyCancellable?
    private var pressedInPanel = false
    private weak var panelTextInput: NSTextField?
    private var editsShelfName = false
    weak var shelfViewModel: BoringViewModel?
    private var notchDetachTask: Task<Void, Never>?
    private var notchDetachStartPoint: NSPoint?
    private var notchDetachBaseOrigin: NSPoint?

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // The built-in notch straddles the menu bar's safe area, even when
        // this panel is layered below the system island.
        if keepsPhysicalNotchAnchor { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    func setExternalFileDragActive(_ active: Bool) {
        // A new drag supersedes any pending deferred clear.
        pendingDragClearTask?.cancel()
        pendingDragClearTask = nil

        guard !active else {
            if let model = shelfViewModel, !model.externalFileDragActive,
               Defaults[.boringShelf], !ShelfSelectionModel.shared.isDragging {
                model.externalFileDragActive = true
            }
            refreshMouseRouting()
            return
        }

        // Only a release over the shelf can be followed by its drop callback.
        // Release desktop drops immediately so Finder owns the rest of the drag.
        guard let model = shelfViewModel, model.externalFileDragActive,
              model.shelfFileDropFrame()
                .contains(NSEvent.mouseLocation) else {
            clearExternalFileDragActiveImmediately()
            return
        }
        pendingDragClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.clearExternalFileDragActiveImmediately()
        }
    }

    private func clearExternalFileDragActiveImmediately() {
        pendingDragClearTask?.cancel()
        pendingDragClearTask = nil
        if let model = shelfViewModel {
            if model.windowDropTargeting { model.windowDropTargeting = false }
            if model.externalFileDragActive { model.externalFileDragActive = false }
        }
        refreshMouseRouting()
    }

    // Window-level fallback for Finder files when no SwiftUI child claims the drag.
    func enableShelfFileDrops(for viewModel: BoringViewModel) {
        shelfViewModel = viewModel
        delegate = self
        registerForDraggedTypes(ShelfFileDrag.types)
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                            .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                            .leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            self?.observeOutsideCompactAlertClick(event)
            self?.handleNotchDetachPointerEvent(event)
            self?.refreshMouseRouting()
        }
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.observeOutsideCompactAlertClick(event)
            self?.handleNotchDetachPointerEvent(event)
            self?.refreshMouseRouting()
            return event
        }
        pointerState = viewModel.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refreshMouseRouting()
        }
        refreshMouseRouting()
    }

    private func observeOutsideCompactAlertClick(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard let model = shelfViewModel, model.compactAlertPresented,
                  !model.acceptsWindowPointer(at: NSEvent.mouseLocation) else { return }
            model.outsideCompactAlertClick.send()
        default:
            break
        }
    }

    deinit {
        notchDetachTask?.cancel()
        if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressedInPanel = true
            handleNotchDetachPointerEvent(event)
        case .leftMouseDragged:
            if handleNotchDetachPointerEvent(event) { return }
        case .leftMouseUp:
            handleNotchDetachPointerEvent(event)
        case .rightMouseDown, .otherMouseDown:
            pressedInPanel = true
            cancelNotchDetach(restorePosition: true)
        default: break
        }
        super.sendEvent(event)
        refreshMouseRouting()
    }

    @discardableResult
    private func handleNotchDetachPointerEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            if notchDetachStartPoint == nil {
                scheduleNotchDetachIfEligible()
            }
            return false
        case .leftMouseDragged:
            guard let start = notchDetachStartPoint,
                  let model = shelfViewModel,
                  Defaults[.harborPresentationMode] == .notch,
                  panelTextInput == nil,
                  !model.windowDropTargeting else { return false }
            let cur = NSEvent.mouseLocation
            let dx = cur.x - start.x
            let dy = start.y - cur.y
            let dist = hypot(dx, dy)
            if dist > 10 {
                notchDetachTask?.cancel()
                notchDetachTask = nil
            }
            // 水滴拉扯弹性反馈：下拉 3pt~16pt 之间随鼠标柔和拉伸，超过阈值后立刻断离变成悬浮水滴
            if dy >= 16 || dist >= 22 {
                triggerNotchDetach(at: cur)
                return true
            } else if dy > 3, let base = notchDetachBaseOrigin {
                let pullY = min(11.0, (dy - 3.0) * 0.45)
                let pullX = max(-8.0, min(8.0, dx * 0.22))
                setFrameOrigin(NSPoint(x: base.x + pullX, y: base.y - pullY))
            }
            return true
        case .leftMouseUp:
            if notchDetachStartPoint != nil {
                cancelNotchDetach(restorePosition: true)
            }
            return false
        default:
            return false
        }
    }

    private func triggerNotchDetach(at cursor: NSPoint) {
        let base = notchDetachBaseOrigin
        cancelNotchDetach(restorePosition: false)
        if let base, frame.origin != base {
            setFrameOrigin(base)
        }
        pressedInPanel = false
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        // 解耦拖拽：仅唤起轻量纯 AppKit 水滴代理跟手，待用户放下水滴后再切换至侧边栏模式，彻底消除拖出瞬间卡顿
        HarborFloatingDockController.shared.beginDragFromNotch(at: cursor)
    }

    private func scheduleNotchDetachIfEligible() {
        cancelNotchDetach(restorePosition: false)
        guard Defaults[.harborPresentationMode] == .notch,
              panelTextInput == nil,
              let model = shelfViewModel,
              !model.compactAlertPresented else { return }
        let pt = NSEvent.mouseLocation
        let activeScreen = self.screen ?? NSScreen.screens.first(where: { $0.frame.contains(pt) }) ?? NSScreen.main
        let eligible: Bool = {
            if model.notchState == .closed {
                if model.acceptsWindowPointer(at: pt) { return true }
                if let activeScreen {
                    let halfW = max(120, model.closedNotchSize.width * 0.65)
                    let topBand = max(44, model.closedNotchSize.height + 12)
                    return abs(pt.x - activeScreen.frame.midX) <= halfW && pt.y >= activeScreen.frame.maxY - topBand
                }
                return false
            }
            if let activeScreen {
                let inHorizontal = pt.x >= frame.minX - 8 && pt.x <= frame.maxX + 8
                return inHorizontal && pt.y >= activeScreen.frame.maxY - max(model.expandedHeaderSize.height + 44, 82)
            }
            return false
        }()
        guard eligible else { return }
        notchDetachStartPoint = pt
        notchDetachBaseOrigin = frame.origin
        // 收起态与展开态顶部均支持原地长按 320ms 像水滴般脱离并跟随鼠标拖动
        notchDetachTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, let self else { return }
            let cur = NSEvent.mouseLocation
            guard (NSEvent.pressedMouseButtons & 1) != 0,
                  Defaults[.harborPresentationMode] == .notch,
                  self.panelTextInput == nil,
                  let start = self.notchDetachStartPoint,
                  hypot(cur.x - start.x, cur.y - start.y) <= 14 else {
                return
            }
            self.triggerNotchDetach(at: cur)
        }
    }

    private func cancelNotchDetach(restorePosition: Bool) {
        notchDetachTask?.cancel()
        notchDetachTask = nil
        notchDetachStartPoint = nil
        if restorePosition, let base = notchDetachBaseOrigin, frame.origin != base {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                animator().setFrameOrigin(base)
            }
        }
        notchDetachBaseOrigin = nil
    }

    func refreshMouseRouting() {
        guard let model = shelfViewModel else { return }
        if let input = panelTextInput, model.notchState != .open || model.systemIslandPresentationActive {
            endPanelTextEditing(input)
        }
        if NSEvent.pressedMouseButtons == 0 { pressedInPanel = false }
        let pressed = pressedInPanel && model.notchState == .open && !model.systemIslandPresentationActive
        if model.isPanelPointerPressed != pressed { model.isPanelPointerPressed = pressed }
        let point = NSEvent.mouseLocation
        let islandHover = model.acceptsIslandHover(at: point)
        if model.pointerWithinIslandHoverTrigger != islandHover { model.pointerWithinIslandHoverTrigger = islandHover }
        let inside = model.acceptsWindowPointer(at: point)
        if model.pointerWithinHitRegion != inside { model.pointerWithinHitRegion = inside }
        let shouldReceive = !model.systemIslandPresentationActive && (pressedInPanel || inside)
        if ignoresMouseEvents == shouldReceive { ignoresMouseEvents = !shouldReceive }
    }

    @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = draggingUpdated(sender)
        if !operation.isEmpty { setExternalFileDragActive(true) }
        return operation
    }

    @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let vm = shelfViewModel else { return [] }
        let operation = shelfFileDropOperation(sender, viewModel: vm)
        let accepted = !operation.isEmpty
        if vm.windowDropTargeting != accepted { vm.windowDropTargeting = accepted }
        return operation
    }

    @objc func draggingExited(_ sender: NSDraggingInfo?) {
        if shelfViewModel?.windowDropTargeting == true { shelfViewModel?.windowDropTargeting = false }
    }

    @objc func draggingEnded(_ sender: NSDraggingInfo) {
        clearExternalFileDragActiveImmediately()
    }

    @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let vm = shelfViewModel else { return false }
        defer { clearExternalFileDragActiveImmediately() }
        guard !shelfFileDropOperation(sender, viewModel: vm).isEmpty else { return false }
        let urls = ShelfFileDrag.fileURLs(from: sender.draggingPasteboard)
        let items = urls.compactMap { url -> ShelfItem? in
            guard let bookmark = try? Bookmark(url: url) else { return nil }
            return ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: false)
        }
        guard !items.isEmpty else { return false }
        vm.dropEvent = true
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        ShelfStateViewModel.shared.add(items)
        return true
    }

    @objc func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let vm = shelfViewModel else { return false }
        return !shelfFileDropOperation(sender, viewModel: vm).isEmpty
    }

    private func shelfFileDropOperation(_ sender: NSDraggingInfo, viewModel vm: BoringViewModel) -> NSDragOperation {
        guard Defaults[.boringShelf], !ShelfSelectionModel.shared.isDragging,
              ShelfFileDrag.containsFiles(sender.draggingPasteboard),
              vm.shelfFileDropFrame()
                .contains(convertPoint(toScreen: sender.draggingLocation)) else { return [] }
        return [.copy, .link, .generic].first { sender.draggingSourceOperationMask.contains($0) } ?? []
    }

    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )
        
        configureWindow()
        setupObservers()
    }
    
    private func configureWindow() {
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        worksWhenModal = true
        hidesOnDeactivate = false
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        applyGlobalAppearance()
        isMovable = false
        ignoresMouseEvents = true
        level = .mainMenu + 3
        hasShadow = false
        isReleasedWhenClosed = false
        
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        
        // Apply initial sharing type setting
        updateSharingType()
    }

    func applyGlobalAppearance() {
        let preset = Defaults[.notchGlassPreset]
        let forcesDark = !Defaults[.siriGlassEnabled]
            || preset == .pureBlack
            || (Defaults[.notchGlassUserCustomized]
                && (preset == .siriFade || (Defaults[.notchTopDarkness] >= 0.55 && Defaults[.notchBlackCoverage] >= 0.28)))
        if forcesDark {
            appearance = NSAppearance(named: .darkAqua)
            return
        }
        switch Defaults[.appAppearance] {
        case .dark: appearance = NSAppearance(named: .darkAqua)
        case .light: appearance = NSAppearance(named: .aqua)
        case .system: appearance = nil
        }
    }
    
    private func setupObservers() {
        // Listen for changes to the hideFromScreenRecording setting
        Defaults.publisher(.hideFromScreenRecording)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateSharingType()
                }
            }
            .store(in: &observers)

        Defaults.publisher(.appAppearance)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
        Defaults.publisher(.notchGlassPreset)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
        Defaults.publisher(.notchGlassUserCustomized)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
        Defaults.publisher(.siriGlassEnabled)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
        Defaults.publisher(.notchTopDarkness)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
        Defaults.publisher(.notchBlackCoverage)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyGlobalAppearance() }
            }
            .store(in: &observers)
    }
    
    private func updateSharingType() {
        if Defaults[.hideFromScreenRecording] {
            sharingType = .none
        } else {
            sharingType = .readWrite
        }
    }
    
    func enableSkyLight() {
        if let input = panelTextInput { endPanelTextEditing(input) }
        if !isSkyLightEnabled {
            SkyLightOperator.shared.delegateWindow(self)
            isSkyLightEnabled = true
        }
    }
    
    func disableSkyLight() {
        if isSkyLightEnabled {
            SkyLightOperator.shared.undelegateWindow(self)
            isSkyLightEnabled = false
        }
    }
    
    private var observers: Set<AnyCancellable> = []
    
    func beginAgentReplyEditing(_ input: NSTextField) -> Bool {
        beginPanelTextEditing(input, shelfName: false)
    }

    func endAgentReplyEditing(_ input: NSTextField) {
        endPanelTextEditing(input)
    }

    func beginShelfRenameEditing(_ input: NSTextField) -> Bool {
        beginPanelTextEditing(input, shelfName: true)
    }

    private func beginPanelTextEditing(_ input: NSTextField, shelfName: Bool) -> Bool {
        guard shelfViewModel?.notchState == .open, !isSkyLightEnabled,
              shelfViewModel?.systemIslandPresentationActive != true else { return false }
        if let previous = panelTextInput, previous !== input { endPanelTextEditing(previous) }
        panelTextInput = input
        editsShelfName = shelfName
        if !isKeyWindow {
            makeKey()
            // Only explicit input requests reach this fallback. The notch can
            // be visible above another app without receiving keyboard events.
            if !isKeyWindow {
                NSApp.activate()
                makeKeyAndOrderFront(nil)
            }
        }
        guard isKeyWindow, (input.currentEditor().map { $0 === firstResponder } ?? false) || makeFirstResponder(input) else {
            endPanelTextEditing(input)
            return false
        }
        if shelfName {
            shelfViewModel?.isShelfRenameEditing = true
        } else {
            shelfViewModel?.isAgentReplyEditing = true
        }
        return true
    }

    func endPanelTextEditing(_ input: NSTextField) {
        guard panelTextInput === input else { return }
        clearPanelTextEditing()
        if isKeyWindow { resignKey() }
    }

    private func clearPanelTextEditing() {
        let input = panelTextInput
        panelTextInput = nil
        if let editor = input?.currentEditor(), firstResponder === editor {
            makeFirstResponder(nil)
        }
        if editsShelfName {
            shelfViewModel?.isShelfRenameEditing = false
        } else {
            shelfViewModel?.isAgentReplyEditing = false
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        clearPanelTextEditing()
    }

    /// 始终向 AppKit / SwiftUI 报告活跃外观（实测仅覆写 `_hasKeyAppearance` 时 `appearsActive` 仍为 false），
    /// 确保非激活或置顶失焦时液态玻璃不会降级为不透明灰底，同时不影响真实的 `isKeyWindow` 输入焦点路由。
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc var _hasKeyAppearance: Bool { true }
    @objc var _hasActiveAppearance: Bool { true }
    @objc var _hasMainAppearance: Bool { true }
    @objc var _hasActiveControls: Bool { true }
    @objc var _hasActiveAppearanceIgnoringKeyFocus: Bool { true }

    override var canBecomeKey: Bool {
        // 仅在主动输入文字时才获取 key 焦点，防止点击置顶/按钮抢占其他应用输入焦点
        panelTextInput != nil && shelfViewModel?.notchState == .open && !isSkyLightEnabled
            && shelfViewModel?.systemIslandPresentationActive != true
    }
    override var canBecomeMain: Bool { false }
}
