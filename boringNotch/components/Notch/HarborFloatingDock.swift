import AppKit
import Combine
import Defaults
import QuartzCore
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

enum HarborDockDragForm: Equatable {
    case dock
    case droplet
    case edgePreview(HarborFloatingDockEdge)
    case notchMerge
}

@MainActor
final class HarborFloatingDockState: ObservableObject {
    @Published var phase: HarborFloatingDockPhase = Defaults[.floatingDockAutoHide] ? .tucked : .rail
    @Published var isPinned: Bool = false
    @Published var isDraggingDock: Bool = false
    @Published var dragForm: HarborDockDragForm = .dock
    @Published var activePage: NotchPage = .agent
    @Published var edge: HarborFloatingDockEdge = Defaults[.floatingDockEdge]
    @Published var dynamicAgentHeight: CGFloat = 0
    @Published var hoveredPage: NotchPage? = nil
    @Published var weatherRefreshRevision: Int = 0
    @Published var clipboardJustCopied: Bool = false
    @Published fileprivate var anchors = HarborFloatingDockAnchors()
    @Published var notchDragStage: HarborNotchDragStage = .inactive
    @Published var notchPreviewSize: CGSize = CGSize(width: 200, height: 32)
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

    /// 允许拖拽期间突破菜单栏顶部默认约束，松手后再用弹性动画柔和回落到菜单栏下方
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    private var mouseDownScreen: NSPoint?
    private var panelStartOrigin: NSPoint = .zero
    private var didDrag: Bool = false

    func resetDragTracking() {
        didDrag = false
        mouseDownScreen = nil
    }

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
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                if didDrag, let controller {
                    didDrag = false
                    mouseDownScreen = nil
                    controller.finishDragAndSnap()
                } else {
                    didDrag = false
                    mouseDownScreen = nil
                }
                return
            }
            if let down = mouseDownScreen, let controller {
                let cur = NSEvent.mouseLocation
                let dx = cur.x - down.x
                let dy = cur.y - down.y
                if didDrag || hypot(dx, dy) >= 4.0 {
                    didDrag = true
                    controller.updateDragAtCursor(cur)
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

// MARK: - 轻量纯 AppKit / CALayer 拖拽水滴代理（与重型 SwiftUI 面板/模式切换完全解耦）

private enum HarborDragProxyStage: Equatable {
    case droplet
    case edge(HarborFloatingDockEdge)
    case notchMerge
}

/// 保持活跃液态玻璃光学折射的轻量无焦点面板（避免 macOS 26 将 .nonactivatingPanel 退化成雾蒙蒙的毛玻璃灰底）
private final class HarborActiveGlassPanel: NSPanel {
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc var _hasKeyAppearance: Bool { true }
    @objc var _hasActiveAppearance: Bool { true }
    @objc var _hasMainAppearance: Bool { true }
    @objc var _hasActiveControls: Bool { true }
    @objc var _hasActiveAppearanceIgnoringKeyFocus: Bool { true }
}

@MainActor
private final class HarborDragDropletProxyPanel: NSPanel {
    private static let canvasSize = CGSize(width: 116, height: 116)
    private static let bodyDiameter: CGFloat = 58

    /// 强制活跃外观，确保 macOS 26 NSGlassEffectView(.clear) 始终输出真液态玻璃实时光学折射而非失活毛玻璃
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc var _hasKeyAppearance: Bool { true }
    @objc var _hasActiveAppearance: Bool { true }
    @objc var _hasMainAppearance: Bool { true }
    @objc var _hasActiveControls: Bool { true }
    @objc var _hasActiveAppearanceIgnoringKeyFocus: Bool { true }

    private let dropletHostView = NSView()
    private let rimLayer = CALayer()
    private let symbolView = NSImageView()
    private var currentStage: HarborDragProxyStage = .droplet
    private var baseStageScale: CGFloat = 1.0
    private var lastMovePoint: NSPoint?
    private var lastMoveTime: CFTimeInterval = 0
    private var settleWorkItem: DispatchWorkItem?
    private var animationToken = UUID()

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.canvasSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let root = NSView(frame: NSRect(origin: .zero, size: Self.canvasSize))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.layer?.masksToBounds = false
        contentView = root

        let mid = Self.canvasSize.width / 2
        let d = Self.bodyDiameter
        let half = d / 2

        // 纯净通透液态玻璃水珠容器：背后无暗色底衬、表面无乳白遮罩，完全交由 macOS 26 NSGlassEffectView(.clear) 渲染真实透镜折射
        dropletHostView.frame = NSRect(x: mid - half, y: mid - half, width: d, height: d)
        dropletHostView.wantsLayer = true
        dropletHostView.layer?.backgroundColor = NSColor.clear.cgColor
        dropletHostView.layer?.masksToBounds = false
        root.addSubview(dropletHostView)

        symbolView.frame = NSRect(x: half - 12, y: half - 12, width: 24, height: 24)
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.contentTintColor = .white

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: dropletHostView.bounds)
            glassView.autoresizingMask = [.width, .height]
            glassView.style = .clear
            glassView.cornerRadius = half
            glassView.tintColor = nil
            let glassContent = NSView(frame: glassView.bounds)
            glassContent.autoresizingMask = [.width, .height]
            glassContent.wantsLayer = true
            glassContent.layer?.backgroundColor = NSColor.clear.cgColor
            glassContent.addSubview(symbolView)
            glassView.contentView = glassContent
            dropletHostView.addSubview(glassView)
        } else {
            let blurView = NSVisualEffectView(frame: dropletHostView.bounds)
            blurView.autoresizingMask = [.width, .height]
            blurView.material = .hudWindow
            blurView.blendingMode = .behindWindow
            blurView.state = .active
            blurView.wantsLayer = true
            blurView.layer?.cornerRadius = half
            blurView.layer?.masksToBounds = true
            dropletHostView.addSubview(blurView)
            dropletHostView.addSubview(symbolView)
        }

        // 仅在融入刘海高亮提示时显示极细青白光环，常态保持 0 边框以保留原生液态玻璃折射边
        rimLayer.frame = dropletHostView.bounds
        rimLayer.cornerRadius = half
        rimLayer.borderWidth = 0
        rimLayer.borderColor = NSColor.clear.cgColor
        dropletHostView.layer?.addSublayer(rimLayer)

        applyStageAppearance(.droplet, force: true)
    }

    private func centeredTransform(_ inner: CATransform3D) -> CATransform3D {
        let half = Self.bodyDiameter / 2
        let toOrigin = CATransform3DMakeTranslation(-half, -half, 0)
        let back = CATransform3DMakeTranslation(half, half, 0)
        return CATransform3DConcat(CATransform3DConcat(toOrigin, inner), back)
    }

    private func setDropletTransform(_ inner: CATransform3D, duration: CFTimeInterval, spring: Bool = false) {
        guard let layer = dropletHostView.layer else { return }
        let target = centeredTransform(inner)
        if spring && duration > 0 {
            let anim = CASpringAnimation(keyPath: "transform")
            anim.fromValue = layer.presentation()?.transform ?? layer.transform
            anim.toValue = target
            anim.mass = 0.72
            anim.stiffness = 280
            anim.damping = 17
            anim.duration = anim.settlingDuration
            layer.transform = target
            layer.add(anim, forKey: "harbor.droplet.fluid")
        } else {
            layer.removeAnimation(forKey: "harbor.droplet.fluid")
            CATransaction.begin()
            if duration <= 0 {
                CATransaction.setDisableActions(true)
            } else {
                CATransaction.setAnimationDuration(duration)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0))
            }
            layer.transform = target
            CATransaction.commit()
        }
    }

    func show(centeredAt screenPoint: NSPoint) {
        animationToken = UUID()
        settleWorkItem?.cancel()
        settleWorkItem = nil
        lastMovePoint = screenPoint
        lastMoveTime = CACurrentMediaTime()
        let origin = NSPoint(x: screenPoint.x - Self.canvasSize.width / 2, y: screenPoint.y - Self.canvasSize.height / 2)
        setFrameOrigin(origin)
        applyStageAppearance(.droplet, force: true)
        setDropletTransform(CATransform3DMakeScale(0.72, 0.72, 1), duration: 0)
        alphaValue = 0
        orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.34, 1.0)
            animator().alphaValue = 1
        }
        setDropletTransform(CATransform3DMakeScale(baseStageScale, baseStageScale, 1), duration: 0.24, spring: true)
    }

    func move(centeredAt screenPoint: NSPoint) {
        let origin = NSPoint(x: screenPoint.x - Self.canvasSize.width / 2, y: screenPoint.y - Self.canvasSize.height / 2)
        setFrameOrigin(origin)

        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = CACurrentMediaTime()
        if let prev = lastMovePoint {
            let dx = screenPoint.x - prev.x
            let dy = screenPoint.y - prev.y
            let dt = max(0.008, now - lastMoveTime)
            let speed = hypot(dx, dy) / dt
            let stretch = min(0.26, max(0, (speed - 110) / 1800))
            if stretch > 0.014 {
                let angle = atan2(dy, dx)
                let sx = baseStageScale * (1.0 + stretch)
                let sy = baseStageScale / (1.0 + stretch * 0.62)
                let rotTo = CATransform3DMakeRotation(-angle, 0, 0, 1)
                let scale = CATransform3DMakeScale(sx, sy, 1)
                let rotBack = CATransform3DMakeRotation(angle, 0, 0, 1)
                let fluid = CATransform3DConcat(CATransform3DConcat(rotTo, scale), rotBack)
                setDropletTransform(fluid, duration: 0.055)
            }
        }
        lastMovePoint = screenPoint
        lastMoveTime = now

        settleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.setDropletTransform(CATransform3DMakeScale(self.baseStageScale, self.baseStageScale, 1), duration: 0.26, spring: true)
        }
        settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065, execute: work)
    }

    func setVisualStage(_ stage: HarborDragProxyStage) {
        applyStageAppearance(stage, force: false)
    }

    private func applyStageAppearance(_ stage: HarborDragProxyStage, force: Bool) {
        guard force || stage != currentStage else { return }
        currentStage = stage
        let symbolName: String?
        let rimColor: NSColor
        let rimWidth: CGFloat
        let scale: CGFloat
        switch stage {
        case .droplet:
            // 纯净液态玻璃水珠，不贴任何水滴图标/emoji，也无额外描边干扰原生折射
            symbolName = nil
            rimColor = .clear
            rimWidth = 0
            scale = 1.0
        case .notchMerge:
            symbolName = "arrow.up.to.line.compact"
            rimColor = NSColor(calibratedRed: 0.62, green: 0.92, blue: 1.0, alpha: 0.82)
            rimWidth = 1.35
            scale = 1.10
        case .edge(let edge):
            switch edge {
            case .left: symbolName = "sidebar.left"
            case .right: symbolName = "sidebar.right"
            case .top: symbolName = "dock.arrow.up.rectangle"
            case .bottom: symbolName = "dock.arrow.down.rectangle"
            }
            rimColor = .clear
            rimWidth = 0
            scale = 1.03
        }
        baseStageScale = scale
        if let symbolName {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            symbolView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            symbolView.isHidden = false
        } else {
            symbolView.image = nil
            symbolView.isHidden = true
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(force ? 0 : 0.14)
        rimLayer.borderColor = rimColor.cgColor
        rimLayer.borderWidth = rimWidth
        CATransaction.commit()
        setDropletTransform(CATransform3DMakeScale(scale, scale, 1), duration: force ? 0 : 0.22, spring: !force)
    }

    func animateMergeIntoNotch(targetCenter: NSPoint, completion: @escaping @MainActor @Sendable () -> Void) {
        let token = UUID()
        animationToken = token
        settleWorkItem?.cancel()
        settleWorkItem = nil
        let targetOrigin = NSPoint(x: targetCenter.x - Self.canvasSize.width / 2, y: targetCenter.y - Self.canvasSize.height / 2)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion else {
            dismissImmediately()
            completion()
            return
        }
        // 融入刘海时纵向拉长并液化收缩，呈现真实水滴被吸入刘海的质感
        setDropletTransform(CATransform3DMakeScale(0.24, 0.34, 1), duration: 0.19)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.19
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.34, 0.0, 0.22, 1.0)
            animator().setFrameOrigin(targetOrigin)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.animationToken == token else { return }
                self.dismissImmediately()
                completion()
            }
        })
    }

    func animateSnapToPoint(_ targetCenter: NSPoint, completion: @escaping @MainActor @Sendable () -> Void) {
        let token = UUID()
        animationToken = token
        settleWorkItem?.cancel()
        settleWorkItem = nil
        let targetOrigin = NSPoint(x: targetCenter.x - Self.canvasSize.width / 2, y: targetCenter.y - Self.canvasSize.height / 2)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion else {
            dismissImmediately()
            completion()
            return
        }
        setDropletTransform(CATransform3DMakeScale(0.58, 0.58, 1), duration: 0.14)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            animator().setFrameOrigin(targetOrigin)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.animationToken == token else { return }
                self.dismissImmediately()
                completion()
            }
        })
    }

    func dismissImmediately() {
        animationToken = UUID()
        settleWorkItem?.cancel()
        settleWorkItem = nil
        lastMovePoint = nil
        orderOut(nil)
        alphaValue = 1
        setDropletTransform(CATransform3DIdentity, duration: 0)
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
    private var programmaticOpenGraceUntil: Date = .distantPast
    private var awaitingPointerEntryAfterOpen: Bool = false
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
    private var dragProxyPanel: HarborDragDropletProxyPanel?
    private var dragProxyStage: HarborDragProxyStage = .droplet
    private var isDragFromNotch: Bool = false
    private(set) var isDetachingFromNotch: Bool = false
    private var suppressNotchPreviewUntilMovedAway: Bool = false
    private var externalDragGlobalMonitor: Any?
    private var externalDragLocalMonitor: Any?
    private var dockDragSafetyGlobalMonitor: Any?
    private var dockDragSafetyLocalMonitor: Any?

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
        state.phase = (Defaults[.floatingDockAutoHide] && !isDetachingFromNotch) ? .tucked : .rail
        state.dragForm = isDetachingFromNotch ? .droplet : .dock
        state.hoveredPage = nil
        state.notchDragStage = .inactive
        floatingVM.close(allowDuringGuide: true)

        ensurePanel()
        repositionPanel(animated: false)
        installMonitors()
        bindPreferences()

        if let panel {
            if animated {
                let targetOrigin = panel.frame.origin
                let entryOffset: NSPoint = switch state.edge {
                case .left: NSPoint(x: -44, y: 24)
                case .right: NSPoint(x: 44, y: 24)
                case .top: NSPoint(x: 0, y: 32)
                case .bottom: NSPoint(x: 0, y: -32)
                }
                panel.setFrameOrigin(NSPoint(x: targetOrigin.x + entryOffset.x, y: targetOrigin.y + entryOffset.y))
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                panel.layoutIfNeeded()
                DispatchQueue.main.async { [weak self, weak panel] in
                    guard let self, let panel, self.isStarted, self.panel === panel else { return }
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.26
                        ctx.allowsImplicitAnimation = true
                        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                        panel.animator().alphaValue = 1
                        panel.animator().setFrameOrigin(targetOrigin)
                    }
                }
            } else {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            }
        }
    }

    func stop(animated: Bool = true, completion: (@MainActor @Sendable () -> Void)? = nil) {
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

        // 若重型侧边栏面板已在解耦水滴融合阶段隐藏，直接静默卸载，避免二次动画卡顿
        if animated && activePanel.alphaValue > 0.02 {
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
            let notchPullX = (screen.frame.midX - activePanel.frame.midX) * 0.42
            let notchPullY = min(140, max(48, screen.frame.maxY - activePanel.frame.maxY + 48))
            let targetOrigin = NSPoint(x: activePanel.frame.origin.x + notchPullX, y: activePanel.frame.origin.y + notchPullY)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.0, 0.18, 1.0)
                activePanel.animator().alphaValue = 0
                activePanel.animator().setFrameOrigin(targetOrigin)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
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
        dragProxyPanel?.dismissImmediately()
        notchPreviewPanel?.orderOut(nil)
        notchPreviewPanel?.contentViewController = nil
        notchPreviewPanel = nil
        notchPreviewHost = nil
        state.phase = .rail
        state.isPinned = false
        state.isDraggingDock = false
        state.notchDragStage = .inactive
        state.hoveredPage = nil
        programmaticOpenGraceUntil = .distantPast
        awaitingPointerEntryAfterOpen = false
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
        programmaticOpenGraceUntil = Date().addingTimeInterval(0.65)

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
            if page != .shelf { floatingVM.isShelfExpanded = false }
            expandImmediately()
        }
        awaitingPointerEntryAfterOpen = !expandedScreenRect().insetBy(dx: -18, dy: -18).contains(NSEvent.mouseLocation)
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
                    if page != .shelf { floatingVM.isShelfExpanded = false }
                    page.activate(coordinator: BoringViewCoordinator.shared, activities: UnifiedActivities.shared)
                }
                updatePointerRouting()
            }
        } else {
            state.activePage = page
            state.hoveredPage = page
            if page != .agent { floatingVM.selectedAgentID = nil }
            if page != .clipboard { floatingVM.isClipboardExpanded = false }
            if page != .shelf { floatingVM.isShelfExpanded = false }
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
        if page != .shelf { floatingVM.isShelfExpanded = false }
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
        case .music, .calendar:
            preferredH = unifiedH
        case .shelf:
            preferredH = floatingVM.isShelfExpanded ? 334 : unifiedH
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
        guard let panel, !state.isDraggingDock, !isDetachingFromNotch else { return }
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
            // 顶部停靠在菜单栏下方一点，避免与系统菜单栏冲突
            let topClearance: CGFloat = max(edgeInset, 12)
            origin = NSPoint(
                x: minX + (maxX - minX) * ratio,
                y: visible.maxY - size.height + shadowMargin - topClearance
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
                ctx.duration = 0.36
                // 带轻微液态玻璃过冲回弹的丝滑过渡曲线
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.14, 0.36, 1.0)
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

    // MARK: - 原生 AppKit 轻量水滴代理拖拽（与重型组件/模式切换完全解耦）

    private func ensureDragProxyPanel() -> HarborDragDropletProxyPanel {
        if let existing = dragProxyPanel { return existing }
        let proxy = HarborDragDropletProxyPanel()
        dragProxyPanel = proxy
        return proxy
    }

    private func edgeAnchorPoint(for edge: HarborFloatingDockEdge, ratio: Double, in visible: CGRect) -> NSPoint {
        let env = envelopeSize(for: edge, in: visible)
        let clampedRatio = CGFloat(min(1, max(0, ratio)))
        switch edge {
        case .left:
            let minY = visible.minY + edgeInset
            let span = max(1, visible.height - env.height + shadowMargin * 2 - edgeInset * 2)
            let centerY = minY + clampedRatio * span - shadowMargin + env.height / 2
            return NSPoint(x: visible.minX + 26, y: centerY)
        case .right:
            let minY = visible.minY + edgeInset
            let span = max(1, visible.height - env.height + shadowMargin * 2 - edgeInset * 2)
            let centerY = minY + clampedRatio * span - shadowMargin + env.height / 2
            return NSPoint(x: visible.maxX - 26, y: centerY)
        case .top:
            let minX = visible.minX + edgeInset
            let span = max(1, visible.width - env.width + shadowMargin * 2 - edgeInset * 2)
            let centerX = minX + clampedRatio * span - shadowMargin + env.width / 2
            return NSPoint(x: centerX, y: visible.maxY - 26)
        case .bottom:
            let minX = visible.minX + edgeInset
            let span = max(1, visible.width - env.width + shadowMargin * 2 - edgeInset * 2)
            let centerX = minX + clampedRatio * span - shadowMargin + env.width / 2
            return NSPoint(x: centerX, y: visible.minY + 26)
        }
    }

    /// 从刘海拖出：不立即切换模式、不启动重型侧边栏，仅生成纯 CALayer 轻量水滴代理跟手；待放下后再在落点处切换并浮现侧边栏
    func beginDragFromNotch(at screenPoint: NSPoint) {
        stopExternalNotchDragMonitors()
        stopDockDragSafetyMonitors()
        cancelAllTimers()

        isDetachingFromNotch = true
        isDragFromNotch = true
        suppressNotchPreviewUntilMovedAway = true
        dragStartSnapshot = nil
        dragProxyStage = .droplet
        state.notchDragStage = .inactive
        state.dragForm = .droplet
        state.isDraggingDock = true

        let proxy = ensureDragProxyPanel()
        proxy.show(centeredAt: screenPoint)

        let dragMask: NSEvent.EventTypeMask = [.leftMouseDragged, .mouseMoved, .leftMouseUp, .keyDown]
        let processDragEvent: @MainActor (NSEvent) -> Void = { [weak self] event in
            guard let self, self.isDragFromNotch else { return }
            if event.type == .keyDown && event.keyCode == 53 {
                self.cancelDragAndRestore()
                return
            }
            if event.type == .leftMouseUp || (NSEvent.pressedMouseButtons & 1) == 0 {
                self.finishDragAndSnap()
            } else {
                self.updateDragAtCursor(NSEvent.mouseLocation)
            }
        }
        let handleEvent: (NSEvent) -> Void = { event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { processDragEvent(event) }
            } else {
                DispatchQueue.main.async { processDragEvent(event) }
            }
        }
        externalDragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: dragMask, handler: handleEvent)
        externalDragLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: dragMask) { event in
            handleEvent(event)
            return event
        }
    }

    private func stopExternalNotchDragMonitors() {
        if let externalDragGlobalMonitor { NSEvent.removeMonitor(externalDragGlobalMonitor) }
        if let externalDragLocalMonitor { NSEvent.removeMonitor(externalDragLocalMonitor) }
        externalDragGlobalMonitor = nil
        externalDragLocalMonitor = nil
    }

    private func installDockDragSafetyMonitors() {
        guard dockDragSafetyGlobalMonitor == nil, dockDragSafetyLocalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDragged, .mouseMoved]
        let handleSafety: @MainActor (NSEvent) -> Void = { [weak self] event in
            guard let self, self.state.isDraggingDock, !self.isDragFromNotch else { return }
            if event.type == .leftMouseUp || (NSEvent.pressedMouseButtons & 1) == 0 {
                self.finishDragAndSnap()
            } else {
                self.updateDragAtCursor(NSEvent.mouseLocation)
            }
        }
        let dispatch: (NSEvent) -> Void = { event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { handleSafety(event) }
            } else {
                DispatchQueue.main.async { handleSafety(event) }
            }
        }
        dockDragSafetyGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: dispatch)
        dockDragSafetyLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            dispatch(event)
            return event
        }
    }

    private func stopDockDragSafetyMonitors() {
        if let dockDragSafetyGlobalMonitor { NSEvent.removeMonitor(dockDragSafetyGlobalMonitor) }
        if let dockDragSafetyLocalMonitor { NSEvent.removeMonitor(dockDragSafetyLocalMonitor) }
        dockDragSafetyGlobalMonitor = nil
        dockDragSafetyLocalMonitor = nil
    }

    /// 原生 AppKit 1:1 光标跟手拖拽：拖起瞬间隐藏重型侧边栏面板，全程仅移动 92×92 纯 CALayer 水滴代理，实现 120Hz 零卡顿拖拽
    fileprivate func updateDragAtCursor(_ cursor: NSPoint) {
        if !state.isDraggingDock {
            guard let panel else { return }
            dragStartSnapshot = (frame: panel.frame, edge: state.edge)
            cancelAllTimers()
            state.phase = .rail
            state.hoveredPage = nil
            state.notchDragStage = .inactive
            state.dragForm = .droplet
            state.isDraggingDock = true
            dragProxyStage = .droplet
            floatingVM.close(allowDuringGuide: true)

            // 立即隐身重型 SwiftUI 侧边栏，避免拖拽期间搬运 600×420 玻璃视图造成卡顿
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true

            let proxy = ensureDragProxyPanel()
            proxy.show(centeredAt: cursor)
            installDockDragSafetyMonitors()
        }

        let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? targetScreen()
        let clampedX = min(max(cursor.x, activeScreen.frame.minX + 18), activeScreen.frame.maxX - 18)
        let clampedY = min(max(cursor.y, activeScreen.frame.minY + 18), activeScreen.frame.maxY - 14)
        dragProxyPanel?.move(centeredAt: NSPoint(x: clampedX, y: clampedY))
        updateDiscreteDragForm(at: cursor, on: activeScreen)
    }

    private func updateDiscreteDragForm(at point: NSPoint, on screen: NSScreen) {
        // 严格限定到物理刘海区域内才触发准备切换，未真正拖到刘海位置时绝不提前预热或弹出预览
        let physicalNotch = physicalNotchRect(for: screen)
        let enterRect = physicalNotch.insetBy(dx: -10, dy: -6)
        let exitRect = physicalNotch.insetBy(dx: -18, dy: -12)

        if suppressNotchPreviewUntilMovedAway {
            if !physicalNotch.insetBy(dx: -24, dy: -20).contains(point) {
                suppressNotchPreviewUntilMovedAway = false
            }
        }

        let inNotchZone: Bool = !suppressNotchPreviewUntilMovedAway && (
            dragProxyStage == .notchMerge ? exitRect.contains(point) : enterRect.contains(point)
        )
        if inNotchZone {
            if dragProxyStage != .notchMerge {
                dragProxyStage = .notchMerge
                state.notchDragStage = .primed
                dragProxyPanel?.setVisualStage(.notchMerge)
                if Defaults[.enableHaptics] {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            showNotchDropPreview(.primed, on: screen, notchRect: physicalNotch)
            return
        }

        if state.notchDragStage != .inactive {
            hideNotchDropPreview()
        }

        let visible = screen.visibleFrame
        let edgeDistances: [(HarborFloatingDockEdge, CGFloat)] = [
            (.left, abs(point.x - visible.minX)),
            (.right, abs(visible.maxX - point.x)),
            (.top, abs(visible.maxY - point.y)),
            (.bottom, abs(point.y - visible.minY)),
        ]
        let nearest = edgeDistances.min(by: { $0.1 < $1.1 }) ?? (state.edge, 999)
        let enterThreshold: CGFloat = 78
        let exitThreshold: CGFloat = 94
        let isCurrentlyEdge: Bool = {
            if case .edge = dragProxyStage { return true }
            return false
        }()
        let nextStage: HarborDragProxyStage = nearest.1 <= (isCurrentlyEdge ? exitThreshold : enterThreshold)
            ? .edge(nearest.0)
            : .droplet
        if dragProxyStage != nextStage {
            dragProxyStage = nextStage
            dragProxyPanel?.setVisualStage(nextStage)
            if case .edge = nextStage, Defaults[.enableHaptics] {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
    }

    fileprivate func finishDragAndSnap() {
        stopDockDragSafetyMonitors()
        stopExternalNotchDragMonitors()
        panel?.resetDragTracking()
        guard state.isDraggingDock else {
            panel?.level = .floating
            return
        }

        let wasFromNotch = isDragFromNotch
        let shouldMergeNotch = (dragProxyStage == .notchMerge || state.notchDragStage.isPrimed)
        isDragFromNotch = false
        isDetachingFromNotch = false
        suppressNotchPreviewUntilMovedAway = false
        state.dragForm = .dock
        state.isDraggingDock = false
        hideNotchDropPreview()

        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? targetScreen()

        if shouldMergeNotch {
            dragStartSnapshot = nil
            let notch = physicalNotchRect(for: screen)
            let notchCenter = NSPoint(x: notch.midX, y: screen.frame.maxY - max(16, notch.height * 0.48))
            if wasFromNotch {
                // 从刘海拖出后又放回刘海：仅播放水滴回吸动画，不触发任何模式切换
                dragProxyPanel?.animateMergeIntoNotch(targetCenter: notchCenter) {}
            } else {
                // 解耦融合：先完整流畅播完轻量水滴吸入刘海动画，动画结束后再切换真实模式
                if let proxy = dragProxyPanel, proxy.isVisible {
                    proxy.animateMergeIntoNotch(targetCenter: notchCenter) { [weak self] in
                        self?.commitNotchDrop()
                    }
                } else {
                    commitNotchDrop()
                }
            }
            return
        }

        dragStartSnapshot = nil
        let visible = screen.visibleFrame
        let nearest: HarborFloatingDockEdge
        if case .edge(let previewEdge) = dragProxyStage {
            nearest = previewEdge
        } else {
            let distances: [(HarborFloatingDockEdge, CGFloat)] = [
                (.left, abs(cursor.x - visible.minX)),
                (.right, abs(visible.maxX - cursor.x)),
                (.top, abs(visible.maxY - cursor.y)),
                (.bottom, abs(cursor.y - visible.minY)),
            ]
            nearest = distances.min(by: { $0.1 < $1.1 })?.0 ?? state.edge
        }

        state.phase = .rail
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
            let targetBottomY = cursor.y - env.height / 2 + shadowMargin
            ratio = Double(min(1, max(0, (targetBottomY - minY) / span)))
        case .top, .bottom:
            let minX = visible.minX + edgeInset
            let span = max(1, visible.width - env.width + shadowMargin * 2 - edgeInset * 2)
            let targetLeftX = cursor.x - env.width / 2 + shadowMargin
            ratio = Double(min(1, max(0, (targetLeftX - minX) / span)))
        }
        Defaults[.floatingDockOffsetRatio] = ratio
        let snapPoint = edgeAnchorPoint(for: nearest, ratio: ratio, in: visible)

        if wasFromNotch {
            // 解耦拖出：水滴先丝滑落到目标屏边，再切换为侧边栏模式让真实侧边栏从该处浮现
            let activateDock: @MainActor () -> Void = {
                Defaults[.harborPresentationMode] = .floatingDock
            }
            if let proxy = dragProxyPanel, proxy.isVisible {
                proxy.animateSnapToPoint(snapPoint, completion: activateDock)
            } else {
                activateDock()
            }
        } else {
            // 侧边栏换边：先在隐身状态将真实侧边栏就位，待水滴轻落屏边后再淡入浮现
            panel?.level = .floating
            repositionPanel(animated: false)
            let revealDock: @MainActor () -> Void = { [weak self] in
                guard let self, let panel = self.panel, self.isStarted else { return }
                panel.ignoresMouseEvents = false
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.allowsImplicitAnimation = true
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().alphaValue = 1
                }
                self.evaluatePointerState(at: NSEvent.mouseLocation)
            }
            if let proxy = dragProxyPanel, proxy.isVisible {
                proxy.animateSnapToPoint(snapPoint, completion: revealDock)
            } else {
                revealDock()
            }
        }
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
            let raw = min(1, max(0, (notchApproachDistance - distance) / (notchApproachDistance - notchCommitDistance)))
            // 量化为 2.5% 步进，避免拖拽时每像素重启 SwiftUI 动画造成卡顿
            let quantized = (raw * 40).rounded() / 40
            return .approaching(progress: quantized)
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
        let panelSize = CGSize(width: max(420, notchRect.width + 210), height: max(84, notchRect.height + 44))
        let panelX = min(screen.frame.maxX - panelSize.width, max(screen.frame.minX, notchRect.midX - panelSize.width / 2))
        let panelFrame = CGRect(x: panelX, y: screen.frame.maxY - panelSize.height, width: panelSize.width, height: panelSize.height)

        if state.notchPreviewSize != notchRect.size {
            state.notchPreviewSize = notchRect.size
        }

        if notchPreviewPanel == nil {
            let preview = HarborActiveGlassPanel(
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
                HarborNotchDropPreviewView(state: state)
            ))
            host.sizingOptions = []
            host.view.wantsLayer = true
            host.view.layer?.backgroundColor = NSColor.clear.cgColor
            preview.contentViewController = host
            notchPreviewPanel = preview
            notchPreviewHost = host
        }
        if notchPreviewPanel?.frame != panelFrame {
            notchPreviewPanel?.setFrame(panelFrame, display: false)
        }
        if notchPreviewPanel?.isVisible != true {
            notchPreviewPanel?.orderFrontRegardless()
        }
    }

    fileprivate func cancelDragAndRestore() {
        stopDockDragSafetyMonitors()
        stopExternalNotchDragMonitors()
        panel?.resetDragTracking()
        panel?.level = .floating
        guard state.isDraggingDock else { return }
        let wasFromNotch = isDragFromNotch
        isDragFromNotch = false
        isDetachingFromNotch = false
        suppressNotchPreviewUntilMovedAway = false
        state.dragForm = .dock
        state.isDraggingDock = false
        hideNotchDropPreview()
        let snapshot = dragStartSnapshot
        dragStartSnapshot = nil

        if wasFromNotch {
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? targetScreen()
            let notch = physicalNotchRect(for: screen)
            let notchCenter = NSPoint(x: notch.midX, y: screen.frame.maxY - max(16, notch.height * 0.48))
            dragProxyPanel?.animateMergeIntoNotch(targetCenter: notchCenter) {}
            return
        }

        guard let panel, let snapshot else {
            dragProxyPanel?.dismissImmediately()
            return
        }
        state.edge = snapshot.edge
        panel.setFrame(snapshot.frame, display: true)
        let restoreCenter = NSPoint(x: snapshot.frame.midX, y: snapshot.frame.midY)
        let revealRestored: @MainActor () -> Void = { [weak self, weak panel] in
            guard let self, let panel, self.isStarted else { return }
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1
            self.updatePointerRouting()
        }
        if let proxy = dragProxyPanel, proxy.isVisible {
            proxy.animateSnapToPoint(restoreCenter, completion: revealRestored)
        } else {
            revealRestored()
        }
    }

    private func commitNotchDrop() {
        stopDockDragSafetyMonitors()
        stopExternalNotchDragMonitors()
        isDragFromNotch = false
        isDetachingFromNotch = false
        suppressNotchPreviewUntilMovedAway = false
        dragProxyPanel?.dismissImmediately()
        panel?.resetDragTracking()
        panel?.level = .floating
        state.dragForm = .dock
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

        programmaticOpenGraceUntil = .distantPast
        awaitingPointerEntryAfterOpen = false
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Same curve family as opening it: a cubic ease-out decelerates on a
        // fixed schedule and is the one cue that reads as "not made by Apple",
        // especially when it has to reverse halfway.
        withAnimation(reduceMotion ? nil : NotchPanelMotion.close(compact: true)) {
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
                guard let self, !self.state.isDraggingDock, !self.isDetachingFromNotch else { return }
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
                guard let self, !self.state.isDraggingDock, !self.isDetachingFromNotch else { return }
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
                if self.state.isExpanded && !self.state.isPinned && Date() >= self.programmaticOpenGraceUntil && !self.expandedScreenRect().contains(point) {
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
                if self.state.isExpanded && !self.state.isPinned && Date() >= self.programmaticOpenGraceUntil && !self.expandedScreenRect().contains(point) {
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
        stopDockDragSafetyMonitors()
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
                awaitingPointerEntryAfterOpen = false
                cancelLeaveAndTuckTimers()
            } else if awaitingPointerEntryAfterOpen {
                break
            } else if hoverLeaveTask == nil {
                hoverLeaveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(0.42))
                    guard !Task.isCancelled, let self, self.state.phase == .expanded, !self.state.isPinned, !self.awaitingPointerEntryAfterOpen else { return }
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
        Defaults.publisher(.dockGlassUserCustomized)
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
        let preset = Defaults[.dockGlassPreset]
        if preset == .pureBlack || (Defaults[.dockGlassUserCustomized] && preset == .siriFade) {
            p.appearance = NSAppearance(named: .darkAqua)
            return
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

/// 纯粹、高帧率（零动态模糊开销）的原生液态玻璃灵动岛转换预览：带液态弹性，越近越饱满清晰。
private struct HarborNotchDropPreviewView: View {
    @ObservedObject var state: HarborFloatingDockState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stage = state.notchDragStage
        let p = CGFloat(reduceMotion ? (stage.isPrimed ? 1.0 : 0.65) : max(0.0, min(1.0, stage.progress)))
        let clampedNotchW = max(172, min(228, state.notchPreviewSize.width))
        let wingWidth = 12 + 60 * p
        let islandWidth = clampedNotchW + wingWidth * 2
        let islandHeight = max(32, state.notchPreviewSize.height + 2) + 12 * p
        let silhouette = HarborNotchPreviewSilhouetteShape(
            topRadius: 9 + 3 * p,
            bottomRadius: 15 + 6 * p
        )

        ZStack(alignment: .top) {
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear
                        .glassEffect(.clear, in: silhouette)
                } else {
                    silhouette
                        .fill(.ultraThinMaterial)
                }
            }
            .overlay {
                if stage.isPrimed {
                    silhouette
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.16), Color(red: 0.62, green: 0.92, blue: 1.0).opacity(0.65), Color.white.opacity(0.16)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 0.9
                        )
                }
            }
            .frame(width: islandWidth, height: islandHeight)
            .scaleEffect(x: 0.94 + 0.06 * p, y: 0.90 + 0.10 * p, anchor: .top)
            .opacity(Double(0.22 + 0.78 * p))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.22, dampingFraction: 0.76), value: stage)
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
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: !isPlaying || reduceMotion)) { timeline in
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
        Color(red: 0.48, green: 0.84, blue: 1.0),
        Color(red: 0.68, green: 0.62, blue: 1.0),
        Color(red: 0.98, green: 0.58, blue: 0.82),
        Color(red: 0.46, green: 0.90, blue: 0.84),
        Color(red: 0.48, green: 0.84, blue: 1.0),
    ]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: !active || reduceMotion)) { timeline in
            let angle = reduceMotion ? 0.0 : (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.6) / 3.6) * 360.0
            let prism = AngularGradient(
                colors: Self.prismColors,
                center: .center,
                angle: .degrees(angle)
            )
            ZStack {
                shape
                    .stroke(prism, lineWidth: 2.2)
                    .blur(radius: 2.0)
                    .opacity(active ? 0.32 : 0)

                shape
                    .strokeBorder(prism, lineWidth: 1.0)
                    .opacity(active ? 0.82 : 0)
            }
            .animation(.easeInOut(duration: 0.36), value: active)
        }
        .allowsHitTesting(false)
    }
}

private struct FloatingDockGlassSurface: View {
    @Default(.dockGlassPreset) private var dockPreset
    @Default(.dockGlassTransparency) private var dockTransparency
    @Default(.dockGlassBorderless) private var dockBorderless
    @Default(.dockGlassUserCustomized) private var dockUserCustomized
    var cornerRadius: CGFloat
    var scheme: ColorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = scheme == .dark
        let clearness = min(1.0, max(0.0, dockTransparency))
        let density = 1.0 - clearness
        let borderless = dockBorderless || dockPreset == .borderless
        let autoThemeGlass = !dockUserCustomized && dockPreset != .pureBlack && dockPreset != .siriFade

        ZStack {
            if dockPreset == .pureBlack {
                shape.fill(Color.black.opacity(0.94))
            } else {
                if #available(macOS 26.0, *) {
                    Group {
                        if autoThemeGlass {
                            if isDark {
                                Color.clear
                                    .glassEffect(.clear.tint(Color.black.opacity(0.18)), in: shape)
                            } else {
                                Color.clear
                                    .glassEffect(.clear, in: shape)
                            }
                        } else if clearness >= 0.94 {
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

                // 无边框模式仅隐藏玻璃边框，绝不改变玻璃本身的明暗色调
                if autoThemeGlass {
                    shape.fill(
                        LinearGradient(
                            stops: isDark
                                ? [
                                    .init(color: Color.black.opacity(0.42), location: 0.0),
                                    .init(color: Color(red: 0.05, green: 0.06, blue: 0.09).opacity(0.24), location: 0.52),
                                    .init(color: Color.clear, location: 1.0),
                                ]
                                : [
                                    .init(color: Color.white.opacity(0.10), location: 0.0),
                                    .init(color: Color.white.opacity(0.03), location: 0.55),
                                    .init(color: Color.clear, location: 1.0),
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else if dockPreset == .siriFade {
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
                } else {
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
                    // Same rim construction as every other glass surface, held
                    // back to 0.78 because a 9 pt perimeter over wallpaper
                    // reads far brighter than the same alpha on a capsule.
                    HarborLiquidRim(
                        shape: shape,
                        spec: HarborGlassSpec(dark: isDark),
                        lineWidth: HarborMetrics.Stroke.rim,
                        intensity: isDark ? 0.78 : 1.45
                    )
                }
            }
        }
    }
}

/// The rail's selected page pill, built from the same pieces as the header's
/// travelling capsule: a lit arc, a shaded underside and a short meniscus.
/// A selection that looks the same in both surfaces is what makes the two
/// halves of the shell feel like one material rather than two designs.
private struct FloatingDockSelectionPill: View {
    var cornerRadius: CGFloat = HarborMetrics.Radius.pill
    var scheme: ColorScheme
    var emphasized: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = scheme == .dark
        let spec = HarborGlassSpec(reduceTransparency: reduceTransparency, contrast: contrast, dark: isDark)
        let strength: Double = emphasized ? 1.25 : 1.0

        ZStack {
            if reduceTransparency {
                shape.fill(Color.primary.opacity(emphasized ? 0.24 : 0.18))
            } else {
                shape.fill(
                    LinearGradient(
                        stops: [
                            .init(color: (isDark ? Color.white : Color.black).opacity((isDark ? 0.24 : 0.10) * strength), location: 0.0),
                            .init(color: (isDark ? Color.white : Color.black).opacity((isDark ? 0.15 : 0.055) * strength), location: 0.56),
                            .init(color: Color.black.opacity(isDark ? 0.13 : 0.05), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                HarborLiquidRim(
                    shape: shape,
                    spec: spec,
                    lineWidth: HarborMetrics.Stroke.rim,
                    sheenBand: max(3, cornerRadius * 0.85),
                    sheenOpacity: spec.meniscus * (isDark ? 1.25 : 1.0) * strength,
                    contour: false
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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

    nonisolated private func transformed<C: View>(_ content: C, _ value: KineticValues) -> some View {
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
    @Default(.dockGlassUserCustomized) private var dockGlassUserCustomized
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var albumArtNamespace
    @Namespace private var dockRailNamespace
    @StateObject private var dockMusicSignal = MusicSpectrumSignal()
    @State private var railClickPulses: [NotchPage: Int] = [:]
    @State private var utilClickPulses: [String: Int] = [:]
    @State private var agentCompletionGlow = false
    @State private var seenCompletionIDs: Set<String> = []
    @State private var completionGlowDismissTask: Task<Void, Never>? = nil

    let onTogglePin: () -> Void
    let onSwitchToNotch: () -> Void
    let onHoverPage: (NotchPage) -> Void
    let onClickPage: (NotchPage) -> Void
    let onClickPreview: () -> Void
    let onClipboardCopy: () -> Void

    private var isDockBorderless: Bool { dockGlassBorderless || dockGlassPreset == .borderless }
    /// 深色玻璃/经典纯黑预设下强制使用深色前景（白字白图标），彻底杜绝浅色系统下黑底黑字卡黑问题
    private var resolvedScheme: ColorScheme {
        if dockGlassPreset == .pureBlack || (dockGlassUserCustomized && dockGlassPreset == .siriFade) {
            return .dark
        }
        return appAppearance.colorScheme ?? colorScheme
    }
    private var pages: [NotchPage] { NotchPage.available(shelfEnabled: shelfEnabled) }
    private var isVerticalRail: Bool { state.edge == .left || state.edge == .right }

    var body: some View {
        let anchor: Alignment = state.isDraggingDock ? .center : {
            switch state.edge {
            case .left: return .leading
            case .right: return .trailing
            case .top: return .top
            case .bottom: return .bottom
            }
        }()
        let unitAnchor: UnitPoint = state.isDraggingDock ? .center : {
            switch state.edge {
            case .left: return .leading
            case .right: return .trailing
            case .top: return .top
            case .bottom: return .bottom
            }
        }()

        ZStack(alignment: anchor) {
            Color.clear
            if state.isDraggingDock {
                Group {
                    switch state.dragForm {
                    case .droplet:
                        liquidDropletView(mergingToNotch: false)
                            .transition(.scale(scale: 0.72).combined(with: .opacity))
                    case .notchMerge:
                        liquidDropletView(mergingToNotch: true)
                            .transition(.scale(scale: 0.72).combined(with: .opacity))
                    case .edgePreview(let previewEdge):
                        edgePreviewRail(for: previewEdge)
                            .transition(.scale(scale: 0.84).combined(with: .opacity))
                    case .dock:
                        dockContainer
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.76), value: state.dragForm)
            } else if state.phase == .tucked {
                tuckedEdgeHandle
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: unitAnchor)))
            } else {
                // The rail grows out of the edge it is docked to. Scale alone
                // pops; five points of travel in the edge's own direction is
                // what makes it read as sliding out of the screen bezel.
                dockContainer
                    .transition(
                        reduceMotion
                        ? .opacity
                        : .opacity
                            .combined(with: .scale(scale: 0.94, anchor: unitAnchor))
                            .combined(with: .offset(edgeSlide(5)))
                    )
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
        // 监听 Agent 任务完成事件，仅对新增完成 ID 触发一次柔和流光，杜绝任务取消导致常亮/持续闪烁
        .onAppear {
            seenCompletionIDs = Set(activities.completionSummaryIDs)
            agentCompletionGlow = false
        }
        .onChange(of: agentCompletionTriggerKey) { _, _ in
            let currentIDs = Set(activities.completionSummaryIDs)
            let newIDs = currentIDs.subtracting(seenCompletionIDs)
            seenCompletionIDs = currentIDs
            guard !reduceMotion, !newIDs.isEmpty else { return }
            completionGlowDismissTask?.cancel()
            withAnimation(.easeOut(duration: 0.28)) {
                agentCompletionGlow = true
            }
            completionGlowDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.6))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.65)) {
                    agentCompletionGlow = false
                }
            }
        }
        .onChange(of: state.phase) { _, newPhase in
            syncDockAudioTap()
            if newPhase == .expanded && agentCompletionGlow {
                completionGlowDismissTask?.cancel()
                withAnimation(.easeOut(duration: 0.3)) {
                    agentCompletionGlow = false
                }
            }
        }
        .onChange(of: state.hoveredPage) { _, _ in syncDockAudioTap() }
        .onChange(of: musicManager.isPlaying) { _, _ in syncDockAudioTap() }
        .onChange(of: vm.isClipboardExpanded) { _, _ in
            HarborFloatingDockController.shared.refreshPointerRoutingForExpandedSize()
        }
        .onChange(of: vm.isShelfExpanded) { _, _ in
            HarborFloatingDockController.shared.refreshPointerRoutingForExpandedSize()
        }
        .onDisappear {
            dockMusicSignal.setActive(false)
            completionGlowDismissTask?.cancel()
            agentCompletionGlow = false
        }
    }

    private var agentCompletionTriggerKey: String {
        let primaryKey = activities.primary.map { "\($0.id)-\($0.priority)" } ?? "none"
        let summariesKey = activities.completionSummaryIDs.joined(separator: ",")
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

        // 将图标栏与展开页/预览胶囊在布局层彻底解耦，关闭完整页时图标栏像素级稳固贴边，零回弹位移
        let railAnchor: Alignment = switch state.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        let railStride: CGFloat = 44 + 10

        ZStack(alignment: railAnchor) {
            iconRail
                .zIndex(2)
            if let secondaryPanel {
                secondaryPanel
                    .offset(previewPanelOffset)
                    .padding(state.edge == .left ? .leading : (state.edge == .right ? .trailing : (state.edge == .top ? .top : .bottom)), railStride)
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: railAnchor)
    }

    /// How far a panel travels when it arrives from (or leaves toward) the edge
    /// it is docked to. A transition that only scales reads as a pop; a short
    /// move out of the rail reads as the panel being *pulled* from under the
    /// icon that was clicked.
    private func edgeSlide(_ magnitude: CGFloat) -> CGSize {
        switch state.edge {
        case .left: return CGSize(width: -magnitude, height: 0)
        case .right: return CGSize(width: magnitude, height: 0)
        case .top: return CGSize(width: 0, height: -magnitude)
        case .bottom: return CGSize(width: 0, height: magnitude)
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
        let isDark = resolvedScheme == .dark
        let w: CGFloat = isVerticalRail ? 6.5 : 68
        let h: CGFloat = isVerticalRail ? 68 : 6.5
        let pillShape = Capsule(style: .continuous)
        let statusColor: Color? = {
            if hasApproval { return Color(red: 1.0, green: 0.64, blue: 0.22) }
            if !liveAgents.isEmpty { return Color(red: 0.30, green: 0.88, blue: 0.68) }
            if musicManager.isMusicWingVisible && musicManager.isPlaying { return Color(red: 0.56, green: 0.78, blue: 1.0) }
            return nil
        }()

        return ZStack {
            // 1. Apple Liquid Glass 极简磨砂胶囊本体
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(
                        .clear.tint(isDark ? Color.black.opacity(0.28) : Color.white.opacity(0.42)),
                        in: pillShape
                    )
            } else {
                pillShape
                    .fill(isDark ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.regularMaterial))
            }

            // 2. 柔光液态高光梯度
            pillShape.fill(
                LinearGradient(
                    colors: isDark
                        ? [Color.white.opacity(0.28), Color.white.opacity(0.10), Color.white.opacity(0.18)]
                        : [Color.white.opacity(0.75), Color.white.opacity(0.32), Color.white.opacity(0.55)],
                    startPoint: isVerticalRail ? .top : .leading,
                    endPoint: isVerticalRail ? .bottom : .trailing
                )
            )

            // 3. 精致光学描边
            pillShape.strokeBorder(
                LinearGradient(
                    colors: isDark
                        ? [Color.white.opacity(0.52), Color.white.opacity(0.16), Color.white.opacity(0.34)]
                        : [Color.white.opacity(0.95), Color.black.opacity(0.10), Color.white.opacity(0.70)],
                    startPoint: isVerticalRail ? .top : .leading,
                    endPoint: isVerticalRail ? .bottom : .trailing
                ),
                lineWidth: 0.75
            )

            // 4. 极细内芯指示条 / 活跃微光点
            if let statusColor {
                if isVerticalRail {
                    VStack(spacing: 4) {
                        ForEach(0..<min(3, max(1, liveAgents.count)), id: \.self) { _ in
                            Capsule(style: .continuous)
                                .fill(statusColor)
                                .frame(width: 2.5, height: liveAgents.count > 1 ? 5 : 14)
                                .shadow(color: statusColor.opacity(0.75), radius: 2.5)
                        }
                    }
                } else {
                    HStack(spacing: 4) {
                        ForEach(0..<min(3, max(1, liveAgents.count)), id: \.self) { _ in
                            Capsule(style: .continuous)
                                .fill(statusColor)
                                .frame(width: liveAgents.count > 1 ? 5 : 14, height: 2.5)
                                .shadow(color: statusColor.opacity(0.75), radius: 2.5)
                        }
                    }
                }
            } else {
                Capsule(style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.46) : Color.black.opacity(0.26))
                    .frame(width: isVerticalRail ? 2 : 24, height: isVerticalRail ? 24 : 2)
            }
        }
        .frame(width: w, height: h)
        .overlay {
            FloatingDockCompletionPrismGlow(cornerRadius: 4, active: agentCompletionGlow)
        }
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (isDark ? 0.34 : 0.16)), radius: 6, x: 0, y: 1.5)
    }

    // MARK: - 拖拽中液态水滴形态（从刘海拖出 / 离开屏幕边缘时呈现，靠近屏边才舒展为侧边栏）

    private func liquidDropletView(mergingToNotch: Bool) -> some View {
        let w: CGFloat = mergingToNotch ? 48 : 54
        let h: CGFloat = mergingToNotch ? 58 : 54
        let corner: CGFloat = mergingToNotch ? 24 : 27
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        return ZStack {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.clear, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
            }
            if mergingToNotch {
                Image(systemName: "arrow.up.to.line.compact")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
        }
        .frame(width: w, height: h)
    }

    private func edgePreviewRail(for previewEdge: HarborFloatingDockEdge) -> some View {
        let vertical = previewEdge == .left || previewEdge == .right
        return Group {
            if vertical {
                VStack(spacing: 4) {
                    dragGrip
                    Divider().frame(width: 18).opacity(0.26)
                    ForEach(pages) { page in railIconButton(page) }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 4) {
                    dragGrip
                    Divider().frame(height: 18).opacity(0.26)
                    ForEach(pages) { page in railIconButton(page) }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
        }
        .background(FloatingDockGlassSurface(cornerRadius: 20, scheme: resolvedScheme))
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.36 : 0.14)), radius: 14, x: 0, y: 4)
    }

    // MARK: - 图标栏（除 Agent 图标外全黑白极简图标）

    private var iconRail: some View {
        let layoutPaddingH: CGFloat = isVerticalRail ? 5 : 8
        let layoutPaddingV: CGFloat = isVerticalRail ? 8 : 5
        let p = CGFloat(reduceMotion ? 0 : state.notchDragStage.progress)
        let iconsFade = max(0.0, 1.0 - Double(p) * 1.4)
        let scaleX: CGFloat = isVerticalRail ? (1.0 - 0.12 * p) : (1.0 - 0.42 * p)
        let scaleY: CGFloat = isVerticalRail ? (1.0 - 0.42 * p) : (1.0 - 0.12 * p)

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
        .padding(.horizontal, layoutPaddingH)
        .padding(.vertical, layoutPaddingV)
        .background(FloatingDockGlassSurface(cornerRadius: 20 + 14 * p, scheme: resolvedScheme))
        .overlay {
            FloatingDockCompletionPrismGlow(cornerRadius: 20 + 14 * p, active: agentCompletionGlow && p < 0.15)
        }
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.34 : 0.13)), radius: 12, x: 0, y: 3)
        .scaleEffect(x: scaleX, y: scaleY, anchor: .center)
        .opacity(1.0 - Double(p) * 0.35)
        .transaction { transaction in
            if !state.isDraggingDock {
                transaction.animation = nil
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.70), value: state.notchDragStage)

        return content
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
            .rotationEffect(.degrees(state.isPinned ? -22 : 0))
            .scaleEffect(state.isPinned ? 1.06 : 1.0)
            .frame(width: 26, height: 22)
            .background(
                state.isPinned
                    ? Color.primary.opacity(resolvedScheme == .dark ? 0.18 : 0.12)
                    : Color.primary.opacity(0.001),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .animation(reduceMotion ? nil : HarborMotion.bouncy, value: state.isPinned)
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
                .background {
                    ZStack {
                        if isActive {
                            FloatingDockSelectionPill(cornerRadius: HarborMetrics.Radius.pill, scheme: resolvedScheme)
                                .matchedGeometryEffect(id: "dockRailActivePill", in: dockRailNamespace)
                                // The rail strips implicit animation above so a
                                // drag never animates its own resize; asking for
                                // this one here keeps the pill's travel intact.
                                // Same slot, same rim, one damped spring: the
                                // selection slides instead of teleporting.
                                .animation(reduceMotion ? nil : HarborMotion.glide, value: state.activePage)
                        } else if isShelfDragCue {
                            FloatingDockSelectionPill(cornerRadius: HarborMetrics.Radius.pill, scheme: resolvedScheme, emphasized: true)
                        } else if isHovered {
                            RoundedRectangle(cornerRadius: HarborMetrics.Radius.pill, style: .continuous)
                                .fill(Color.primary.opacity(0.09))
                        }
                    }
                }
                .overlay {
                    if isShelfDragCue {
                        RoundedRectangle(cornerRadius: HarborMetrics.Radius.pill, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.48), lineWidth: HarborMetrics.Stroke.rim)
                    }
                }
                .scaleEffect(isShelfDragCue ? 1.08 : (isHovered && !isActive ? 1.06 : 1.0))
                .animation(reduceMotion ? nil : HarborMotion.hover, value: isHovered)
                .animation(HarborMotion.snappy, value: isShelfDragCue)

                // 非 Agent 图标状态全部使用简约黑白徽章/打勾，绝不用彩色圆点
                if page == .clipboard && state.clipboardJustCopied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(resolvedScheme == .dark ? Color.black : Color.white)
                        .padding(2.5)
                        .background(Circle().fill(Color.primary))
                        .offset(x: 1, y: -1)
                        .transition(.scale(scale: 0.25).combined(with: .opacity))
                } else if page == .shelf && shelfStore.hasFileItems {
                    Circle()
                        .fill(Color.primary.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .offset(x: -2, y: 2)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                } else if page == .music && musicManager.isMusicWingVisible {
                    Circle()
                        .fill(Color.primary.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .offset(x: -2, y: 2)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : HarborMotion.bouncy, value: state.clipboardJustCopied)
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: shelfStore.hasFileItems)
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: musicManager.isMusicWingVisible)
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
        let slide = edgeSlide(5)

        Button(action: onClickPreview) {
            hoverPreviewContent(for: page)
                .padding(.horizontal, 12)
                .padding(.vertical, pillSize.height > 48 ? 9 : 0)
                .frame(width: pillSize.width, height: pillSize.height, alignment: .leading)
                .clipped()
                .background(FloatingDockGlassSurface(cornerRadius: corner, scheme: resolvedScheme))
                .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.30 : 0.12)), radius: 10, x: 0, y: 3)
        }
        .buttonStyle(.plain)
        .frame(width: pillSize.width, height: pillSize.height)
        .id(page)
        // Slide out of the rail with its own edge, not just a scale: the pill
        // has to look like it came from under the icon the pointer is on. The
        // curve is whatever the phase change supplies, so the user's open/close
        // speed setting still governs it.
        .transition(
            reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.955, anchor: transitionAnchor))
                    .combined(with: .offset(slide)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.975, anchor: transitionAnchor))
                    .combined(with: .offset(CGSize(width: slide.width * 0.6, height: slide.height * 0.6)))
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
                                .harborText(.tertiary)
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
                            .harborText(.tertiary)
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
                        .harborText(.tertiary)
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
                            .harborText(.tertiary)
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
                                    .harborText(.tertiary)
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
                            .harborText(.tertiary)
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
                        .harborText(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static let dockClockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func calendarEventRangeText(_ event: EventModel) -> String {
        "\(Self.dockClockFormatter.string(from: event.start))–\(Self.dockClockFormatter.string(from: event.end))"
    }

    private func calendarEventTimeTag(_ event: EventModel, now: Date) -> String {
        if event.start <= now {
            return "进行中"
        }
        let mins = Int(ceil(event.start.timeIntervalSince(now) / 60))
        let clock = Self.dockClockFormatter.string(from: event.start)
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
        let slideOffset = edgeSlide(10)

        let contentViewportH = max(84, cardSize.height - 46)
        let showsHeaderTitle = true

        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                if showsHeaderTitle {
                    HStack(spacing: 5) {
                        Image(systemName: state.activePage.symbolName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .harborText(.secondary)
                        Text(state.activePage.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .harborText(.primary)
                    }
                    .id(state.activePage)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 3)))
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
                hasUnidentifiedAudio: false,
                showsClipboardTitle: false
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
        .shadow(color: Color.black.opacity(isDockBorderless ? 0 : (resolvedScheme == .dark ? 0.34 : 0.14)), radius: 14, x: 0, y: 5)
        .animation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(), value: cardSize)
        .animation(reduceMotion ? HarborMotion.snappy : NotchPanelMotion.presentation(compact: true), value: state.activePage)
        .transition(
            reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.965, anchor: transitionAnchor))
                    .combined(with: .offset(slideOffset)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.975, anchor: transitionAnchor))
                    .combined(with: .offset(CGSize(width: slideOffset.width * 0.7, height: slideOffset.height * 0.7)))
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
