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
              model.shelfFileDropFrame(preparesExpansion: Defaults[.expandedDragDetection])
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
            self?.refreshMouseRouting()
        }
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.observeOutsideCompactAlertClick(event)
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
            scheduleNotchDetachIfEligible()
        case .leftMouseDragged:
            if let start = notchDetachStartPoint,
               let model = shelfViewModel,
               Defaults[.harborPresentationMode] == .notch,
               panelTextInput == nil,
               !model.windowDropTargeting {
                let cur = NSEvent.mouseLocation
                let dx = cur.x - start.x
                let dy = start.y - cur.y // 向下拖拽距离
                let dist = hypot(dx, dy)
                if model.notchState == .open {
                    // 展开刘海时：顶部区域轻拖超过 14pt 即刻丝滑脱离转为悬浮窗模式
                    if dist > 14 && (dy > 6 || abs(dx) > 16) {
                        triggerNotchDetach(at: cur)
                        return
                    }
                } else if dy > 14 || dist > 18 {
                    // 收起态刘海：向下轻拉即可立刻脱离为悬浮窗，无需用力猛拖
                    triggerNotchDetach(at: cur)
                    return
                } else if dist > 8 {
                    notchDetachTask?.cancel()
                    notchDetachTask = nil
                }
            }
        case .leftMouseUp:
            cancelNotchDetach()
        case .rightMouseDown, .otherMouseDown:
            pressedInPanel = true
            cancelNotchDetach()
        default: break
        }
        super.sendEvent(event)
        refreshMouseRouting()
    }

    private func triggerNotchDetach(at cursor: NSPoint) {
        cancelNotchDetach()
        pressedInPanel = false
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        HarborFloatingDockController.shared.beginDragFromNotch(at: cursor)
        Defaults[.harborPresentationMode] = .floatingDock
    }

    private func scheduleNotchDetachIfEligible() {
        cancelNotchDetach()
        guard Defaults[.harborPresentationMode] == .notch,
              panelTextInput == nil,
              let model = shelfViewModel,
              !model.systemIslandPresentationActive,
              !model.compactAlertPresented else { return }
        let pt = NSEvent.mouseLocation
        let eligible: Bool = {
            if model.notchState == .closed {
                return model.acceptsWindowPointer(at: pt)
            }
            if let screen = self.screen ?? NSScreen.main {
                // 扩大展开刘海顶部的可拖拽抓手高度，方便直接顺手拖出
                return pt.y >= screen.frame.maxY - max(model.expandedHeaderSize.height + 36, 72)
            }
            return false
        }()
        guard eligible else { return }
        notchDetachStartPoint = pt
        // 仅在收起态保留原地长按 380ms 脱出；展开态则通过自然拖拽触发，避免长按顶部按钮误触
        if model.notchState == .closed {
            notchDetachTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled, let self else { return }
                guard (NSEvent.pressedMouseButtons & 1) != 0,
                      Defaults[.harborPresentationMode] == .notch,
                      self.panelTextInput == nil else {
                    self.cancelNotchDetach()
                    return
                }
                self.triggerNotchDetach(at: NSEvent.mouseLocation)
            }
        }
    }

    private func cancelNotchDetach() {
        notchDetachTask?.cancel()
        notchDetachTask = nil
        notchDetachStartPoint = nil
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
        switch Defaults[.notchGlassPreset] {
        case .pureBlack, .obsidian, .siriFade:
            appearance = NSAppearance(named: .darkAqua)
            return
        case .clearFlow, .borderless:
            break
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
                Task { @MainActor [weak self] in
                    self?.applyGlobalAppearance()
                }
            }
            .store(in: &observers)

        Defaults.publisher(.notchGlassPreset)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyGlobalAppearance()
                }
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
