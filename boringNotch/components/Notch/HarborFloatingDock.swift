import AppKit
import Combine
import Defaults
import SwiftUI

// MARK: - 边缘吸附浮窗四态可见性 & 状态模型（贴边 → 图标栏 → 悬停简略信息条 → 点击展开完整窗口）

enum HarborFloatingDockPhase: Equatable {
    case tucked     // 贴边隐藏：仅露出一枚 9pt 极简微光边条
    case rail       // 收起态：半透明黑白极简多页图标栏
    case preview    // 悬停态：图标旁滑出简略信息胶囊条，不直接展开完整窗口
    case expanded   // 展开态：点击图标/预览条后，展开与内容尺寸严丝合缝的完整功能窗口
}

enum HarborNotchDragStage: Equatable {
    case inactive
    case approaching(progress: Double)
    case primed

    var progress: Double {
        switch self {
        case .inactive: return 0
        case .approaching(let progress): return progress
        case .primed: return 1
        }
    }

    var isPrimed: Bool { self == .primed }
}

private struct HarborFloatingDockAnchors: Equatable {
    var rail: CGRect = .zero
    var icons: [NotchPage: CGRect] = [:]
}

private struct HarborFloatingDockAnchorsPreferenceKey: PreferenceKey {
    static let defaultValue = HarborFloatingDockAnchors()

    static func reduce(value: inout HarborFloatingDockAnchors, nextValue: () -> HarborFloatingDockAnchors) {
        let next = nextValue()
        if next.rail != .zero { value.rail = next.rail }
        value.icons.merge(next.icons) { _, new in new }
    }
}

private enum HarborFloatingDockCoordinateSpace {
    static let name = "HarborFloatingDockRoot"
}

private enum HarborDockGeometry {
    static func clampedCenter(_ desired: CGFloat, length: CGFloat, visible: CGRect, vertical: Bool) -> CGFloat {
        let lower = (vertical ? visible.minY : visible.minX) + length / 2 + 4
        let upper = max(lower, (vertical ? visible.maxY : visible.maxX) - length / 2 - 4)
        return min(upper, max(lower, desired))
    }
}

private enum HarborNotchIconConvergence {
    static func offset(index: Int, count: Int, progress: Double, reduceMotion: Bool) -> CGSize {
        let convergence = CGFloat(reduceMotion ? 1 : progress)
        let center = Double(count - 1) / 2
        let spread = CGFloat(Double(index) - center) * 27
        return CGSize(width: spread * (1 - convergence), height: 15 * (1 - convergence))
    }
}

@MainActor
final class HarborFloatingDockState: ObservableObject {
    @Published var phase: HarborFloatingDockPhase = Defaults[.floatingDockAutoHide] ? .tucked : .rail
    @Published var isPinned: Bool = false
    @Published var isDraggingDock: Bool = false
    @Published var activePage: NotchPage = .agent
    @Published var edge: HarborFloatingDockEdge = Defaults[.floatingDockEdge]
    @Published var dynamicAgentHeight: CGFloat = 0
    @Published var hoveredPage: NotchPage? = nil
    @Published var weatherRefreshRevision: Int = 0
    @Published var clipboardJustCopied: Bool = false
    @Published fileprivate var anchors = HarborFloatingDockAnchors()
    @Published var notchDragStage: HarborNotchDragStage = .inactive
    @Published var isExternalFileDragging: Bool = false

    var isExpanded: Bool { phase == .expanded }
    var isPreviewing: Bool { phase == .preview && hoveredPage != nil }
}

// MARK: - 原生 AppKit 级事件拖拽浮窗 NSPanel（跟手拖拽 + 文件拖入 + 透明区鼠标穿透）

private final class HarborFloatingDockPanel: NSPanel, NSWindowDelegate, NSDraggingDestination {
    weak var controller: HarborFloatingDockController?

    /// 置顶且点击其他应用时依然保持活跃液态玻璃光学折射，不退化成不透明灰底
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc var _hasKeyAppearance: Bool { true }
    @objc var _hasActiveAppearance: Bool { true }
    @objc var _hasMainAppearance: Bool { true }
    @objc var _hasActiveControls: Bool { true }
    @objc var _hasActiveAppearanceIgnoringKeyFocus: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private var mouseDownScreen: NSPoint?
    private var panelStartOrigin: NSPoint = .zero
    private var didDrag: Bool = false

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let pt = NSEvent.mouseLocation
            if let controller, controller.isPointInDragZone(pt) {
                mouseDownScreen = pt
                panelStartOrigin = frame.origin
                didDrag = false
            } else {
                mouseDownScreen = nil
                didDrag = false
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if let down = mouseDownScreen, let controller {
                let cur = NSEvent.mouseLocation
                let dx = cur.x - down.x
                let dy = cur.y - down.y
                if didDrag || hypot(dx, dy) >= 4.0 {
                    didDrag = true
                    controller.updateDragPosition(origin: NSPoint(x: panelStartOrigin.x + dx, y: panelStartOrigin.y + dy))
                    return
                }
            }
            super.sendEvent(event)

        case .leftMouseUp:
            if didDrag, let controller {
                didDrag = false
                mouseDownScreen = nil
                controller.finishDragAndSnap()
                return
            }
            didDrag = false
            mouseDownScreen = nil
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }

    @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller else { return [] }
        return controller.handleExternalDragEntered(sender)
    }

    @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller else { return [] }
        return controller.handleExternalDragUpdated(sender)
    }

    @objc func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.handleExternalDragExited()
    }

    @objc func draggingEnded(_ sender: NSDraggingInfo) {
        controller?.handleExternalDragEnded()
    }

    @objc func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller else { return false }
        return !controller.handleExternalDragUpdated(sender).isEmpty
    }

    @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller else { return false }
        return controller.handleExternalDrop(sender)
    }
}

// MARK: - 边缘吸附浮窗控制器

@MainActor
final class HarborFloatingDockController: NSObject {
    static let shared = HarborFloatingDockController()

    let state = HarborFloatingDockState()
    let floatingVM = BoringViewModel()

    private var panel: HarborFloatingDockPanel?
    private var hostingController: NSHostingController<AnyView>?
    private var isStarted = false
    private var stopWorkID: UUID?

    private var hoverPreviewTask: Task<Void, Never>?
    private var hoverLeaveTask: Task<Void, Never>?
    private var autoTuckTask: Task<Void, Never>?
    private var clipboardBadgeTask: Task<Void, Never>?
    private var globalPointerMonitor: Any?
    private var localPointerMonitor: Any?
    private var fileDragUpGlobalMonitor: Any?
    private var fileDragUpLocalMonitor: Any?
    private var fileDragDownLocalMonitor: Any?
    private var clickOutsideMonitor: Any?
    private var keyDownMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var defaultsCancellables: Set<AnyCancellable> = []

    private let dragPasteboard = NSPasteboard(name: .drag)
    private var dragPasteboardChangeCountAtMouseDown: Int?
    private var externalFileDragActive: Bool = false
    private var dragStartSnapshot: (frame: CGRect, edge: HarborFloatingDockEdge)?
    private var notchPreviewPanel: NSPanel?
    private var pendingNotchMergeBloom: Bool = false

    func consumeNotchMergeFlag() -> Bool {
        let value = pendingNotchMergeBloom
        pendingNotchMergeBloom = false
        return value
    }
    private var notchPreviewHost: NSHostingController<AnyView>?
    private(set) var isDetachingFromNotch: Bool = false
    private var suppressNotchPreviewUntilMovedAway: Bool = false
    private var externalDragGlobalMonitor: Any?
    private var externalDragLocalMonitor: Any?

    // 布局基准常数：紧贴屏幕边缘 (edgeInset = 0)
    private let edgeInset: CGFloat = 0
    private let shadowMargin: CGFloat = 16
    private let railGap: CGFloat = 10
    private let tuckedThickness: CGFloat = 10
    private let tuckedLength: CGFloat = 78
    private let notchApproachDistance: CGFloat = 96
    private let notchCommitDistance: CGFloat = 40
    private let notchExitHysteresis: CGFloat = 16

    private override init() {
        super.init()
        floatingVM.usesSystemIslandTrigger = false
    }

    // MARK: - 启停生命周期（带平滑淡入/滑出切换动画）

    func start(animated: Bool = true) {
        stopWorkID = nil
        if isStarted, let panel {
            repositionPanel(animated: animated)
            if animated && panel.alphaValue < 0.98 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            } else {
                panel.alphaValue = 1
            }
            return
        }

        isStarted = true
        state.edge = Defaults[.floatingDockEdge]
        state.phase = Defaults[.floatingDockAutoHide] ? .tucked : .rail
        state.hoveredPage = nil
        state.notchDragStage = .inactive
        floatingVM.close(allowDuringGuide: true)

        ensurePanel()
        repositionPanel(animated: false)
        installMonitors()
        bindPreferences()

        if let panel {
            if animated {
                let targetFrame = panel.frame
                let entryOffset: NSPoint = switch state.edge {
                case .left: NSPoint(x: -52, y: 36)
                case .right: NSPoint(x: 52, y: 36)
                case .top: NSPoint(x: 0, y: 42)
                case .bottom: NSPoint(x: 0, y: -42)
                }
                panel.setFrameOrigin(NSPoint(x: targetFrame.origin.x + entryOffset.x, y: targetFrame.origin.y + entryOffset.y))
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.38
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().alphaValue = 1
                    panel.animator().setFrame(targetFrame, display: true)
                }
            } else {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            }
        }
    }

    func stop(animated: Bool = true, completion: (() -> Void)? = nil) {
        guard isStarted || panel != nil else {
            completion?()
            return
        }
        let mergingDroplet = pendingNotchMergeBloom
        if !mergingDroplet {
            hideNotchDropPreview()
        } else {
            notchPreviewPanel?.orderOut(nil)
        }
        dragStartSnapshot = nil
        cancelAllTimers()
        removeMonitors()
        defaultsCancellables.removeAll()

        guard let activePanel = panel else {
            finishTeardown()
            completion?()
            return
        }

        if animated {
            let workID = UUID()
            stopWorkID = workID
            if state.isExpanded || state.isPreviewing {
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.close()) {
                    state.phase = .rail
                    state.hoveredPage = nil
                    floatingVM.close(allowDuringGuide: true)
                }
            }
            let screen = activePanel.screen ?? targetScreen()
            let notch = physicalNotchRect(for: screen)
            let targetOrigin: NSPoint
            if mergingDroplet {
                // 水珠直接向上吸入物理刘海中心融化
                let railCenterInPanel = CGPoint(x: activePanel.frame.width / 2, y: activePanel.frame.height / 2)
                targetOrigin = NSPoint(
                    x: notch.midX - railCenterInPanel.x,
                    y: screen.frame.maxY - railCenterInPanel.y - notch.height * 0.4
                )
            } else {
                let notchPullX = (screen.frame.midX - activePanel.frame.midX) * 0.42
                let notchPullY = min(140, max(48, screen.frame.maxY - activePanel.frame.maxY + 48))
                targetOrigin = NSPoint(x: activePanel.frame.origin.x + notchPullX, y: activePanel.frame.origin.y + notchPullY)
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = mergingDroplet ? 0.20 : 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.0, 0.18, 1.0)
                activePanel.animator().alphaValue = 0
                activePanel.animator().setFrameOrigin(targetOrigin)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.stopWorkID == workID else { return }
                    self.stopWorkID = nil
                    self.finishTeardown()
                    completion?()
                }
            })
        } else {
            finishTeardown()
            completion?()
        }
    }

    private func finishTeardown() {
        isStarted = false
        panel?.orderOut(nil)
        panel?.contentViewController = nil
        panel = nil
        hostingController = nil
        notchPreviewPanel?.orderOut(nil)
        notchPreviewPanel?.contentViewController = nil
        notchPreviewPanel = nil
        notchPreviewHost = nil
        state.phase = .rail
        state.isPinned = false
        state.isDraggingDock = false
        state.notchDragStage = .inactive
        state.hoveredPage = nil
        floatingVM.close(allowDuringGuide: true)
    }

    // MARK: - 对外交互控制

    func toggle() {
        if !isStarted { start(animated: true) }
        if state.isExpanded {
            state.isPinned = false
            collapseToRail(force: true)
        } else {
            open(page: state.activePage, selectedActivityID: nil)
        }
    }

    func open(page: NotchPage, selectedActivityID: String? = nil) {
        if !isStarted { start(animated: true) }
        cancelAllTimers()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation()) {
            state.activePage = page
            state.hoveredPage = page
            page.activate(coordinator: BoringViewCoordinator.shared, activities: UnifiedActivities.shared)
            if page == .agent, let selectedActivityID, !selectedActivityID.isEmpty {
                floatingVM.selectedAgentID = selectedActivityID
                UnifiedActivities.shared.lastViewedAgentID = selectedActivityID
            } else if page != .agent {
                floatingVM.selectedAgentID = nil
            }
            if page != .clipboard { floatingVM.isClipboardExpanded = false }
            expandImmediately()
        }
    }

    func snap(to edge: HarborFloatingDockEdge) {
        Defaults[.floatingDockEdge] = edge
        state.edge = edge
        if !isStarted { return }
        repositionPanel(animated: true)
        updatePointerRouting()
    }

    func togglePin() {
        state.isPinned.toggle()
        if state.isPinned && !state.isExpanded {
            expandImmediately()
        } else if !state.isPinned {
            evaluatePointerState(at: NSEvent.mouseLocation)
        }
    }

    func triggerClipboardCopyFeedback() {
        clipboardBadgeTask?.cancel()
        withAnimation(HarborMotion.quick) {
            state.clipboardJustCopied = true
        }
        clipboardBadgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled, let self else { return }
            withAnimation(HarborMotion.quick) {
                self.state.clipboardJustCopied = false
            }
        }
    }

    fileprivate func hoverIcon(for page: NotchPage) {
        guard !state.isDraggingDock else { return }
        cancelLeaveAndTuckTimers()

        if state.isExpanded {
            return
        }

        if state.phase == .tucked {
            revealRailImmediately()
        }

        if state.phase == .preview {
            if state.hoveredPage != page {
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true)) {
                    state.hoveredPage = page
                }
                updatePointerRouting()
            }
        } else {
            scheduleHoverPreview(page: page)
        }
    }

    fileprivate func clickIcon(for page: NotchPage) {
        guard !state.isDraggingDock else { return }
        cancelAllTimers()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if state.isExpanded {
            if state.activePage == page {
                state.isPinned = false
                collapseToRail(force: true)
            } else {
                withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation()) {
                    state.activePage = page
                    state.hoveredPage = page
                    if page != .agent { floatingVM.selectedAgentID = nil }
                    if page != .clipboard { floatingVM.isClipboardExpanded = false }
                    page.activate(coordinator: BoringViewCoordinator.shared, activities: UnifiedActivities.shared)
                }
                updatePointerRouting()
            }
        } else {
            state.activePage = page
            state.hoveredPage = page
            if page != .agent { floatingVM.selectedAgentID = nil }
            if page != .clipboard { floatingVM.isClipboardExpanded = false }
            page.activate(coordinator: BoringViewCoordinator.shared, activities: UnifiedActivities.shared)
            expandImmediately()
        }
    }

    fileprivate func clickPreviewPill() {
        guard let page = state.hoveredPage ?? Optional(state.activePage) else { return }
        cancelAllTimers()
        state.activePage = page
        if page != .agent { floatingVM.selectedAgentID = nil }
        if page != .clipboard { floatingVM.isClipboardExpanded = false }
        page.activate(coordinator: BoringViewCoordinator.shared, activities: UnifiedActivities.shared)
        expandImmediately()
    }

    // MARK: - 面板构建与逐页精准内容尺寸

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = HarborFloatingDockPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.controller = self
        p.delegate = p
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.sharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.registerForDraggedTypes(ShelfFileDrag.types)

        let root = HarborFloatingDockView(
            state: state,
            onTogglePin: { [weak self] in self?.togglePin() },
            onSwitchToNotch: { Defaults[.harborPresentationMode] = .notch },
            onHoverPage: { [weak self] page in self?.hoverIcon(for: page) },
            onClickPage: { [weak self] page in self?.clickIcon(for: page) },
            onClickPreview: { [weak self] in self?.clickPreviewPill() },
            onClipboardCopy: { [weak self] in self?.triggerClipboardCopyFeedback() }
        )
        .environmentObject(floatingVM)

        let host = NSHostingController(rootView: AnyView(root))
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentViewController = host
        p.orderFrontRegardless()

        self.panel = p
        self.hostingController = host
    }

    private func targetScreen() -> NSScreen {
        if let uuid = Defaults[.floatingDockScreenUUID],
           let matched = NSScreen.screen(withUUID: uuid) {
            return matched
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    fileprivate var availablePages: [NotchPage] {
        NotchPage.available(shelfEnabled: Defaults[.boringShelf])
    }

    fileprivate var railSize: CGSize {
        let count = CGFloat(max(1, availablePages.count))
        let gripAndDivider: CGFloat = 20
        let padding: CGFloat = 14
        switch state.edge {
        case .left, .right:
            return CGSize(width: 44, height: count * 33 + gripAndDivider + padding)
        case .top, .bottom:
            return CGSize(width: count * 33 + gripAndDivider + padding, height: 44)
        }
    }

    fileprivate func previewPillSize(for page: NotchPage) -> CGSize {
        switch page {
        case .agent:
            return CGSize(width: 332, height: 94)
        case .music:
            return CGSize(width: 288, height: 74)
        case .shelf:
            return ShelfStateViewModel.shared.items.isEmpty
                ? CGSize(width: 248, height: 58)
                : CGSize(width: 286, height: 76)
        case .clipboard:
            if state.clipboardJustCopied {
                return CGSize(width: 224, height: 42)
            }
            return ClipboardHistoryStore.shared.items.isEmpty
                ? CGSize(width: 244, height: 56)
                : CGSize(width: 288, height: 84)
        case .calendar:
            return CGSize(width: 288, height: 78)
        }
    }

    /// 统一展开面板宽度与紧凑高度，使各页内容与窗口严丝合缝，仅在 Agent 详情或内联预览时按需增高
    func activeCardSize(in visible: CGRect) -> CGSize {
        let horizontalMax = max(340, visible.width - (isVerticalEdge(state.edge) ? railSize.width + railGap + 36 : 36))
        let verticalMax = max(140, visible.height - (isVerticalEdge(state.edge) ? 36 : railSize.height + railGap + 36))

        let unifiedW: CGFloat = 468
        let unifiedH: CGFloat = 170
        let preferredH: CGFloat
        switch state.activePage {
        case .music, .shelf, .calendar:
            preferredH = unifiedH
        case .clipboard:
            preferredH = floatingVM.isClipboardExpanded ? 334 : unifiedH
        case .agent:
            if floatingVM.agentDetailExpanded {
                preferredH = 324
            } else {
                let sessionCount = max(1, min(4, UnifiedActivities.shared.agentSessions.count))
                let compactListH = CGFloat(92 + sessionCount * 38)
                preferredH = min(248, max(compactListH, 134 + max(0, state.dynamicAgentHeight)))
            }
        }

        return CGSize(
            width: min(unifiedW, horizontalMax),
            height: min(preferredH, verticalMax)
        )
    }

    private func isVerticalEdge(_ edge: HarborFloatingDockEdge) -> Bool {
        edge == .left || edge == .right
    }

    private func envelopeSize(for edge: HarborFloatingDockEdge, in visible: CGRect) -> CGSize {
        let maxCardW: CGFloat = min(528, max(340, visible.width - 76))
        let maxCardH: CGFloat = min(334, max(240, visible.height - 76))
        let rSize = railSize
        switch edge {
        case .left, .right:
            return CGSize(
                width: rSize.width + railGap + maxCardW + shadowMargin * 2,
                height: max(rSize.height, maxCardH) + shadowMargin * 2
            )
        case .top, .bottom:
            return CGSize(
                width: max(rSize.width, maxCardW) + shadowMargin * 2,
                height: rSize.height + railGap + maxCardH + shadowMargin * 2
            )
        }
    }

    private func repositionPanel(animated: Bool) {
        guard let panel else { return }
        let screen = targetScreen()
        let visible = screen.visibleFrame
        let size = envelopeSize(for: state.edge, in: visible)
        let ratio = CGFloat(min(1, max(0, Defaults[.floatingDockOffsetRatio])))

        let origin: NSPoint
        switch state.edge {
        case .left:
            let minY = visible.minY + edgeInset - shadowMargin
            let maxY = max(minY, visible.maxY - size.height + shadowMargin - edgeInset)
            origin = NSPoint(
                x: visible.minX + edgeInset - shadowMargin,
                y: minY + (maxY - minY) * ratio
            )
        case .right:
            let minY = visible.minY + edgeInset - shadowMargin
            let maxY = max(minY, visible.maxY - size.height + shadowMargin - edgeInset)
            origin = NSPoint(
                x: visible.maxX - size.width + shadowMargin - edgeInset,
                y: minY + (maxY - minY) * ratio
            )
        case .top:
            let minX = visible.minX + edgeInset - shadowMargin
            let maxX = max(minX, visible.maxX - size.width + shadowMargin - edgeInset)
            origin = NSPoint(
                x: minX + (maxX - minX) * ratio,
                y: visible.maxY - size.height + shadowMargin - edgeInset
            )
        case .bottom:
            let minX = visible.minX + edgeInset - shadowMargin
            let maxX = max(minX, visible.maxX - size.width + shadowMargin - edgeInset)
            origin = NSPoint(
                x: minX + (maxX - minX) * ratio,
                y: visible.minY + edgeInset - shadowMargin
            )
        }

        let targetFrame = NSRect(origin: origin, size: size)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
        applyAppearance(to: panel)
        updatePointerRouting()
    }

    // MARK: - 精确屏幕热区（贴边条 / 图标栏 / 简略预览条 / 展开窗口）

    fileprivate func tuckedScreenRect() -> CGRect {
        guard let panel else { return .zero }
        let f = panel.frame
        switch state.edge {
        case .left:
            return CGRect(x: f.minX + shadowMargin, y: f.midY - tuckedLength / 2, width: tuckedThickness, height: tuckedLength)
        case .right:
            return CGRect(x: f.maxX - shadowMargin - tuckedThickness, y: f.midY - tuckedLength / 2, width: tuckedThickness, height: tuckedLength)
        case .top:
            return CGRect(x: f.midX - tuckedLength / 2, y: f.maxY - shadowMargin - tuckedThickness, width: tuckedLength, height: tuckedThickness)
        case .bottom:
            return CGRect(x: f.midX - tuckedLength / 2, y: f.minY + shadowMargin, width: tuckedLength, height: tuckedThickness)
        }
    }

    fileprivate func railScreenRect() -> CGRect {
        guard let panel else { return .zero }
        let f = panel.frame
        let rSize = railSize
        switch state.edge {
        case .left:
            return CGRect(x: f.minX + shadowMargin, y: f.midY - rSize.height / 2, width: rSize.width, height: rSize.height)
        case .right:
            return CGRect(x: f.maxX - shadowMargin - rSize.width, y: f.midY - rSize.height / 2, width: rSize.width, height: rSize.height)
        case .top:
            return CGRect(x: f.midX - rSize.width / 2, y: f.maxY - shadowMargin - rSize.height, width: rSize.width, height: rSize.height)
        case .bottom:
            return CGRect(x: f.midX - rSize.width / 2, y: f.minY + shadowMargin, width: rSize.width, height: rSize.height)
        }
    }

    private func screenRect(forViewRect rect: CGRect) -> CGRect? {
        guard let panel, let hostView = hostingController?.view, !rect.isEmpty else { return nil }
        return panel.convertToScreen(hostView.convert(rect, to: nil))
    }

    fileprivate func previewPillScreenRect() -> CGRect {
        let rail = railScreenRect()
        let page = state.hoveredPage ?? state.activePage
        let pill = previewPillSize(for: page)
        let visible = (panel?.screen ?? targetScreen()).visibleFrame
        let iconCenter = state.anchors.icons[page].flatMap(screenRect(forViewRect:)).map {
            CGPoint(x: $0.midX, y: $0.midY)
        }
        let pillRect: CGRect

        switch state.edge {
        case .left, .right:
            let desiredY = iconCenter?.y ?? rail.midY
            let centerY = HarborDockGeometry.clampedCenter(desiredY, length: pill.height, visible: visible, vertical: true)
            let x = state.edge == .left ? rail.maxX + railGap : rail.minX - railGap - pill.width
            pillRect = CGRect(x: x, y: centerY - pill.height / 2, width: pill.width, height: pill.height)
        case .top, .bottom:
            let desiredX = iconCenter?.x ?? rail.midX
            let centerX = HarborDockGeometry.clampedCenter(desiredX, length: pill.width, visible: visible, vertical: false)
            let y = state.edge == .top ? rail.minY - railGap - pill.height : rail.maxY + railGap
            pillRect = CGRect(x: centerX - pill.width / 2, y: y, width: pill.width, height: pill.height)
        }
        return pillRect
    }

    fileprivate func previewScreenRect() -> CGRect {
        railScreenRect().union(previewPillScreenRect())
    }

    fileprivate func expandedScreenRect() -> CGRect {
        let rail = railScreenRect()
        let visible = (panel?.screen ?? targetScreen()).visibleFrame
        let card = activeCardSize(in: visible)
        let cardRect: CGRect
        switch state.edge {
        case .left:
            cardRect = CGRect(x: rail.maxX + railGap, y: rail.midY - card.height / 2, width: card.width, height: card.height)
        case .right:
            cardRect = CGRect(x: rail.minX - railGap - card.width, y: rail.midY - card.height / 2, width: card.width, height: card.height)
        case .top:
            cardRect = CGRect(x: rail.midX - card.width / 2, y: rail.minY - railGap - card.height, width: card.width, height: card.height)
        case .bottom:
            cardRect = CGRect(x: rail.midX - card.width / 2, y: rail.maxY + railGap, width: card.width, height: card.height)
        }
        return rail.union(cardRect)
    }

    fileprivate func isPointInDragZone(_ point: NSPoint) -> Bool {
        switch state.phase {
        case .tucked:
            return tuckedScreenRect().insetBy(dx: -4, dy: -4).contains(point)
        case .rail, .preview, .expanded:
            return railScreenRect().contains(point)
        }
    }

    // MARK: - 原生 AppKit 拖拽处理

    /// 长按刘海脱出为边缘浮窗，并立即进入跟随光标拖拽态（参考 Agent HUD 双向形态切换）
    func beginDragFromNotch(at screenPoint: NSPoint) {
        isDetachingFromNotch = true
        suppressNotchPreviewUntilMovedAway = true
        stopExternalNotchDragMonitors()

        if !isStarted {
            start(animated: false)
        }
        guard let panel else {
            isDetachingFromNotch = false
            return
        }
        cancelAllTimers()
        state.phase = .rail
        state.hoveredPage = nil
        state.notchDragStage = .inactive
        state.isDraggingDock = true
        floatingVM.close(allowDuringGuide: true)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) }) ?? targetScreen()
        let size = envelopeSize(for: state.edge, in: screen.visibleFrame)
        panel.setContentSize(size)

        let centeredOrigin = panelOriginForRailCenter(at: screenPoint, panelSize: size)
        panel.setFrameOrigin(centeredOrigin)
        dragStartSnapshot = (frame: panel.frame, edge: state.edge)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        let dragMask: NSEvent.EventTypeMask = [.leftMouseDragged, .mouseMoved, .leftMouseUp]
        let handleEvent: (NSEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isDetachingFromNotch, let panel = self.panel else { return }
                let pt = NSEvent.mouseLocation
                if event.type == .leftMouseUp || (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.isDetachingFromNotch = false
                    self.suppressNotchPreviewUntilMovedAway = false
                    self.stopExternalNotchDragMonitors()
                    self.finishDragAndSnap()
                } else {
                    let origin = self.panelOriginForRailCenter(at: pt, panelSize: panel.frame.size)
                    self.updateDragPosition(origin: origin)
                }
            }
        }
        externalDragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: dragMask, handler: handleEvent)
        externalDragLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: dragMask) { event in
            handleEvent(event)
            return event
        }
    }

    private func panelOriginForRailCenter(at screenPoint: NSPoint, panelSize: CGSize) -> NSPoint {
        let rSize = railSize
        switch state.edge {
        case .left:
            return NSPoint(
                x: screenPoint.x - shadowMargin - rSize.width / 2,
                y: screenPoint.y - panelSize.height / 2
            )
        case .right:
            return NSPoint(
                x: screenPoint.x - (panelSize.width - shadowMargin - rSize.width / 2),
                y: screenPoint.y - panelSize.height / 2
            )
        case .top:
            return NSPoint(
                x: screenPoint.x - panelSize.width / 2,
                y: screenPoint.y - (panelSize.height - shadowMargin - rSize.height / 2)
            )
        case .bottom:
            return NSPoint(
                x: screenPoint.x - panelSize.width / 2,
                y: screenPoint.y - shadowMargin - rSize.height / 2
            )
        }
    }

    private func stopExternalNotchDragMonitors() {
        if let externalDragGlobalMonitor { NSEvent.removeMonitor(externalDragGlobalMonitor) }
        if let externalDragLocalMonitor { NSEvent.removeMonitor(externalDragLocalMonitor) }
        externalDragGlobalMonitor = nil
        externalDragLocalMonitor = nil
    }

    fileprivate func updateDragPosition(origin: NSPoint) {
        guard let panel else { return }
        if !state.isDraggingDock {
            dragStartSnapshot = (frame: panel.frame, edge: state.edge)
            cancelAllTimers()
            state.isDraggingDock = true
            if state.phase == .tucked {
                state.phase = .rail
            } else if state.isExpanded || state.isPreviewing {
                withAnimation(HarborMotion.quick) {
                    state.phase = .rail
                    state.hoveredPage = nil
                    floatingVM.close(allowDuringGuide: true)
                }
            }
            panel.ignoresMouseEvents = false
        }
        // 限制拖动时可见侧边栏始终停留在屏幕边界内，不被屏幕截断
        let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? targetScreen()
        let bounds = activeScreen.visibleFrame
        let rail = railScreenRect()
        let dx = rail.minX - panel.frame.minX
        let dy = rail.minY - panel.frame.minY
        let minOriginX = bounds.minX - dx + 4
        let maxOriginX = bounds.maxX - (dx + rail.width) - 4
        let minOriginY = bounds.minY - dy + 4
        let maxOriginY = activeScreen.frame.maxY - (dy + rail.height) - 4
        let clamped = NSPoint(
            x: minOriginX <= maxOriginX ? min(max(origin.x, minOriginX), maxOriginX) : origin.x,
            y: minOriginY <= maxOriginY ? min(max(origin.y, minOriginY), maxOriginY) : origin.y
        )
        panel.setFrameOrigin(clamped)
        updateNotchDragPreview()
    }

    fileprivate func finishDragAndSnap() {
        guard state.isDraggingDock else { return }
        if state.notchDragStage.isPrimed {
            commitNotchDrop()
            return
        }
        if state.notchDragStage != .inactive {
            cancelDragAndRestore()
            return
        }
        hideNotchDropPreview()
        dragStartSnapshot = nil
        state.isDraggingDock = false

        let rail = railScreenRect()
        let center = CGPoint(x: rail.midX, y: rail.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? targetScreen()

        let visible = screen.visibleFrame
        let distances: [(HarborFloatingDockEdge, CGFloat)] = [
            (.left, abs(center.x - visible.minX)),
            (.right, abs(visible.maxX - center.x)),
            (.top, abs(visible.maxY - center.y)),
            (.bottom, abs(center.y - visible.minY)),
        ]
        let nearest = distances.min(by: { $0.1 < $1.1 })?.0 ?? state.edge
        state.edge = nearest
        Defaults[.floatingDockEdge] = nearest
        if let uuid = screen.displayUUID {
            Defaults[.floatingDockScreenUUID] = uuid
        }

        let env = envelopeSize(for: nearest, in: visible)
        let ratio: Double
        switch nearest {
        case .left, .right:
            let minY = visible.minY + edgeInset
            let span = max(1, visible.height - env.height + shadowMargin * 2 - edgeInset * 2)
            let targetBottomY = center.y - env.height / 2 + shadowMargin
            ratio = Double(min(1, max(0, (targetBottomY - minY) / span)))
        case .top, .bottom:
            let minX = visible.minX + edgeInset
            let span = max(1, visible.width - env.width + shadowMargin * 2 - edgeInset * 2)
            let targetLeftX = center.x - env.width / 2 + shadowMargin
            ratio = Double(min(1, max(0, (targetLeftX - minX) / span)))
        }
        Defaults[.floatingDockOffsetRatio] = ratio
        repositionPanel(animated: true)
        evaluatePointerState(at: NSEvent.mouseLocation)
    }

    // MARK: - 拖近刘海的可取消切换预告

    private func physicalNotchRect(for screen: NSScreen) -> CGRect {
        let topInset = screen.safeAreaInsets.top
        if topInset > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let minX = left.maxX
            let maxX = right.minX
            if maxX > minX {
                return CGRect(x: minX, y: screen.frame.maxY - topInset, width: maxX - minX, height: topInset)
            }
        }
        let fallbackWidth: CGFloat = 200
        let menuBarHeight = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
        return CGRect(
            x: screen.frame.midX - fallbackWidth / 2,
            y: screen.frame.maxY - menuBarHeight,
            width: fallbackWidth,
            height: menuBarHeight
        )
    }

    private func evaluatedNotchDragStage(distance: CGFloat) -> HarborNotchDragStage {
        if state.notchDragStage.isPrimed, distance <= notchCommitDistance + notchExitHysteresis {
            return .primed
        }
        if case .approaching = state.notchDragStage,
           distance > notchApproachDistance + notchExitHysteresis {
            return .inactive
        }
        if distance <= notchCommitDistance { return .primed }
        if distance <= notchApproachDistance ||
            (state.notchDragStage != .inactive && distance <= notchApproachDistance + notchExitHysteresis) {
            let progress = min(1, max(0, (notchApproachDistance - distance) / (notchApproachDistance - notchCommitDistance)))
            return .approaching(progress: progress)
        }
        return .inactive
    }

    private func updateNotchDragPreview() {
        guard state.isDraggingDock else { return }
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? panel?.screen ?? targetScreen()
        let notch = physicalNotchRect(for: screen).insetBy(dx: -6, dy: -6)
        let dx = max(notch.minX - point.x, 0, point.x - notch.maxX)
        let dy = max(notch.minY - point.y, 0, point.y - notch.maxY)
        let distance = hypot(dx, dy)

        if suppressNotchPreviewUntilMovedAway {
            if distance > notchApproachDistance + 18 {
                suppressNotchPreviewUntilMovedAway = false
            } else {
                if state.notchDragStage != .inactive { state.notchDragStage = .inactive }
                notchPreviewPanel?.orderOut(nil)
                return
            }
        }

        let previousPrimed = state.notchDragStage.isPrimed
        let stage = evaluatedNotchDragStage(distance: distance)
        if state.notchDragStage != stage {
            state.notchDragStage = stage
            if stage.isPrimed && !previousPrimed && Defaults[.enableHaptics] {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
        guard stage != .inactive else {
            notchPreviewPanel?.orderOut(nil)
            return
        }
        showNotchDropPreview(stage, on: screen, notchRect: notch)
    }

    private func showNotchDropPreview(_ stage: HarborNotchDragStage, on screen: NSScreen, notchRect: CGRect) {
        let panelSize = CGSize(width: max(420, notchRect.width + 210), height: max(96, notchRect.height + 58))
        let panelX = min(screen.frame.maxX - panelSize.width, max(screen.frame.minX, notchRect.midX - panelSize.width / 2))
        let panelFrame = CGRect(x: panelX, y: screen.frame.maxY - panelSize.height, width: panelSize.width, height: panelSize.height)

        if notchPreviewPanel == nil {
            let preview = NSPanel(
                contentRect: panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            preview.isOpaque = false
            preview.backgroundColor = .clear
            preview.hasShadow = false
            preview.level = .statusBar
            preview.hidesOnDeactivate = false
            preview.ignoresMouseEvents = true
            preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let host = NSHostingController(rootView: AnyView(
                HarborNotchDropPreviewView(
                    stage: stage,
                    notchWidth: notchRect.width,
                    notchHeight: notchRect.height
                )
            ))
            host.sizingOptions = []
            host.view.wantsLayer = true
            host.view.layer?.backgroundColor = NSColor.clear.cgColor
            preview.contentViewController = host
            notchPreviewPanel = preview
            notchPreviewHost = host
        }
        notchPreviewHost?.rootView = AnyView(
            HarborNotchDropPreviewView(
                stage: stage,
                notchWidth: notchRect.width,
                notchHeight: notchRect.height
            )
        )
        notchPreviewPanel?.setFrame(panelFrame, display: true)
        notchPreviewPanel?.orderFrontRegardless()
    }

    fileprivate func cancelDragAndRestore() {
        guard state.isDraggingDock else { return }
        state.isDraggingDock = false
        hideNotchDropPreview()
        defer { dragStartSnapshot = nil }
        guard let panel, let snapshot = dragStartSnapshot else { return }
        state.edge = snapshot.edge
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(snapshot.frame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.26
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(snapshot.frame, display: true)
            }
        }
        updatePointerRouting()
    }

    private func commitNotchDrop() {
        state.isDraggingDock = false
        pendingNotchMergeBloom = true
        notchPreviewPanel?.orderOut(nil)
        dragStartSnapshot = nil
        Defaults[.harborPresentationMode] = .notch
    }

    private func hideNotchDropPreview() {
        state.notchDragStage = .inactive
        notchPreviewPanel?.orderOut(nil)
    }

    // MARK: - 统一平滑动画切换（贴边 ↔ 图标栏 ↔ 悬停简略条 ↔ 点击完整展开）

    private func revealRailImmediately() {
        autoTuckTask?.cancel()
        autoTuckTask = nil
        guard state.phase == .tucked else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true)) {
            state.phase = .rail
        }
        updatePointerRouting()
    }

    private func scheduleHoverPreview(page: NotchPage, screenPoint: NSPoint? = nil) {
        hoverPreviewTask?.cancel()
        hoverLeaveTask?.cancel()
        hoverLeaveTask = nil
        let delay = 0.08
        hoverPreviewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.state.isDraggingDock, !self.state.isExpanded else { return }
            self.hoverPreviewTask = nil
            let point = screenPoint ?? NSEvent.mouseLocation
            guard self.railScreenRect().insetBy(dx: -8, dy: -8).contains(point) else { return }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true)) {
                self.state.hoveredPage = page
                self.state.phase = .preview
            }
            self.updatePointerRouting()
        }
    }

    private func expandImmediately() {
        cancelAllTimers()
        repositionPanel(animated: false)
        panel?.orderFrontRegardless()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation()) {
            state.phase = .expanded
            floatingVM.open()
        }
        updatePointerRouting()
    }

    private func collapsePreviewToRail() {
        hoverPreviewTask?.cancel()
        hoverPreviewTask = nil
        hoverLeaveTask?.cancel()
        hoverLeaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.18))
            guard !Task.isCancelled, let self, self.state.phase == .preview else { return }
            self.hoverLeaveTask = nil
            let pt = NSEvent.mouseLocation
            if self.previewScreenRect().insetBy(dx: -10, dy: -10).contains(pt) { return }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.close(compact: true)) {
                self.state.phase = .rail
                self.state.hoveredPage = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.updatePointerRouting()
                if Defaults[.floatingDockAutoHide] {
                    self?.scheduleAutoTuck(delay: 0.48)
                }
            }
        }
    }

    private func collapseToRail(force: Bool = false) {
        hoverPreviewTask?.cancel()
        hoverPreviewTask = nil
        hoverLeaveTask?.cancel()
        hoverLeaveTask = nil

        if !force {
            if state.isPinned || state.isDraggingDock || externalFileDragActive { return }
            if floatingVM.isAgentReplyEditing || ShelfSelectionModel.shared.isDragging || isEditingTextInPanel() {
                return
            }
        }

        if let pending = floatingVM.clipboardPendingSelectionID {
            floatingVM.clipboardPendingSelectionID = nil
            if ClipboardHistoryStore.shared.copySelectedText(id: pending) {
                ClipboardHistoryStore.shared.clearTextSelection(id: pending)
                triggerClipboardCopyFeedback()
            }
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.close()) {
            state.phase = .rail
            state.hoveredPage = nil
            floatingVM.close(allowDuringGuide: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self else { return }
            self.updatePointerRouting()
            if Defaults[.floatingDockAutoHide] {
                self.scheduleAutoTuck(delay: 0.45)
            }
        }
    }

    private func scheduleAutoTuck(delay: TimeInterval = 0.48) {
        guard Defaults[.floatingDockAutoHide] else { return }
        autoTuckTask?.cancel()
        autoTuckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.autoTuckTask = nil
            guard Defaults[.floatingDockAutoHide],
                  self.state.phase == .rail,
                  !self.state.isPinned,
                  !self.state.isDraggingDock,
                  !self.externalFileDragActive,
                  !self.state.isExternalFileDragging else { return }
            let pt = NSEvent.mouseLocation
            if self.railScreenRect().insetBy(dx: -10, dy: -10).contains(pt) { return }

            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.close(compact: true)) {
                self.state.phase = .tucked
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.updatePointerRouting()
            }
        }
    }

    private func cancelAllTimers() {
        hoverPreviewTask?.cancel()
        hoverPreviewTask = nil
        hoverLeaveTask?.cancel()
        hoverLeaveTask = nil
        autoTuckTask?.cancel()
        autoTuckTask = nil
    }

    private func cancelLeaveAndTuckTimers() {
        hoverLeaveTask?.cancel()
        hoverLeaveTask = nil
        autoTuckTask?.cancel()
        autoTuckTask = nil
    }

    private func isEditingTextInPanel() -> Bool {
        guard let panel, panel.isKeyWindow else { return false }
        return panel.firstResponder is NSTextView
    }

    // MARK: - 指针轮询 & 点击外部自动收起 & 透明区穿透

    private func installMonitors() {
        removeMonitors()
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] event in
            let isDragged = event.type == .leftMouseDragged
            Task { @MainActor [weak self] in
                guard let self else { return }
                if isDragged {
                    self.checkGlobalExternalFileDrag()
                } else if self.state.isExternalFileDragging && (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.setGlobalExternalFileDragging(false)
                }
                self.evaluatePointerState(at: NSEvent.mouseLocation)
            }
        }
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: moves) { [weak self] event in
            let isDragged = event.type == .leftMouseDragged
            Task { @MainActor [weak self] in
                guard let self else { return }
                if isDragged {
                    self.checkGlobalExternalFileDrag()
                } else if self.state.isExternalFileDragging && (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.setGlobalExternalFileDragging(false)
                }
                self.evaluatePointerState(at: NSEvent.mouseLocation)
            }
            return event
        }
        fileDragUpGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dragPasteboardChangeCountAtMouseDown = nil
                self?.setGlobalExternalFileDragging(false)
            }
        }
        fileDragUpLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.dragPasteboardChangeCountAtMouseDown = nil
                self?.setGlobalExternalFileDragging(false)
            }
            return event
        }
        fileDragDownLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.dragPasteboardChangeCountAtMouseDown = self.dragPasteboard.changeCount
                let point = NSEvent.mouseLocation
                if self.state.isExpanded && !self.state.isPinned && !self.expandedScreenRect().contains(point) {
                    self.collapseToRail(force: false)
                } else if self.state.isPreviewing && !self.previewScreenRect().contains(point) {
                    self.collapsePreviewToRail()
                }
            }
            return event
        }
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let isLeftDown = event.type == .leftMouseDown
            Task { @MainActor [weak self] in
                guard let self else { return }
                if isLeftDown {
                    self.dragPasteboardChangeCountAtMouseDown = self.dragPasteboard.changeCount
                }
                let point = NSEvent.mouseLocation
                if self.state.isExpanded && !self.state.isPinned && !self.expandedScreenRect().contains(point) {
                    self.collapseToRail(force: false)
                } else if self.state.isPreviewing && !self.previewScreenRect().contains(point) {
                    self.collapsePreviewToRail()
                }
            }
        }
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.state.isDraggingDock {
                Task { @MainActor in self.cancelDragAndRestore() }
                return nil
            }
            if event.keyCode == 53, let self, self.state.isExpanded {
                Task { @MainActor in
                    self.state.isPinned = false
                    self.collapseToRail(force: true)
                }
                return nil
            }
            return event
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionPanel(animated: false)
            }
        }
    }

    private func checkGlobalExternalFileDrag() {
        guard isStarted, Defaults[.boringShelf],
              !state.isDraggingDock,
              !ShelfSelectionModel.shared.isDragging,
              (NSEvent.pressedMouseButtons & 1) != 0 else {
            setGlobalExternalFileDragging(false)
            return
        }
        let currentCount = dragPasteboard.changeCount
        guard let baseline = dragPasteboardChangeCountAtMouseDown else {
            // 未捕获到本次按下时的基线，记录当前值避免把上次残留的拖放剪贴板误判为正在拖文件
            dragPasteboardChangeCountAtMouseDown = currentCount
            setGlobalExternalFileDragging(false)
            return
        }
        let hasFreshDragSession = currentCount != baseline
        let draggingFiles = hasFreshDragSession && ShelfFileDrag.containsFiles(dragPasteboard)
        setGlobalExternalFileDragging(draggingFiles)
    }

    private func setGlobalExternalFileDragging(_ active: Bool) {
        guard state.isExternalFileDragging != active else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if active {
            cancelLeaveAndTuckTimers()
            if state.phase == .tucked {
                revealRailImmediately()
            }
            withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true)) {
                state.isExternalFileDragging = true
            }
        } else {
            withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.close(compact: true)) {
                state.isExternalFileDragging = false
            }
            if Defaults[.floatingDockAutoHide], state.phase == .rail, !state.isPinned {
                scheduleAutoTuck(delay: 0.45)
            }
        }
        updatePointerRouting()
    }

    private func removeMonitors() {
        stopExternalNotchDragMonitors()
        isDetachingFromNotch = false
        suppressNotchPreviewUntilMovedAway = false
        if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
        if let fileDragUpGlobalMonitor { NSEvent.removeMonitor(fileDragUpGlobalMonitor) }
        if let fileDragUpLocalMonitor { NSEvent.removeMonitor(fileDragUpLocalMonitor) }
        if let fileDragDownLocalMonitor { NSEvent.removeMonitor(fileDragDownLocalMonitor) }
        if let clickOutsideMonitor { NSEvent.removeMonitor(clickOutsideMonitor) }
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        globalPointerMonitor = nil
        localPointerMonitor = nil
        fileDragUpGlobalMonitor = nil
        fileDragUpLocalMonitor = nil
        fileDragDownLocalMonitor = nil
        clickOutsideMonitor = nil
        keyDownMonitor = nil
        screenObserver = nil
        dragPasteboardChangeCountAtMouseDown = nil
        state.isExternalFileDragging = false
    }

    private func evaluatePointerState(at point: NSPoint) {
        guard isStarted, panel != nil else { return }
        if state.isDraggingDock { return }

        updatePointerRouting(at: point)

        switch state.phase {
        case .tucked:
            let hotEdge = tuckedScreenRect().insetBy(dx: -8, dy: -8)
            if hotEdge.contains(point) {
                revealRailImmediately()
            }

        case .rail:
            let insideRail = railScreenRect().insetBy(dx: -6, dy: -6).contains(point)
            if insideRail {
                cancelLeaveAndTuckTimers()
                if hoverPreviewTask == nil, let hovered = page(at: point) {
                    scheduleHoverPreview(page: hovered, screenPoint: point)
                }
            } else {
                hoverPreviewTask?.cancel()
                hoverPreviewTask = nil
                if Defaults[.floatingDockAutoHide] && autoTuckTask == nil {
                    scheduleAutoTuck(delay: 0.48)
                }
            }

        case .preview:
            if railScreenRect().contains(point) {
                cancelLeaveAndTuckTimers()
                if let hovered = page(at: point), state.hoveredPage != hovered {
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    withAnimation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true)) {
                        state.hoveredPage = hovered
                    }
                    updatePointerRouting(at: point)
                }
            } else if previewScreenRect().insetBy(dx: -10, dy: -10).contains(point) {
                cancelLeaveAndTuckTimers()
            } else if hoverLeaveTask == nil {
                collapsePreviewToRail()
            }

        case .expanded:
            guard !state.isPinned else { break }
            if expandedScreenRect().insetBy(dx: -18, dy: -18).contains(point) {
                cancelLeaveAndTuckTimers()
            } else if hoverLeaveTask == nil {
                hoverLeaveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(0.42))
                    guard !Task.isCancelled, let self, self.state.phase == .expanded, !self.state.isPinned else { return }
                    self.hoverLeaveTask = nil
                    let pt = NSEvent.mouseLocation
                    if self.expandedScreenRect().insetBy(dx: -18, dy: -18).contains(pt) { return }
                    self.collapseToRail(force: false)
                }
            }
        }
    }

    func refreshPointerRoutingForExpandedSize() {
        updatePointerRouting()
    }

    private func updatePointerRouting(at point: NSPoint = NSEvent.mouseLocation) {
        guard let panel else { return }
        let hitZone: CGRect = switch state.phase {
        case .tucked: tuckedScreenRect().insetBy(dx: -6, dy: -6)
        case .rail: railScreenRect().insetBy(dx: -4, dy: -4)
        case .preview: previewScreenRect().insetBy(dx: -8, dy: -8)
        case .expanded: expandedScreenRect().insetBy(dx: -8, dy: -8)
        }
        let shouldAccept = state.isDraggingDock || externalFileDragActive || state.isExternalFileDragging || hitZone.contains(point)
        if panel.ignoresMouseEvents == shouldAccept {
            panel.ignoresMouseEvents = !shouldAccept
        }
    }

    private func page(at screenPoint: NSPoint) -> NotchPage? {
        let pages = availablePages
        guard !pages.isEmpty else { return nil }
        let rail = railScreenRect()
        guard rail.contains(screenPoint) else { return nil }

        for page in pages {
            if let frame = state.anchors.icons[page].flatMap(screenRect(forViewRect:)),
               frame.insetBy(dx: -2, dy: -2).contains(screenPoint) {
                return page
            }
        }

        // 首轮布局尚未上报锚点时才使用近似命中，随后始终采用真实图标 frame。
        switch state.edge {
        case .left, .right:
            let iconsTop = rail.maxY - 22
            let iconsBottom = rail.minY + 8
            guard screenPoint.y <= iconsTop, screenPoint.y >= iconsBottom else { return nil }
            let progress = min(0.999, max(0, (iconsTop - screenPoint.y) / max(1, iconsTop - iconsBottom)))
            let index = min(pages.count - 1, max(0, Int(progress * CGFloat(pages.count))))
            return pages[index]
        case .top, .bottom:
            let iconsLeft = rail.minX + 22
            let iconsRight = rail.maxX - 8
            guard screenPoint.x >= iconsLeft, screenPoint.x <= iconsRight else { return nil }
            let progress = min(0.999, max(0, (screenPoint.x - iconsLeft) / max(1, iconsRight - iconsLeft)))
            let index = min(pages.count - 1, max(0, Int(progress * CGFloat(pages.count))))
            return pages[index]
        }
    }

    // MARK: - 外部文件拖入自动展开文件架

    fileprivate func handleExternalDragEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = handleExternalDragUpdated(sender)
        if !op.isEmpty {
            externalFileDragActive = true
            setGlobalExternalFileDragging(true)
        }
        return op
    }

    fileprivate func handleExternalDragUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard Defaults[.boringShelf], !ShelfSelectionModel.shared.isDragging,
              ShelfFileDrag.containsFiles(sender.draggingPasteboard) else { return [] }
        return [.copy, .link, .generic].first { sender.draggingSourceOperationMask.contains($0) } ?? []
    }

    fileprivate func handleExternalDragExited() {
        externalFileDragActive = false
        updatePointerRouting()
    }

    fileprivate func handleExternalDragEnded() {
        externalFileDragActive = false
        setGlobalExternalFileDragging(false)
        updatePointerRouting()
    }

    fileprivate func handleExternalDrop(_ sender: NSDraggingInfo) -> Bool {
        defer { handleExternalDragEnded() }
        guard !handleExternalDragUpdated(sender).isEmpty else { return false }
        let urls = ShelfFileDrag.fileURLs(from: sender.draggingPasteboard)
        let items = urls.compactMap { url -> ShelfItem? in
            guard let bookmark = try? Bookmark(url: url) else { return nil }
            return ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: false)
        }
        guard !items.isEmpty else { return false }
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        ShelfStateViewModel.shared.add(items)
        return true
    }

    private func bindPreferences() {
        defaultsCancellables.removeAll()
        Defaults.publisher(.appAppearance)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let panel = self.panel else { return }
                self.applyAppearance(to: panel)
            }
            .store(in: &defaultsCancellables)
        Defaults.publisher(.dockGlassPreset)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let panel = self.panel else { return }
                self.applyAppearance(to: panel)
            }
            .store(in: &defaultsCancellables)
        Defaults.publisher(.floatingDockEdge)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] newEdge in
                guard let self, self.state.edge != newEdge else { return }
                self.state.edge = newEdge
                self.repositionPanel(animated: true)
            }
            .store(in: &defaultsCancellables)
        Defaults.publisher(.floatingDockAutoHide)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] autoHide in
                guard let self else { return }
                if autoHide && self.state.phase == .rail && !self.state.isPinned {
                    self.scheduleAutoTuck(delay: 0.35)
                } else if !autoHide && self.state.phase == .tucked {
                    self.revealRailImmediately()
                }
            }
            .store(in: &defaultsCancellables)
        Defaults.publisher(.boringShelf)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.repositionPanel(animated: false)
            }
            .store(in: &defaultsCancellables)
        Defaults.publisher(.hideFromScreenRecording)
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] hidden in
                self?.panel?.sharingType = hidden ? .none : .readOnly
            }
            .store(in: &defaultsCancellables)
    }

    private func applyAppearance(to p: NSPanel) {
        switch Defaults[.dockGlassPreset] {
        case .pureBlack, .obsidian, .siriFade:
            p.appearance = NSAppearance(named: .darkAqua)
            return
        case .clearFlow, .borderless:
            break
        }
        switch Defaults[.appAppearance] {
        case .dark: p.appearance = NSAppearance(named: .darkAqua)
        case .light: p.appearance = NSAppearance(named: .aqua)
        case .system: p.appearance = nil
        }
    }

    var currentCardSize: CGSize {
        activeCardSize(in: targetScreen().visibleFrame)
    }
}

// MARK: - 刘海投放预告（独立、鼠标穿透、与真实刘海中心对齐）

/// 贴合屏幕顶部的刘海轮廓：顶部外翻圆弧过渡到菜单栏，底部圆角柔和收拢。
private struct HarborNotchPreviewSilhouetteShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set {
            topRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let tr = min(topRadius, rect.height * 0.45, rect.width * 0.14)
        let br = min(bottomRadius, rect.height * 0.55, rect.width * 0.22)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + tr, y: rect.minY + tr),
            control: CGPoint(x: rect.minX + tr, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.minX + tr, y: rect.maxY - br))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + tr + br, y: rect.maxY),
            control: CGPoint(x: rect.minX + tr, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - tr - br, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - tr, y: rect.maxY - br),
            control: CGPoint(x: rect.maxX - tr, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY + tr))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.maxX - tr, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// 纯粹的液态玻璃微发光灵动岛预览：离得越近越清晰通透，无杂乱图标与多余文字胶囊。
private struct HarborNotchDropPreviewView: View {
    let stage: HarborNotchDragStage
    var notchWidth: CGFloat = 200
    var notchHeight: CGFloat = 32
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rawP = CGFloat(reduceMotion ? (stage.isPrimed ? 1.0 : 0.65) : max(0.0, min(1.0, stage.progress)))
        let clarity = pow(rawP, 0.82)
        let clampedNotchW = max(172, min(228, notchWidth))
        let wingWidth = 14 + 62 * clarity
        let islandWidth = clampedNotchW + wingWidth * 2
        let islandHeight = max(32, notchHeight + 2) + 14 * clarity
        let silhouette = HarborNotchPreviewSilhouetteShape(
            topRadius: 9 + 4 * clarity,
            bottomRadius: 15 + 7 * clarity
        )

        ZStack(alignment: .top) {
            // 外围柔和的液态玻璃极光晕染（随距离变近由淡变清晰）
            silhouette
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.62, green: 0.86, blue: 1.0).opacity(Double(0.18 + 0.30 * clarity)),
                            Color(red: 0.78, green: 0.72, blue: 1.0).opacity(Double(0.10 + 0.16 * clarity)),
                            Color.clear,
                        ],
                        center: UnitPoint(x: 0.5, y: 0.95),
                        startRadius: 6,
                        endRadius: 95
                    )
                )
                .frame(width: islandWidth + 24, height: islandHeight + 14)
                .blur(radius: 18 - 5 * clarity)
                .opacity(Double(0.25 + 0.75 * clarity))

            // 主体液态玻璃灵动岛预览
            ZStack {
                if #available(macOS 26.0, *) {
                    Color.clear
                        .glassEffect(.clear, in: silhouette)
                }
                // 通透暗色折射底层
                silhouette
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.black.opacity(Double(0.36 + 0.42 * clarity)),
                                Color(red: 0.06, green: 0.08, blue: 0.12).opacity(Double(0.28 + 0.34 * clarity)),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                // 顶部液面折射高光
                silhouette
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(Double(0.08 + 0.14 * clarity)), location: 0.0),
                                .init(color: Color.clear, location: 0.42),
                                .init(color: Color(red: 0.68, green: 0.90, blue: 1.0).opacity(Double(0.05 + 0.14 * clarity)), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                // 底部中心水滴吸引微光（示意水珠将从此处融入）
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.white.opacity(stage.isPrimed ? 0.55 : Double(0.22 * clarity)),
                                Color(red: 0.58, green: 0.86, blue: 1.0).opacity(stage.isPrimed ? 0.30 : Double(0.10 * clarity)),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 1,
                            endRadius: 34
                        )
                    )
                    .frame(width: 72, height: 14)
                    .offset(y: islandHeight * 0.42)
                    .blur(radius: 4)
            }
            .clipShape(silhouette)
            .overlay {
                // 液态玻璃折射发光边缘
                silhouette
                    .stroke(
                        LinearGradient(
                            colors: stage.isPrimed
                                ? [
                                    Color.white.opacity(0.26),
                                    Color(red: 0.66, green: 0.90, blue: 1.0).opacity(0.88),
                                    Color.white.opacity(0.95),
                                    Color(red: 0.66, green: 0.90, blue: 1.0).opacity(0.88),
                                    Color.white.opacity(0.26),
                                ]
                                : [
                                    Color.white.opacity(Double(0.08 * clarity)),
                                    Color.white.opacity(Double(0.42 * clarity)),
                                    Color(red: 0.70, green: 0.90, blue: 1.0).opacity(Double(0.54 * clarity)),
                                    Color.white.opacity(Double(0.42 * clarity)),
                                    Color.white.opacity(Double(0.08 * clarity)),
                                ],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        lineWidth: stage.isPrimed ? 1.35 : 0.95
                    )
            }
            .frame(width: islandWidth, height: islandHeight)
            .shadow(
                color: Color(red: 0.56, green: 0.84, blue: 1.0).opacity(stage.isPrimed ? 0.32 : Double(0.14 * clarity)),
                radius: stage.isPrimed ? 16 : 10,
                y: 4
            )
            // 离得越远越朦胧，离得越近越清晰锐利
            .blur(radius: reduceMotion ? 0 : (1.0 - clarity) * 5.0)
            .opacity(Double(0.12 + 0.88 * clarity))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: stage)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stage.isPrimed ? "松开融入灵动岛" : "靠近顶部刘海")
    }
}

// MARK: - Apple Dynamic Island 同款 6 柱真实系统音频 FFT 波动条（CoreAudio Process Tap）

private struct AppleMusicWaveformBars: View {
    let isPlaying: Bool
    @ObservedObject var signal: MusicSpectrumSignal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 6 个频段映射到 MusicSpectrumSignal 的 16 段 FFT 输出（低频→中频→高频）
    private static let bandGroups: [ClosedRange<Int>] = [0...1, 2...4, 5...7, 8...10, 11...13, 14...15]
    private static let fallbackWeights: [CGFloat] = [0.46, 0.72, 0.92, 0.86, 0.68, 0.44]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying || reduceMotion)) { timeline in
            let bands = signal.lightResponse()
            let hasLiveAudio = signal.audible
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.2) {
                ForEach(0..<6, id: \.self) { i in
                    let h: CGFloat = {
                        guard isPlaying else { return 3.0 }
                        if reduceMotion { return 3.5 + Self.fallbackWeights[i] * 6.5 }
                        if hasLiveAudio {
                            let range = Self.bandGroups[i]
                            var peak: Float = 0
                            for idx in range { peak = max(peak, bands[idx]) }
                            let curved = pow(CGFloat(min(1, max(0, peak))), 0.78)
                            return max(3.2, min(15.0, 3.2 + curved * 11.8))
                        } else {
                            let soft = 0.5 + 0.5 * sin(t * (3.8 + Double(i) * 0.55) + Double(i) * 1.1)
                            return 3.0 + CGFloat(soft) * 5.0 * Self.fallbackWeights[i]
                        }
                    }()
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(isPlaying ? 0.88 : 0.34))
                        .frame(width: 2.3, height: h)
                }
            }
            .frame(height: 15, alignment: .center)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 高对比通透玻璃表面

/// Agent 任务完成时的 Apple Intelligence 风格旋转彩光边缘（同时作用于侧边图标栏与贴边微光条）
private struct FloatingDockCompletionPrismGlow: View {
    let cornerRadius: CGFloat
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let prismColors: [Color] = [
        Color(red: 0.36, green: 0.84, blue: 1.0),
        Color(red: 0.62, green: 0.56, blue: 1.0),
        Color(red: 1.0, green: 0.46, blue: 0.78),
        Color(red: 1.0, green: 0.74, blue: 0.38),
        Color(red: 0.34, green: 0.92, blue: 0.78),
        Color(red: 0.36, green: 0.84, blue: 1.0),
    ]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active || reduceMotion)) { timeline in
            let angle = reduceMotion ? 0.0 : (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2) * 360.0
            ZStack {
                shape
                    .stroke(
                        AngularGradient(
                            colors: Self.prismColors,
                            center: .center,
                            angle: .degrees(angle)
                        ),
                        lineWidth: 2.6
                    )
                    .blur(radius: 5.5)
                    .opacity(active ? 0.78 : 0)

                shape
                    .strokeBorder(
                        AngularGradient(
                            colors: Self.prismColors,
                            center: .center,
                            angle: .degrees(angle)
                        ),
                        lineWidth: 1.35
                    )
                    .opacity(active ? 0.96 : 0)
            }
            .animation(.easeInOut(duration: 0.35), value: active)
        }
        .allowsHitTesting(false)
    }
}

private struct FloatingDockGlassSurface: View {
    @Default(.dockGlassPreset) private var dockPreset
    @Default(.dockGlassTransparency) private var dockTransparency
    @Default(.dockGlassBorderless) private var dockBorderless
    var cornerRadius: CGFloat
    var scheme: ColorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = scheme == .dark
        let clearness = min(1.0, max(0.0, dockTransparency))
        let density = 1.0 - clearness
        let borderless = dockBorderless || dockPreset == .borderless

        ZStack {
            if dockPreset == .pureBlack {
                shape.fill(Color.black.opacity(0.94))
            } else {
                if #available(macOS 26.0, *) {
                    Group {
                        if clearness >= 0.94 || borderless {
                            Color.clear
                                .glassEffect(.clear, in: shape)
                        } else {
                            let tintAlpha = min(0.34, max(0.04, 0.06 + 0.28 * pow(density, 1.20)))
                            let glassTintColor = isDark ? Color.black.opacity(tintAlpha) : Color.white.opacity(min(0.28, tintAlpha))
                            Color.clear
                                .glassEffect(.clear.tint(glassTintColor), in: shape)
                        }
                    }
                    .background(HarborGlassRimController(borderless: borderless))
                } else {
                    shape.fill(isDark ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.regularMaterial))
                }

                if dockPreset == .siriFade {
                    shape.fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.black.opacity(0.90), location: 0.0),
                                .init(color: Color.black.opacity(0.62), location: 0.26),
                                .init(color: Color(red: 0.05, green: 0.06, blue: 0.09).opacity(0.18), location: 0.56),
                                .init(color: Color.clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else if !borderless {
                    let topDarkA = min(0.68, max(0.0, 0.04 + 0.62 * pow(density, 1.05)))
                    let midDarkA = min(0.56, max(0.0, 0.02 + 0.52 * pow(density, 1.12)))
                    let topLightA = min(0.66, max(0.06, 0.12 + 0.52 * density))
                    let midLightA = min(0.48, max(0.03, 0.08 + 0.38 * density))
                    shape.fill(
                        LinearGradient(
                            stops: isDark
                                ? [
                                    .init(color: Color.black.opacity(topDarkA), location: 0.0),
                                    .init(color: Color(red: 0.05, green: 0.06, blue: 0.09).opacity(midDarkA), location: 0.52),
                                    .init(color: Color.clear, location: 1.0),
                                ]
                                : [
                                    .init(color: Color.white.opacity(topLightA), location: 0.0),
                                    .init(color: Color.white.opacity(midLightA), location: 0.55),
                                    .init(color: Color.clear, location: 1.0),
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                if !borderless {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [Color.white.opacity(0.34), Color.white.opacity(0.10), Color.white.opacity(0.18)]
                                : [Color.white.opacity(0.92), Color.white.opacity(0.38), Color.black.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.85
                    )
                }
            }
        }
    }
}

private struct FloatingDockShelfDropCue: View {
    let edge: HarborFloatingDockEdge
    let scheme: ColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var arrowSymbol: String {
        switch edge {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .top: return "arrow.up"
        case .bottom: return "arrow.down"
        }
    }

    var body: some View {
        let anchor: UnitPoint = switch edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let bob = reduceMotion ? 0.0 : sin(t * 4.8) * 2.0
            let pulse = reduceMotion ? 1.0 : 0.985 + 0.025 * sin(t * 3.6)

            HStack(spacing: 6) {
                if edge == .left {
                    Image(systemName: arrowSymbol)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .offset(x: -bob)
                }
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .offset(y: edge == .top || edge == .bottom ? -bob * 0.8 : -abs(bob) * 0.5)
                Text("拖入暂存区")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if edge == .right {
                    Image(systemName: arrowSymbol)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .offset(x: bob)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(FloatingDockGlassSurface(cornerRadius: 17, scheme: scheme))
            .shadow(color: Color.black.opacity((Defaults[.dockGlassBorderless] || Defaults[.dockGlassPreset] == .borderless) ? 0 : (scheme == .dark ? 0.34 : 0.14)), radius: 12, x: 0, y: 4)
            .scaleEffect(pulse)
        }
        .transition(
            reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.92, anchor: anchor))
        )
    }
}

// MARK: - 点击触发微动效交互图标（AnimatedIcon / Micro-interaction）

private enum HarborAnimatedIconKind {
    case music, tray, clipboard, check, terminal, calendar, pin, pinOff, dock, settings

    var symbolName: String {
        switch self {
        case .music: return "music.note"
        case .tray: return "tray"
        case .clipboard: return "doc.on.clipboard"
        case .check: return "checkmark"
        case .terminal: return "terminal"
        case .calendar: return "calendar"
        case .pin: return "pin"
        case .pinOff: return "pin.slash"
        case .dock: return "dock.rectangle"
        case .settings: return "gearshape"
        }
    }
}

private struct HarborAnimatedIcon: View {
    let kind: HarborAnimatedIconKind
    let tint: Color
    var size: CGFloat = 13.5
    var trigger: Int = 0

    private struct KineticValues {
        var scale: CGFloat = 1.0
        var rotation: Double = 0.0
        var pitch3D: Double = 0.0
        var offsetY: CGFloat = 0.0
    }

    var body: some View {
        animatedIcon
    }

    @ViewBuilder private var animatedIcon: some View {
        switch kind {
        case .settings:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.rotation) {
                        SpringKeyframe(200, duration: 0.28, spring: .snappy)
                        SpringKeyframe(180, duration: 0.22, spring: .bouncy)
                    }
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(1.18, duration: 0.16, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.28, spring: .bouncy)
                    }
                }
        case .pin, .pinOff:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.rotation) {
                        SpringKeyframe(-20, duration: 0.12, spring: .snappy)
                        SpringKeyframe(8, duration: 0.14, spring: .snappy)
                        SpringKeyframe(0, duration: 0.18, spring: .bouncy)
                    }
                    KeyframeTrack(\.offsetY) {
                        SpringKeyframe(2.8, duration: 0.13, spring: .snappy)
                        SpringKeyframe(-1.0, duration: 0.14, spring: .bouncy)
                        SpringKeyframe(0, duration: 0.17, spring: .bouncy)
                    }
                }
        case .dock:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.offsetY) {
                        SpringKeyframe(-3.5, duration: 0.15, spring: .snappy)
                        SpringKeyframe(0.8, duration: 0.14, spring: .bouncy)
                        SpringKeyframe(0, duration: 0.16, spring: .bouncy)
                    }
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(1.15, duration: 0.15, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.24, spring: .bouncy)
                    }
                }
        case .music:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.offsetY) {
                        SpringKeyframe(-3.0, duration: 0.13, spring: .snappy)
                        SpringKeyframe(0, duration: 0.24, spring: .bouncy)
                    }
                    KeyframeTrack(\.rotation) {
                        SpringKeyframe(-14, duration: 0.10, spring: .snappy)
                        SpringKeyframe(12, duration: 0.13, spring: .snappy)
                        SpringKeyframe(0, duration: 0.18, spring: .bouncy)
                    }
                }
        case .tray:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.offsetY) {
                        SpringKeyframe(2.4, duration: 0.12, spring: .snappy)
                        SpringKeyframe(-1.4, duration: 0.15, spring: .bouncy)
                        SpringKeyframe(0, duration: 0.18, spring: .bouncy)
                    }
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(0.90, duration: 0.10, spring: .snappy)
                        SpringKeyframe(1.12, duration: 0.16, spring: .bouncy)
                        SpringKeyframe(1.0, duration: 0.18, spring: .bouncy)
                    }
                }
        case .calendar:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.pitch3D) {
                        SpringKeyframe(-28, duration: 0.14, spring: .snappy)
                        SpringKeyframe(12, duration: 0.15, spring: .bouncy)
                        SpringKeyframe(0, duration: 0.18, spring: .bouncy)
                    }
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(1.14, duration: 0.14, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.24, spring: .bouncy)
                    }
                }
        case .clipboard, .check, .terminal:
            symbol
                .keyframeAnimator(initialValue: KineticValues(), trigger: trigger) { content, value in
                    transformed(content, value)
                } keyframes: { _ in
                    KeyframeTrack(\.scale) {
                        SpringKeyframe(1.22, duration: 0.13, spring: .snappy)
                        SpringKeyframe(0.94, duration: 0.12, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.18, spring: .bouncy)
                    }
                }
        }
    }

    private var symbol: some View {
        Image(systemName: kind.symbolName)
            .font(.system(size: size, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .foregroundStyle(tint)
    }

    private func transformed<C: View>(_ content: C, _ value: KineticValues) -> some View {
        content
            .scaleEffect(value.scale)
            .rotationEffect(.degrees(value.rotation))
            .rotation3DEffect(.degrees(value.pitch3D), axis: (x: 1, y: 0, z: 0))
            .offset(y: value.offsetY)
    }
}

// MARK: - 边缘吸附浮窗 SwiftUI 主视图

private struct HarborFloatingDockView: View {
    @EnvironmentObject private var vm: BoringViewModel
    @ObservedObject var state: HarborFloatingDockState
    @ObservedObject private var activities = UnifiedActivities.shared
    @ObservedObject private var musicManager = MusicManager.shared
    @ObservedObject private var shelfStore = ShelfStateViewModel.shared
    @ObservedObject private var clipboardStore = ClipboardHistoryStore.shared
    @ObservedObject private var calendarManager = CalendarManager.shared

    @Default(.boringShelf) private var shelfEnabled
    @Default(.appAppearance) private var appAppearance
    @Default(.notchWeatherCity) private var notchWeatherCity
    @Default(.dockGlassPreset) private var dockGlassPreset
    @Default(.dockGlassBorderless) private var dockGlassBorderless
    @Default(.dockGlassCornerRadius) private var dockGlassCornerRadius
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var albumArtNamespace
    @StateObject private var dockMusicSignal = MusicSpectrumSignal()
    @State private var railClickPulses: [NotchPage: Int] = [:]
    @State private var utilClickPulses: [String: Int] = [:]
    @State private var agentCompletionGlow = false
    @State private var seenCompletionCount = 0

    let onTogglePin: () -> Void
    let onSwitchToNotch: () -> Void
    let onHoverPage: (NotchPage) -> Void
    let onClickPage: (NotchPage) -> Void
    let onClickPreview: () -> Void
    let onClipboardCopy: () -> Void

    private var isDockBorderless: Bool { dockGlassBorderless || dockGlassPreset == .borderless }
    /// 深色玻璃/经典纯黑预设下强制使用深色前景（白字白图标），彻底杜绝浅色系统下黑底黑字卡黑问题
    private var resolvedScheme: ColorScheme {
        switch dockGlassPreset {
        case .pureBlack, .obsidian, .siriFade:
            return .dark
        case .clearFlow, .borderless:
            return appAppearance.colorScheme ?? colorScheme
        }
    }
    private var pages: [NotchPage] { NotchPage.available(shelfEnabled: shelfEnabled) }
    private var isVerticalRail: Bool { state.edge == .left || state.edge == .right }

    var body: some View {
        let anchor: Alignment = switch state.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        let unitAnchor: UnitPoint = switch state.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }

        ZStack(alignment: anchor) {
            Color.clear
            if state.phase == .tucked {
                tuckedEdgeHandle
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: unitAnchor)))
            } else {
                dockContainer
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: unitAnchor)))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: anchor)
        .environment(\.colorScheme, resolvedScheme)
        .environment(\.usesSharedGlassShell, false)
        .preferredColorScheme(resolvedScheme)
        .coordinateSpace(name: HarborFloatingDockCoordinateSpace.name)
        .onPreferenceChange(HarborFloatingDockAnchorsPreferenceKey.self) { anchors in
            guard state.anchors != anchors else { return }
            state.anchors = anchors
        }
        .task(id: "\(notchWeatherCity)|\(state.weatherRefreshRevision)") {
            await refreshDockWeather(city: notchWeatherCity)
        }
        // 监听 Agent 任务完成事件，在侧边栏（展开栏与贴边微光条）同步泛起流光彩光
        .task(id: agentCompletionTriggerKey) {
            guard !reduceMotion else {
                agentCompletionGlow = false
                return
            }
            let isHighPriorityAgent = activities.primary?.kind == "agent" && (activities.primary?.priority ?? 0) >= 85
            let summaryCount = activities.completionSummaries.count
            let hasNewSummary = summaryCount > seenCompletionCount
            seenCompletionCount = summaryCount
            guard isHighPriorityAgent || hasNewSummary else { return }
            withAnimation(.easeOut(duration: 0.28)) {
                agentCompletionGlow = true
            }
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.75)) {
                agentCompletionGlow = false
            }
        }
        .onChange(of: state.phase) { _, _ in syncDockAudioTap() }
        .onChange(of: state.hoveredPage) { _, _ in syncDockAudioTap() }
        .onChange(of: musicManager.isPlaying) { _, _ in syncDockAudioTap() }
        .onChange(of: vm.isClipboardExpanded) { _, _ in
            HarborFloatingDockController.shared.refreshPointerRoutingForExpandedSize()
        }
        .onDisappear { dockMusicSignal.setActive(false) }
    }

    private var agentCompletionTriggerKey: String {
        let primaryKey = activities.primary.map { "\($0.id)-\($0.priority)" } ?? "none"
        let summariesKey = activities.completionSummaries.keys.sorted().joined(separator: ",")
        return "\(primaryKey)|\(summariesKey)"
    }

    private func syncDockAudioTap() {
        let needsTap = musicManager.isPlaying && state.phase == .preview && state.hoveredPage == .music
        dockMusicSignal.setActive(needsTap)
    }

    @ViewBuilder
    private var dockContainer: some View {
        let secondaryPanel: AnyView? = {
            if state.isExpanded {
                return AnyView(expandedCard)
            } else if state.isExternalFileDragging && shelfEnabled {
                return AnyView(FloatingDockShelfDropCue(edge: state.edge, scheme: resolvedScheme))
            } else if state.isPreviewing, let previewPage = state.hoveredPage {
                return AnyView(hoverPreviewPill(for: previewPage))
            }
            return nil
        }()

        switch state.edge {
        case .left:
            HStack(alignment: .center, spacing: 10) {
                iconRail
                if let secondaryPanel { secondaryPanel.offset(previewPanelOffset) }
            }
        case .right:
            HStack(alignment: .center, spacing: 10) {
                if let secondaryPanel { secondaryPanel.offset(previewPanelOffset) }
                iconRail
            }
        case .top:
            VStack(alignment: .center, spacing: 10) {
                iconRail
                if let secondaryPanel { secondaryPanel.offset(previewPanelOffset) }
            }
        case .bottom:
            VStack(alignment: .center, spacing: 10) {
                if let secondaryPanel { secondaryPanel.offset(previewPanelOffset) }
                iconRail
            }
        }
    }

    private var previewPanelOffset: CGSize {
        let targetPage: NotchPage? = {
            if !state.isExpanded && state.isExternalFileDragging && shelfEnabled {
                return .shelf
            }
            if state.isPreviewing {
                return state.hoveredPage
            }
            return nil
        }()
        guard let page = targetPage,
              let icon = state.anchors.icons[page],
              !state.anchors.rail.isEmpty else { return .zero }
        if isVerticalRail {
            return CGSize(width: 0, height: icon.midY - state.anchors.rail.midY)
        }
        return CGSize(width: icon.midX - state.anchors.rail.midX, height: 0)
    }

    // MARK: - 贴边隐藏极简微光条

    private var tuckedEdgeHandle: some View {
        let liveAgents = activities.activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }
        let hasApproval = activities.proactiveAlerts.contains(where: { $0.hasPendingAgentApproval })
        let w: CGFloat = isVerticalRail ? 9 : 76
        let h: CGFloat = isVerticalRail ? 76 : 9
        let dotColor: Color = {
            if hasApproval { return .orange }
            if !liveAgents.isEmpty { return Color.primary.opacity(0.85) }
            return Color.primary.opacity(resolvedScheme == .dark ? 0.55 : 0.45)
        }()

        return ZStack {
            Capsule(style: .continuous)
                .fill(resolvedScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.18))
                .background(
                    FloatingDockGlassSurface(cornerRadius: 6, scheme: resolvedScheme)
                        .clipShape(Capsule(style: .continuous))
                )
            if hasApproval || !liveAgents.isEmpty || musicManager.isPlaying {
                if isVerticalRail {
                    VStack(spacing: 4) {
                        ForEach(0..<min(3, max(1, liveAgents.count)), id: \.self) { _ in
                            Circle().fill(dotColor).frame(width: 4, height: 4)
                        }
                    }
                } else {
                    HStack(spacing: 4) {
                        ForEach(0..<min(3, max(1, liveAgents.count)), id: \.self) { _ in
                            Circle().fill(dotColor).frame(width: 4, height: 4)
                        }
                    }
                }
            }
        }
        .frame(width: w, height: h)
        .overlay {
            FloatingDockCompletionPrismGlow(cornerRadius: 6, active: agentCompletionGlow)
        }
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : 0.22), radius: 5, x: 0, y: 1)
    }

    // MARK: - 图标栏（除 Agent 图标外全黑白极简图标）

    private var iconRail: some View {
        let layoutPaddingH: CGFloat = isVerticalRail ? 5 : 8
        let layoutPaddingV: CGFloat = isVerticalRail ? 8 : 5
        let dropProgress = CGFloat(reduceMotion ? 0 : state.notchDragStage.progress)
        let dropletPhase = pow(dropProgress, 0.85)
        let iconsFade = max(0.0, 1.0 - Double(dropProgress) * 1.55)
        let scaleX: CGFloat = isVerticalRail ? (1.0 - 0.22 * dropletPhase) : (1.0 - 0.72 * dropletPhase)
        let scaleY: CGFloat = isVerticalRail ? (1.0 - 0.72 * dropletPhase) : (1.0 - 0.22 * dropletPhase)

        let content = Group {
            if isVerticalRail {
                VStack(spacing: 4) {
                    dragGrip
                    Divider().frame(width: 18).opacity(0.26)
                    ForEach(pages) { page in railIconButton(page) }
                }
            } else {
                HStack(spacing: 4) {
                    dragGrip
                    Divider().frame(height: 18).opacity(0.26)
                    ForEach(pages) { page in railIconButton(page) }
                }
            }
        }
        .opacity(iconsFade)
        .scaleEffect(1.0 - 0.18 * dropletPhase)
        .padding(.horizontal, layoutPaddingH)
        .padding(.vertical, layoutPaddingV)
        .background(FloatingDockGlassSurface(cornerRadius: 20 + 18 * dropletPhase, scheme: resolvedScheme))
        .overlay {
            FloatingDockCompletionPrismGlow(cornerRadius: 20 + 18 * dropletPhase, active: agentCompletionGlow && dropProgress < 0.15)
        }
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.36 : 0.14) * (1.0 - Double(dropletPhase) * 0.6)), radius: 14, x: 0, y: 4)
        .scaleEffect(x: scaleX, y: scaleY, anchor: .center)
        .opacity(1.0 - Double(dropletPhase) * 0.88)

        return ZStack {
            content
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: HarborFloatingDockAnchorsPreferenceKey.self,
                            value: HarborFloatingDockAnchors(
                                rail: proxy.frame(in: .named(HarborFloatingDockCoordinateSpace.name))
                            )
                        )
                    }
                )

            // 靠近顶部刘海时，浮窗栏慢慢融缩为一颗晶莹微发光的液态玻璃水珠
            if dropProgress > 0.04 {
                let dropScale = 0.62 + 0.42 * dropletPhase
                let isPrimed = state.notchDragStage.isPrimed
                ZStack {
                    if #available(macOS 26.0, *) {
                        Color.clear
                            .glassEffect(.clear, in: Capsule(style: .continuous))
                    }
                    Capsule(style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(isPrimed ? 0.56 : 0.38),
                                    Color(red: 0.64, green: 0.88, blue: 1.0).opacity(isPrimed ? 0.36 : 0.22),
                                    Color.black.opacity(0.28),
                                ],
                                center: UnitPoint(x: 0.38, y: 0.28),
                                startRadius: 2,
                                endRadius: 24
                            )
                        )
                    // 水珠表面镜面高光点
                    Ellipse()
                        .fill(Color.white.opacity(isPrimed ? 0.82 : 0.58))
                        .frame(width: 10, height: 5.5)
                        .offset(x: -5, y: -7)
                        .blur(radius: 1.0)
                }
                .frame(width: 30 - 4 * dropletPhase, height: 32 + 6 * dropletPhase)
                .clipShape(Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isPrimed ? 0.92 : 0.65),
                                    Color(red: 0.62, green: 0.88, blue: 1.0).opacity(isPrimed ? 0.72 : 0.42),
                                    Color.white.opacity(0.18),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: isPrimed ? 1.25 : 0.95
                        )
                }
                .shadow(color: Color(red: 0.58, green: 0.86, blue: 1.0).opacity(isPrimed ? 0.52 : 0.28 * Double(dropletPhase)), radius: isPrimed ? 14 : 9)
                .scaleEffect(dropScale)
                .offset(y: -4 * dropletPhase)
                .opacity(Double(min(1.0, max(0.0, (dropletPhase - 0.14) / 0.86))))
                .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: state.notchDragStage)
    }

    private var utilityButtonsVertical: some View {
        VStack(spacing: 4) {
            pinButton
            switchNotchButton
            settingsButton
        }
    }

    private var utilityButtonsHorizontal: some View {
        HStack(spacing: 4) {
            pinButton
            switchNotchButton
            settingsButton
        }
    }

    private func morphGlyph(for page: NotchPage, isCopied: Bool = false) -> HarborMorphGlyph {
        switch page {
        case .music: return .music
        case .shelf: return .tray
        case .clipboard: return isCopied ? .check : .clipboard
        case .agent: return .terminal
        case .calendar: return .calendar
        }
    }

    private var pinButton: some View {
        Button {
            utilClickPulses["pin", default: 0] += 1
            onTogglePin()
        } label: {
            HarborAnimatedIcon(
                kind: state.isPinned ? .pinOff : .pin,
                tint: state.isPinned ? Color.primary : Color.secondary,
                size: 12,
                trigger: utilClickPulses["pin", default: 0]
            )
            .frame(width: 26, height: 22)
            .background(
                state.isPinned
                    ? Color.primary.opacity(resolvedScheme == .dark ? 0.18 : 0.12)
                    : Color.primary.opacity(0.001),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(state.isPinned ? "取消固定" : "固定保持展开")
    }

    private var switchNotchButton: some View {
        Button {
            utilClickPulses["dock", default: 0] += 1
            onSwitchToNotch()
        } label: {
            HarborAnimatedIcon(
                kind: .dock,
                tint: Color.secondary,
                size: 12,
                trigger: utilClickPulses["dock", default: 0]
            )
            .frame(width: 26, height: 22)
            .background(Color.primary.opacity(0.001), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("切换为刘海形态（自动关闭原生灵动岛）")
    }

    private var settingsButton: some View {
        Button {
            utilClickPulses["settings", default: 0] += 1
            SettingsWindowController.shared.showWindow()
        } label: {
            HarborAnimatedIcon(
                kind: .settings,
                tint: Color.secondary,
                size: 12.5,
                trigger: utilClickPulses["settings", default: 0]
            )
            .frame(width: 26, height: 22)
            .background(Color.primary.opacity(0.001), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("打开设置")
    }

    private var dragGrip: some View {
        Group {
            if isVerticalRail {
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 14, height: 3.5)
                    .padding(.vertical, 3)
            } else {
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 3.5, height: 14)
                    .padding(.horizontal, 3)
            }
        }
        .contentShape(Rectangle())
        .help("按住可拖动到屏幕四边自动吸附")
    }

    private func animatedKind(for page: NotchPage, isCopied: Bool) -> HarborAnimatedIconKind {
        switch page {
        case .music: return .music
        case .shelf: return .tray
        case .clipboard: return .clipboard
        case .agent: return .terminal
        case .calendar: return .calendar
        }
    }

    @ViewBuilder
    private func railIconButton(_ page: NotchPage) -> some View {
        let isActive = state.isExpanded && state.activePage == page
        let isHovered = state.hoveredPage == page
        let isShelfDragCue = page == .shelf && state.isExternalFileDragging && !state.isExpanded
        let liveAgents = activities.activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }

        Button {
            railClickPulses[page, default: 0] += 1
            onClickPage(page)
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if page == .agent, let leadAgent = liveAgents.first {
                        AgentHUDDynamicQuotaAvatar(
                            brand: NativeIslandAgentBrand(source: leadAgent.source),
                            size: 20,
                            showRing: false,
                            subscriptCount: liveAgents.count
                        )
                    } else {
                        HarborAnimatedIcon(
                            kind: animatedKind(for: page, isCopied: page == .clipboard && state.clipboardJustCopied),
                            tint: (isActive || isShelfDragCue) ? Color.primary : Color.primary.opacity(isHovered ? 0.96 : 0.72),
                            size: 14,
                            trigger: railClickPulses[page, default: 0]
                        )
                    }
                }
                .frame(width: 29, height: 29)
                .background(
                    RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                        .fill((isActive || isShelfDragCue)
                              ? Color.primary.opacity(resolvedScheme == .dark ? 0.24 : 0.14)
                              : (isHovered ? Color.primary.opacity(0.09) : Color.clear))
                )
                .overlay {
                    if isShelfDragCue {
                        RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.55), lineWidth: 1.0)
                    }
                }
                .scaleEffect(isShelfDragCue ? 1.08 : (isHovered && !isActive ? 1.06 : 1.0))
                .animation(HarborMotion.micro, value: isHovered)
                .animation(HarborMotion.snappy, value: isShelfDragCue)

                // 非 Agent 图标状态全部使用简约黑白徽章/打勾，绝不用彩色圆点
                if page == .clipboard && state.clipboardJustCopied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(resolvedScheme == .dark ? Color.black : Color.white)
                        .padding(2.5)
                        .background(Circle().fill(Color.primary))
                        .offset(x: 1, y: -1)
                } else if page == .shelf && shelfStore.hasFileItems {
                    Circle()
                        .fill(Color.primary.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .offset(x: -2, y: 2)
                } else if page == .music && musicManager.isPlaying {
                    Circle()
                        .fill(Color.primary.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .offset(x: -2, y: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { onHoverPage(page) }
        }
        .help(page.title)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: HarborFloatingDockAnchorsPreferenceKey.self,
                    value: HarborFloatingDockAnchors(
                        icons: [page: proxy.frame(in: .named(HarborFloatingDockCoordinateSpace.name))]
                    )
                )
            }
        )
    }

    // MARK: - 悬停一阶：Agent HUD 风格简略信息条（点击才展开完整窗口）

    @ViewBuilder
    private func hoverPreviewPill(for page: NotchPage) -> some View {
        let transitionAnchor: UnitPoint = switch state.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        let pillSize = HarborFloatingDockController.shared.previewPillSize(for: page)
        let corner: CGFloat = pillSize.height > 48 ? 16 : 18

        Button(action: onClickPreview) {
            hoverPreviewContent(for: page)
                .padding(.horizontal, 12)
                .padding(.vertical, pillSize.height > 48 ? 9 : 0)
                .frame(width: pillSize.width, height: pillSize.height, alignment: .leading)
                .clipped()
                .background(FloatingDockGlassSurface(cornerRadius: corner, scheme: resolvedScheme))
                .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.34 : 0.14)), radius: 14, x: 0, y: 4)
        }
        .buttonStyle(.plain)
        .frame(width: pillSize.width, height: pillSize.height)
        .id(page)
        .transition(
            reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: transitionAnchor)),
                removal: .opacity.combined(with: .scale(scale: 0.96, anchor: transitionAnchor))
            )
        )
    }

    @ViewBuilder
    private func hoverPreviewContent(for page: NotchPage) -> some View {
        switch page {
        case .agent:
            let now = Date().timeIntervalSince1970
            let hasAgy = activities.agentUsage.contains { $0.id == "antigravity" && $0.showsQuotaRings }
            let quotaEntries: [(provider: AgentProviderUsage, remaining: Double)] = activities.agentUsage.compactMap { p in
                guard p.showsQuotaRings else { return nil }
                if p.id == "gemini" && hasAgy { return nil }
                let current = p.windows.filter { p.isCurrent($0, at: now) }
                let hero = current.first(where: { $0.windowMinutes == 10_080 && !AgentProviderUsage.isClaudeGPTWindow($0) })
                    ?? current.first(where: { $0.windowMinutes == 10_080 })
                    ?? current.first(where: { $0.windowMinutes == 300 })
                    ?? current.first
                guard let rem = hero?.remaining else { return nil }
                return (p, rem)
            }
            let liveAgents = activities.activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }
            VStack(alignment: .leading, spacing: 7) {
                if let lead = liveAgents.first {
                    let brand = NativeIslandAgentBrand(source: lead.source)
                    let resolvedTitle: String = {
                        if let st = lead.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !st.isEmpty {
                            return st
                        }
                        if let convID = lead.conversationID, !convID.isEmpty,
                           let matched = activities.agentSessions.first(where: {
                               $0.conversationID == convID && ($0.sessionTitle?.isEmpty == false)
                           })?.sessionTitle {
                            return matched
                        }
                        let det = lead.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                        let generic = Set(["project", "本地会话", "最近会话"])
                        if !det.isEmpty && !generic.contains(det.lowercased()) {
                            return det
                        }
                        if let tool = lead.progress?.lastTool, !tool.isEmpty {
                            return tool
                        }
                        return "\(brand.shortBrandTitle) · \(lead.agentCurrentAction)"
                    }()
                    let toolLabel: String? = {
                        if let tool = lead.progress?.lastTool?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !tool.isEmpty, tool != resolvedTitle {
                            return tool
                        }
                        let det = lead.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                        let generic = Set(["project", "本地会话", "最近会话"])
                        if !det.isEmpty && !generic.contains(det.lowercased()) && det != resolvedTitle {
                            return det
                        }
                        return nil
                    }()
                    HStack(spacing: 6) {
                        AgentHUDDynamicQuotaAvatar(brand: brand, size: 18, showRing: false, subscriptCount: liveAgents.count)
                        Text(brand.shortBrandTitle)
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.primary)
                        Text(lead.agentCurrentAction)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.84))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.10), in: Capsule(style: .continuous))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if liveAgents.count > 1 {
                            Text("\(liveAgents.count) 运行")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: lead.progress?.islandPhase == .runningTool ? "terminal" : "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(resolvedTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.92))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let toolLabel {
                            Text(toolLabel)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if liveAgents.count > 1 {
                        HStack(spacing: 6) {
                            ForEach(Array(liveAgents.dropFirst().prefix(2)), id: \.id) { other in
                                let ob = NativeIslandAgentBrand(source: other.source)
                                HStack(spacing: 4) {
                                    AgentHUDDynamicQuotaAvatar(brand: ob, size: 13, showRing: false)
                                    Text("\(ob.shortBrandTitle) · \(other.agentCurrentAction)")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                            }
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Agent 待命")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 4)
                        Text(activities.agentSessions.isEmpty ? "暂无近期会话" : "最近 \(activities.agentSessions.count) 条")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    if !quotaEntries.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(quotaEntries.prefix(3)), id: \.provider.id) { item in
                                let brand = NativeIslandAgentBrand(source: item.provider.id)
                                let frac = min(1.0, max(0.0, item.remaining / 100.0))
                                let compactLabel: String = {
                                    switch item.provider.id {
                                    case "antigravity": return "AGY"
                                    case "deepseek": return "DS"
                                    default: return brand.shortBrandTitle
                                    }
                                }()
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 3.5) {
                                        AgentHUDDynamicQuotaAvatar(brand: brand, size: 13, showRing: false)
                                        Text(compactLabel)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.82)
                                        Spacer(minLength: 2)
                                        Text("\(Int(item.remaining.rounded()))%")
                                            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.primary.opacity(0.14))
                                            Capsule().fill(Color.primary.opacity(0.82))
                                                .frame(width: max(4, geo.size.width * frac))
                                        }
                                    }
                                    .frame(height: 3)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    } else {
                        Text("在终端或桌面端发起会话后将自动追踪进度")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .music:
            HStack(spacing: 10) {
                RotatingAlbumDisc(image: musicManager.albumArt, isPlaying: musicManager.isPlaying, showSpindle: true)
                    .frame(width: 48, height: 48)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.7)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(musicManager.songTitle.isEmpty ? "未在播放" : musicManager.songTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(musicManager.songTitle.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        AppleMusicWaveformBars(isPlaying: musicManager.isPlaying, signal: dockMusicSignal)
                    }
                    Text(musicManager.artistName.isEmpty ? (musicManager.isPlaying ? "正在播放" : "点击展开媒体控制") : musicManager.artistName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if musicManager.songDuration > 1 {
                        TimelineView(.animation(minimumInterval: 0.4, paused: !musicManager.isPlaying)) { timeline in
                            let liveElapsed = musicManager.estimatedPlaybackPosition(at: timeline.date)
                            let progress = min(1, max(0, liveElapsed / musicManager.songDuration))
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.14))
                                    Capsule().fill(Color.primary.opacity(0.78))
                                        .frame(width: max(4, geo.size.width * progress))
                                }
                            }
                            .frame(height: 3)
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .shelf:
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: page.symbolName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("文件架")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Text("\(shelfStore.items.count) 项")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if shelfStore.sortedItems.isEmpty {
                    Text("文件架为空 · 拖入文件或点击暂存")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    ForEach(Array(shelfStore.sortedItems.prefix(2)), id: \.id) { item in
                        HStack(spacing: 5) {
                            Image(systemName: { switch item.kind { case .file: return "doc.fill"; case .text: return "doc.text"; case .link: return "link" } }())
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(item.displayName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.90))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .clipboard:
            if state.clipboardJustCopied {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("已复制选中内容")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: 220, alignment: .leading)
            } else if let latest = clipboardStore.items.first {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: page.symbolName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("最近复制 · \(latest.kindLabel)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text("\(clipboardStore.items.count) 条")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    switch latest.kind {
                    case .image(let img):
                        HStack(spacing: 8) {
                            if let thumb = img.thumbnailData, let nsImage = NSImage(data: thumb) {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 64, height: 38)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6)
                                    )
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                if let ocr = img.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty {
                                    Text(ocr.replacingOccurrences(of: "\n", with: " "))
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                } else {
                                    Text("图片 \(img.pixelWidth) × \(img.pixelHeight)")
                                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                Text("点击展开或复制")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    case .text(let txt):
                        Text(txt.text.trimmingCharacters(in: .whitespacesAndNewlines))
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(.primary.opacity(0.92))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    case .files:
                        HStack(spacing: 6) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(latest.fileDisplayNames.joined(separator: "、"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: page.symbolName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("剪贴板暂无记录")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 220, alignment: .leading)
            }

        case .calendar:
            let now = Date()
            let upcoming = calendarManager.events
                .filter { !$0.isAllDay && $0.end > now }
                .sorted { $0.start < $1.start }
            let todayCount = calendarManager.events.filter { Calendar.current.isDateInToday($0.start) }.count
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: page.symbolName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(todayCount > 0 ? "今日 \(todayCount) 项日程" : "日程与天气")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let w = activities.currentWeather {
                        Text(w.detail.isEmpty ? w.title : "\(w.title) · \(w.detail)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                if let event = upcoming.first {
                    HStack(spacing: 6) {
                        Text(event.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(calendarEventTimeTag(event, now: now))
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.84))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    let range = calendarEventRangeText(event)
                    let loc = (event.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(loc.isEmpty ? range : "\(range) · \(loc)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("今日暂无待办日程")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.85))
                    Text("点击查看完整日程与气象详情")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func calendarEventRangeText(_ event: EventModel) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return "\(formatter.string(from: event.start))–\(formatter.string(from: event.end))"
    }

    private func calendarEventTimeTag(_ event: EventModel, now: Date) -> String {
        if event.start <= now {
            return "进行中"
        }
        let mins = Int(ceil(event.start.timeIntervalSince(now) / 60))
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let clock = formatter.string(from: event.start)
        if mins <= 60 {
            return "\(mins)分后 · \(clock)"
        }
        return clock
    }

    private func clipboardSummary(_ entry: ClipboardHistoryEntry) -> String {
        switch entry.kind {
        case .text(let t):
            return t.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        case .image(let img):
            return "图片 \(img.pixelWidth)×\(img.pixelHeight)"
        case .files:
            return entry.fileDisplayNames.first ?? "文件"
        }
    }

    // MARK: - 展开态二阶：点击后展开完整功能窗口（精准内容高度适配 + 统一平滑过渡）

    private var expandedCard: some View {
        let cardSize = HarborFloatingDockController.shared.currentCardSize
        let transitionAnchor: UnitPoint = switch state.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        let slideOffset: CGSize = switch state.edge {
        case .left: CGSize(width: -12, height: 0)
        case .right: CGSize(width: 12, height: 0)
        case .top: CGSize(width: 0, height: -12)
        case .bottom: CGSize(width: 0, height: 12)
        }

        let contentViewportH = max(84, cardSize.height - 46)
        let showsHeaderTitle = state.activePage != .clipboard && state.activePage != .agent

        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                if showsHeaderTitle {
                    HStack(spacing: 5) {
                        Image(systemName: state.activePage.symbolName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(state.activePage.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.86))
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    pinButton
                    switchNotchButton
                    settingsButton
                }
            }
            .frame(height: 20)
            .padding(.horizontal, 2)

            NotchPageContent(
                page: state.activePage,
                albumArtNamespace: albumArtNamespace,
                viewportHeight: contentViewportH,
                previewColorScheme: resolvedScheme,
                selectedID: Binding(
                    get: { vm.selectedAgentID },
                    set: { id in
                        vm.selectedAgentID = id
                        if let id { activities.lastViewedAgentID = id }
                    }
                ),
                agentHeightChanged: { newH in
                    state.dynamicAgentHeight = newH
                },
                refreshWeather: {
                    state.weatherRefreshRevision += 1
                },
                onClipboardCopy: onClipboardCopy,
                hasUnidentifiedAudio: false
            )
            .frame(maxWidth: .infinity, minHeight: contentViewportH, maxHeight: contentViewportH, alignment: state.activePage == .agent ? .top : .center)
            .clipped()
            .id(state.activePage)
            .transition(.opacity.combined(with: .scale(scale: 0.985)))
        }
        .padding(.horizontal, 13)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(width: cardSize.width, height: cardSize.height, alignment: .top)
        .background(FloatingDockGlassSurface(cornerRadius: CGFloat(dockGlassCornerRadius), scheme: resolvedScheme))
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.38 : 0.16)), radius: 18, x: 0, y: 8)
        .animation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(), value: cardSize)
        .animation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true), value: state.activePage)
        .transition(
            reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.94, anchor: transitionAnchor))
                    .combined(with: .offset(slideOffset)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.96, anchor: transitionAnchor))
                    .combined(with: .offset(slideOffset))
            )
        )
    }

    // MARK: - 真实天气刷新（复用 NotchForecast）

    private func refreshDockWeather(city rawCity: String) async {
        let city = String(rawCity.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !city.isEmpty else {
            activities.setWeather(city: nil)
            return
        }
        activities.beginWeatherRefresh(city: city)
        var location: NotchForecast.Place?
        var warningProvince: String?
        var nextConditionRefresh = Date.distantPast
        while !Task.isCancelled {
            do {
                if location == nil { location = try await NotchForecast.place(named: city) }
                guard let location else {
                    activities.endWeatherRefresh(message: "找不到该城市")
                    return
                }
                let refreshConditions = Date() >= nextConditionRefresh
                async let conditions = refreshConditions ? try? NotchForecast.current(at: location) : nil
                if warningProvince == nil { warningProvince = try? await NotchForecast.warningProvince(for: location) }
                if let warnings = try? await NotchForecast.warnings(at: location, province: warningProvince ?? ""), !Task.isCancelled {
                    let now = Date()
                    let popupIDs = Set(warnings.filter { $0.canPopUp(now: now) }.map { "weather-warning:" + $0.alertid })
                    activities.updateWeatherWarnings(warnings.compactMap { $0.activity() }, popupIDs: popupIDs)
                }
                if refreshConditions && !Task.isCancelled {
                    nextConditionRefresh = Date().addingTimeInterval(900)
                    if let weather = await conditions, !Task.isCancelled {
                        let (condition, symbol) = weather.presentation
                        let summary = "\(condition) · \(weather.temperature.formatted(.number.precision(.fractionLength(0)))) °C"
                        activities.setWeather(city: location.label, summary: summary, symbol: symbol)
                    } else if !Task.isCancelled {
                        activities.endWeatherRefresh(message: "天气更新失败")
                    }
                }
            } catch {
                if Task.isCancelled { return }
                activities.endWeatherRefresh(message: "天气更新失败")
            }
            try? await Task.sleep(for: .seconds(120))
        }
    }
}

#if DEBUG
// DEBUG-only, screenshot-free acceptance against the real AppKit panel and
// SwiftUI anchor reports. Excluded from Release and never runs without the
// explicit --floating-dock-acceptance launch argument.
@MainActor
extension HarborFloatingDockController {
    func runFloatingDockAcceptance() async {
        let originalPresentation = Defaults[.harborPresentationMode]
        let originalEdge = Defaults[.floatingDockEdge]
        let originalOffset = Defaults[.floatingDockOffsetRatio]
        let originalAutoHide = Defaults[.floatingDockAutoHide]
        let originalScreen = Defaults[.floatingDockScreenUUID]
        let originalShelf = Defaults[.boringShelf]
        let originalAppearance = Defaults[.appAppearance]
        var lines = ["Notch Harbor floating-dock DEBUG acceptance", "physicalScreens=\(NSScreen.screens.count)"]
        var failures = 0

        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            let passed = condition()
            lines.append("\(passed ? "PASS" : "FAIL") \(name)")
            if !passed { failures += 1 }
        }

        func near(_ lhs: CGFloat, _ rhs: CGFloat, tolerance: CGFloat = 1) -> Bool {
            abs(lhs - rhs) <= tolerance
        }

        func settle(_ seconds: Double = 0.18) async {
            CATransaction.flush()
            hostingController?.view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .seconds(seconds))
            CATransaction.flush()
            hostingController?.view.layoutSubtreeIfNeeded()
        }

        Defaults[.harborPresentationMode] = .floatingDock
        Defaults[.floatingDockAutoHide] = false
        Defaults[.floatingDockOffsetRatio] = 0.5
        Defaults[.boringShelf] = true
        start(animated: false)
        await settle(0.35)
        check(isStarted && panel != nil, "real floating panel starts")
        check(availablePages.count == 5, "Agent/music/clipboard/shelf/calendar pages are all available")

        let edges: [HarborFloatingDockEdge] = [.left, .right, .top, .bottom]
        for screen in NSScreen.screens {
            if let uuid = screen.displayUUID { Defaults[.floatingDockScreenUUID] = uuid }
            lines.append("SCREEN \(screen.localizedName) frame=\(NSStringFromRect(screen.frame)) visible=\(NSStringFromRect(screen.visibleFrame))")
            for edge in edges {
                Defaults[.floatingDockEdge] = edge
                state.edge = edge
                state.phase = .rail
                state.hoveredPage = nil
                repositionPanel(animated: false)
                await settle()
                let vertical = edge == .left || edge == .right

                for page in availablePages {
                    guard let icon = state.anchors.icons[page].flatMap(screenRect(forViewRect:)) else {
                        check(false, "\(edge)/\(page) reports a real icon anchor")
                        continue
                    }
                    let iconPoint = CGPoint(x: icon.midX, y: icon.midY)
                    check(self.page(at: iconPoint) == page, "\(edge)/\(page) exact icon hit")
                    evaluatePointerState(at: iconPoint)
                    await settle(0.14)
                    check(state.phase == .preview && state.hoveredPage == page, "\(edge)/\(page) hover selects only its own preview")
                    let pill = previewPillScreenRect()
                    check(near(pill.width, 240, tolerance: 0.01) && near(pill.height, 36, tolerance: 0.01), "\(edge)/\(page) preview is 240x36")
                    if vertical {
                        let expected = HarborDockGeometry.clampedCenter(icon.midY, length: 36, visible: screen.visibleFrame, vertical: true)
                        check(near(pill.midY, expected), "\(edge)/\(page) vertical icon/pill centre error <= 1pt")
                    } else {
                        let expected = HarborDockGeometry.clampedCenter(icon.midX, length: 240, visible: screen.visibleFrame, vertical: false)
                        check(near(pill.midX, expected), "\(edge)/\(page) horizontal icon/pill centre error <= 1pt")
                    }

                    clickIcon(for: page)
                    await settle(0.28)
                    check(state.phase == .expanded && state.activePage == page, "\(edge)/\(page) expands the correct functional page")
                    let card = activeCardSize(in: screen.visibleFrame)
                    check(card.width >= 340 && card.height >= 104, "\(edge)/\(page) expanded content has a valid live layout")
                    collapseToRail(force: true)
                    await settle(0.25)
                    check(state.phase == .rail && state.hoveredPage == nil, "\(edge)/\(page) closes without a stale preview")
                }

                evaluatePointerState(at: CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
                await settle(0.42)
                check(state.phase == .rail && state.hoveredPage == nil, "\(edge) fast leave leaves no residual page")
            }
        }

        // Two adjacent display frames exercise safe clamping across a virtual
        // multi-display topology without pretending a second physical screen.
        let virtualDisplays = [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: 1440, y: -300, width: 1920, height: 1080),
        ]
        for (index, visible) in virtualDisplays.enumerated() {
            let x = HarborDockGeometry.clampedCenter(visible.minX, length: 240, visible: visible, vertical: false)
            let y = HarborDockGeometry.clampedCenter(visible.maxY, length: 36, visible: visible, vertical: true)
            check(x - 120 >= visible.minX && x + 120 <= visible.maxX, "virtual display \(index + 1) horizontal safe-area clamp")
            check(y - 18 >= visible.minY && y + 18 <= visible.maxY, "virtual display \(index + 1) vertical safe-area clamp")
        }

        for appearance in [HarborAppearance.light, .dark, .system] {
            Defaults[.appAppearance] = appearance
            if let panel { applyAppearance(to: panel) }
            await settle(0.08)
            check(panel?.isVisible == true, "\(appearance) appearance keeps the panel usable")
        }

        Defaults[.floatingDockEdge] = .top
        state.edge = .top
        state.phase = .rail
        repositionPanel(animated: false)
        await settle()
        guard let screen = panel?.screen ?? NSScreen.main else {
            lines.append("FAIL no screen for notch handoff")
            failures += 1
            stop(animated: false)
            Defaults[.harborPresentationMode] = originalPresentation
            Defaults[.floatingDockEdge] = originalEdge
            Defaults[.floatingDockOffsetRatio] = originalOffset
            Defaults[.floatingDockAutoHide] = originalAutoHide
            Defaults[.floatingDockScreenUUID] = originalScreen
            Defaults[.boringShelf] = originalShelf
            Defaults[.appAppearance] = originalAppearance
            try? lines.joined(separator: "\n").write(toFile: "/tmp/notchharbor-ui-acceptance.log", atomically: true, encoding: .utf8)
            exit(1)
        }
        let notch = physicalNotchRect(for: screen).insetBy(dx: -6, dy: -6)
        let restingFrame = panel?.frame ?? .zero
        let restingEdge = state.edge

        for cycle in 1...20 {
            state.isDraggingDock = true
            dragStartSnapshot = (frame: restingFrame, edge: restingEdge)
            state.notchDragStage = .inactive
            state.notchDragStage = evaluatedNotchDragStage(distance: 96)
            showNotchDropPreview(state.notchDragStage, on: screen, notchRect: notch)
            check(state.notchDragStage != .inactive, "drag cycle \(cycle) enters approach preview")
            state.notchDragStage = evaluatedNotchDragStage(distance: 40)
            showNotchDropPreview(state.notchDragStage, on: screen, notchRect: notch)
            await settle(0.04)
            check(state.notchDragStage.isPrimed && notchPreviewPanel?.isVisible == true, "drag cycle \(cycle) shows primed notch preview")
            if let previewFrame = notchPreviewPanel?.frame {
                check(near(previewFrame.midX, notch.midX), "drag cycle \(cycle) preview stays on the physical notch centre")
            } else {
                check(false, "drag cycle \(cycle) has a preview frame")
            }
            for index in availablePages.indices {
                let offset = HarborNotchIconConvergence.offset(index: index, count: availablePages.count, progress: 1, reduceMotion: false)
                check(offset == .zero, "drag cycle \(cycle)/icon \(index + 1) converges to the notch centre")
                let reduced = HarborNotchIconConvergence.offset(index: index, count: availablePages.count, progress: 0.4, reduceMotion: true)
                check(reduced == .zero, "drag cycle \(cycle)/icon \(index + 1) honours reduced motion")
            }
            check(Defaults[.harborPresentationMode] == .floatingDock, "drag cycle \(cycle) does not persist while previewing")
            cancelDragAndRestore()
            await settle(0.32)
            check(!state.isDraggingDock && state.notchDragStage == .inactive, "drag cycle \(cycle) cancel resets state")
            check(near(panel?.frame.minX ?? -1000, restingFrame.minX) && near(panel?.frame.minY ?? -1000, restingFrame.minY), "drag cycle \(cycle) cancel restores the original frame")
            check(notchPreviewPanel?.isVisible != true, "drag cycle \(cycle) cancel leaves no preview panel")
            check(Defaults[.harborPresentationMode] == .floatingDock, "drag cycle \(cycle) cancel never commits notch mode")
        }

        state.isDraggingDock = true
        dragStartSnapshot = (frame: restingFrame, edge: restingEdge)
        state.notchDragStage = .primed
        showNotchDropPreview(.primed, on: screen, notchRect: notch)
        commitNotchDrop()
        check(Defaults[.harborPresentationMode] == .notch, "release inside the confirm zone commits notch mode once")
        check(!state.isDraggingDock && notchPreviewPanel?.isVisible != true, "committed handoff leaves no drag or preview residue")
        Defaults[.harborPresentationMode] = .floatingDock

        stop(animated: false)
        check(panel == nil && notchPreviewPanel == nil, "stop tears down both real panels")
        check(globalPointerMonitor == nil && localPointerMonitor == nil && keyDownMonitor == nil, "stop cancels global/local event monitors")
        check(hoverPreviewTask == nil && hoverLeaveTask == nil && autoTuckTask == nil, "stop cancels hover and tuck timers")

        Defaults[.harborPresentationMode] = originalPresentation
        Defaults[.floatingDockEdge] = originalEdge
        Defaults[.floatingDockOffsetRatio] = originalOffset
        Defaults[.floatingDockAutoHide] = originalAutoHide
        Defaults[.floatingDockScreenUUID] = originalScreen
        Defaults[.boringShelf] = originalShelf
        Defaults[.appAppearance] = originalAppearance
        lines.append("RESULT \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        let report = lines.joined(separator: "\n") + "\n"
        try? report.write(toFile: "/tmp/notchharbor-ui-acceptance.log", atomically: true, encoding: .utf8)
        print(report)
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
