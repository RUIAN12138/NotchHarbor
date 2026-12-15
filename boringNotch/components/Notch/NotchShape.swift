//
//  NotchShape.swift
//  boringNotch
//
// Created by Kai Azim on 2023-08-24.
// Original source: https://github.com/MrKai77/DynamicNotchKit
// Modified by Alexander on 2025-05-18.

import AppKit
import Defaults
import SwiftUI

struct NotchShape: Shape {
    private var topCornerRadius: CGFloat
    private var bottomCornerRadius: CGFloat
    private var topCornerIsConvex: Bool

    var panelCornerRadius: CGFloat { bottomCornerRadius }

    static func panel(expanded: Bool) -> NotchShape {
        let configured = CGFloat(min(32, max(16, Defaults[.liquidGlassCornerRadius])))
        let radius: CGFloat = expanded ? configured : 16
        return NotchShape(topCornerRadius: radius, bottomCornerRadius: radius, topCornerIsConvex: true)
    }

    init(
        topCornerRadius: CGFloat? = nil,
        bottomCornerRadius: CGFloat? = nil,
        topCornerIsConvex: Bool = false
    ) {
        self.topCornerRadius = topCornerRadius ?? 6
        self.bottomCornerRadius = bottomCornerRadius ?? 14
        self.topCornerIsConvex = topCornerIsConvex
    }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get {
            .init(
                topCornerRadius,
                bottomCornerRadius
            )
        }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    /// The resolved silhouette shared with the optical renderer. `path(in:)`
    /// and the Metal distance field consume the same values, so the light can
    /// never drift away from the clipped boundary.
    func surfaceGeometry(in rect: CGRect) -> NotchSurfaceGeometry {
        NotchSurfaceGeometry(
            rect: rect,
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            topCornerIsConvex: topCornerIsConvex
        )
    }

    func path(in rect: CGRect) -> Path {
        Path(surfaceGeometry(in: rect).makePath())
    }
}

#Preview {
    NotchShape(topCornerRadius: 6, bottomCornerRadius: 14)
        .frame(width: 200, height: 32)
        .padding(10)
}

// All curves consume the same reversible open/close spring. These are
// spatial envelopes, not delayed animations: a reversal retraces the layers.
func notchPhase(_ progress: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
    let t = min(1, max(0, (progress - start) / (end - start)))
    return t * t * (3 - 2 * t)
}

struct NotchContentReveal: ViewModifier, Animatable {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        let visibility = notchPhase(progress, from: 0.22, to: 0.86)
        let travel = notchPhase(progress, from: 0.14, to: 1)
        let scale = 0.965 + 0.035 * travel
        content
            .opacity(Double(visibility))
            .scaleEffect(scale, anchor: .top)
            .offset(y: (travel - 1) * 6)
    }
}

struct NotchShellVisibility: ViewModifier, Animatable {
    var progress: CGFloat
    var collapsedPresence: CGFloat
    var allowsCollapsedShell: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, collapsedPresence) }
        set { (progress, collapsedPresence) = (newValue.first, newValue.second) }
    }

    func body(content: Content) -> some View {
        let expanded = notchPhase(progress, from: 0.01, to: 0.27)
        let collapsed = allowsCollapsedShell ? notchPhase(collapsedPresence, from: 0.02, to: 0.84) : 0
        content.opacity(Double(max(expanded, collapsed)))
    }
}

/// The icon travels outward under its own fixed side slot. Clipping keeps
/// the movement out of the physical notch and the surrounding menu bar.
struct NotchWingVisibility: ViewModifier, Animatable {
    var progress: CGFloat
    let side: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let visibility = notchPhase(progress, from: 0.03, to: 0.96)
        content
            .offset(x: -side * (1 - visibility) * SystemIslandHoverGeometry.agentWingWidth / 2)
            .mask(alignment: side < 0 ? .trailing : .leading) {
                Rectangle().frame(width: SystemIslandHoverGeometry.agentWingWidth * visibility)
            }
            .opacity(Double(visibility))
    }
}

/// A single backdrop for the expanded notch. Content stays outside the glass
/// renderer so text, artwork and camera previews retain their original clarity.
///
/// The shell is `Animatable`: the silhouette's radii and one `reveal` value
/// (0 = closed black, 1 = glass) travel in the same vector. The black veil is
/// part of that same outline and retreats from the bottom, so no second
/// closed silhouette or independently faded optical layer can cross it.
struct NotchGlassBackground: View, Animatable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Default(.notchGlassPreset) private var glassPreset
    @Default(.notchTopDarkness) private var topDarkness
    @Default(.notchBlackCoverage) private var blackCoverage
    @Default(.notchEdgeHighlight) private var edgeHighlightStrength
    @Default(.notchBottomCaustics) private var bottomCausticsStrength
    @Default(.notchGlassBorderless) private var glassBorderless
    @Default(.notchGlassUserCustomized) private var glassUserCustomized
    var shape: NotchShape
    var isExpanded: Bool
    var reduceTransparency: Bool
    var headerHeight: CGFloat
    var hardwareWidth: CGFloat
    var attentionGlow: Bool
    var hoverAmount: CGFloat
    var usesSharedGlassShell: Bool
    var tint: Color?
    var glassEnabled: Bool
    var lightIntensity: Double
    var motionActive: Bool
    var musicSignal: MusicSpectrumSignal?
    var desktopRefractionEnabled: Bool
    var usesDarkGlassAppearance: Bool
    var transparency: Double
    var previewCaptureSize: CGSize?
    var textContrastChanged: ((Bool?) -> Void)?
    private var agentConversationContrast: CGFloat

    /// Driven by `isExpanded`, but interpolated between states instead of
    /// switching. The stored value is what the animation engine mutates.
    private var reveal: CGFloat

    init(
        shape: NotchShape,
        isExpanded: Bool,
        reduceTransparency: Bool = false,
        headerHeight: CGFloat = 0,
        hardwareWidth: CGFloat = 185,
        attentionGlow: Bool = false,
        hoverAmount: CGFloat = 0,
        usesSharedGlassShell: Bool = false,
        tint: Color? = nil,
        glassEnabled: Bool = true,
        lightIntensity: Double = 1,
        motionActive: Bool = false,
        musicSignal: MusicSpectrumSignal? = nil,
        desktopRefractionEnabled: Bool = false,
        keepsAgentConversationContrast: Bool = false,
        usesDarkGlassAppearance: Bool = false,
        transparency: Double = 0.5,
        previewCaptureSize: CGSize? = nil,
        textContrastChanged: ((Bool?) -> Void)? = nil
    ) {
        self.shape = shape
        self.isExpanded = isExpanded
        self.reduceTransparency = reduceTransparency
        self.headerHeight = headerHeight
        self.hardwareWidth = hardwareWidth
        self.attentionGlow = attentionGlow
        self.hoverAmount = hoverAmount
        self.usesSharedGlassShell = usesSharedGlassShell
        self.tint = tint
        self.glassEnabled = glassEnabled
        self.lightIntensity = lightIntensity
        self.motionActive = motionActive
        self.musicSignal = musicSignal
        self.desktopRefractionEnabled = desktopRefractionEnabled
        self.agentConversationContrast = keepsAgentConversationContrast ? 1 : 0
        self.usesDarkGlassAppearance = usesDarkGlassAppearance
        self.transparency = transparency
        self.previewCaptureSize = previewCaptureSize
        self.textContrastChanged = textContrastChanged
        self.reveal = isExpanded ? 1 : 0
    }

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(reveal, agentConversationContrast), shape.animatableData) }
        set {
            reveal = newValue.first.first
            agentConversationContrast = newValue.first.second
            shape.animatableData = newValue.second
        }
    }

    private var clampedReveal: CGFloat {
        min(1, max(0, reveal))
    }

    private var effectiveLightIntensity: Double {
        lightIntensity.isFinite ? min(1, max(0, lightIntensity)) : 1
    }

    private var transmission: Double {
        transparency.isFinite ? min(1, max(0, transparency)) : 0.5
    }

    /// 0 at full transparency, ~1.7 at full opacity. The curve is deliberately
    /// super-linear: the last third of the slider has to look *clear*, not just
    /// slightly lighter, otherwise "最大透明" reads as a dark panel on macOS.
    private var density: Double { 1.70 - 1.55 * transmission }

    private var usesSystemGlass: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    /// The optical coating is independent of the optional desktop capture.
    private var opticalSurfaceActive: Bool {
        guard usesSharedGlassShell, glassEnabled, !reduceTransparency else {
            return false
        }
        if #available(macOS 14.0, *) {
            return NotchOpticalSupport.isAvailable
        }
        return false
    }

    private var effectiveGlassEnabled: Bool {
        glassEnabled && glassPreset != .pureBlack
    }

    var body: some View {
        let isGlassVisible = clampedReveal > 0.001
        ZStack {
            // 1. Native macOS 26 Liquid Glass compositor base kept unclipped so
            //    its optical refraction & specular edge match the menu bar 1:1.
            //    When fully closed, render flat black so WindowServer does zero
            //    background glass blur/refraction work while idle.
            if isGlassVisible {
                baseSurface
            } else {
                shape.fill(.black)
            }

            // 2. Clipped optical overlays: only mounted while expanding/open.
            ZStack {
                if isGlassVisible && effectiveGlassEnabled && opticalSurfaceActive && desktopRefractionEnabled && clampedReveal > 0.08 {
                    NotchDesktopRefraction(shape: shape, intensity: effectiveLightIntensity,
                                           previewCaptureSize: previewCaptureSize, textContrastChanged: textContrastChanged)
                        .opacity(Double(notchPhase(clampedReveal, from: 0.08, to: 0.70)))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.identity)
                }

                // 无边框模式仅隐藏玻璃边框，绝不改变玻璃本身的色调与通透度
                if isGlassVisible && effectiveGlassEnabled {
                    let conversation = min(1, max(0, agentConversationContrast))
                    NotchGlassBacking(
                        darkAppearance: usesDarkGlassAppearance,
                        conversation: conversation,
                        reduceTransparency: reduceTransparency,
                        transparency: transmission,
                        topDarkness: topDarkness,
                        blackCoverage: blackCoverage,
                        bottomCaustics: bottomCausticsStrength,
                        tint: tint,
                        userCustomized: glassUserCustomized
                    )
                    .opacity(Double(clampedReveal))
                }

                if isGlassVisible && usesSharedGlassShell && effectiveGlassEnabled && !reduceTransparency {
                    if usesSystemGlass {
                        // On macOS 26+, never paint the legacy full-surface Metal
                        // black-shoulder/white-fog shader over native Liquid Glass.
                        // Reserve subtle edge optics strictly for live audio/attention.
                        if (attentionGlow || musicSignal != nil), effectiveLightIntensity > 0,
                           #available(macOS 14.0, *), NotchOpticalSupport.isAvailable {
                            opticalSurfaceLayer(edgeOnly: true)
                                .opacity(Double(clampedReveal) * effectiveLightIntensity * 0.28)
                        }
                    } else if opticalSurfaceActive {
                        opticalSurfaceLayer(edgeOnly: false)
                    } else {
                        lowerContrastPillow.opacity(Double(clampedReveal))
                        upperBlackFade.opacity(Double(clampedReveal))
                        if effectiveLightIntensity > 0 {
                            NotchWaveBands(tint: tint, reduceMotion: reduceMotion, headerHeight: headerHeight,
                                           hardwareWidth: hardwareWidth, motionActive: motionActive || attentionGlow,
                                           musicSignal: musicSignal)
                                .opacity(Double(clampedReveal) * effectiveLightIntensity)
                        }
                    }
                }

                // Fade the physical cutout into the material without covering the
                // content. Only the non-shared fallback needs this extra seam.
                if isGlassVisible && effectiveGlassEnabled && !reduceTransparency && headerHeight > 0 && !usesSharedGlassShell {
                    hardwareCutoutFade.opacity(Double(clampedReveal))
                }

                // One black shell over the same outline. It starts fully opaque,
                // retreats upward from the bottom while the shell opens, and is
                // completely gone at reveal == 1.
                if clampedReveal < 0.999 {
                    blackVeil
                }
            }
            .clipShape(shape)

            // 3. Crisp menu-bar-style Liquid Glass meniscus rim & hairline outer contour.
            if effectiveGlassEnabled && !reduceTransparency {
                if isGlassVisible {
                    liquidGlassRimOverlay
                }
                if hoverAmount > 0.001 || (isGlassVisible && !usesSystemGlass) {
                    edgeHighlights
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Exact Floating-Dock-matched Liquid Glass specular rim (hidden in borderless mode).
    @ViewBuilder
    private var liquidGlassRimOverlay: some View {
        if !glassBorderless && edgeHighlightStrength > 0.01 {
            let rim = min(1, max(0, edgeHighlightStrength)) * Double(clampedReveal)
            let glassShape = RoundedRectangle(cornerRadius: shape.panelCornerRadius, style: .continuous)
            glassShape
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.36 * rim),
                            Color.white.opacity(0.11 * rim),
                            Color.white.opacity(0.20 * rim),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
                .allowsHitTesting(false)
        }
    }

    /// The closed black is a spatial veil rather than a uniform opacity. Its
    /// front rises from the bottom lip first while the shoulder stays dark,
    /// then the whole veil releases so the glass shoulder is not double-inked.
    private var blackVeil: some View {
        LinearGradient(stops: [
            .init(color: .black, location: 0),
            .init(color: .black, location: veilFront),
            .init(color: .clear, location: veilFadeEnd),
        ], startPoint: .top, endPoint: .bottom)
            .opacity(veilOpacity)
    }

    private var veilFront: CGFloat {
        max(0.06, 0.999 - 0.939 * notchPhase(clampedReveal, from: 0.04, to: 0.98))
    }

    private var veilFadeEnd: CGFloat {
        let softness = 0.16 + 0.14 * sin(.pi * clampedReveal)
        return min(1, veilFront + softness)
    }

    private var veilOpacity: Double {
        Double(1 - notchPhase(clampedReveal, from: 0.18, to: 0.94))
    }

    /// One interpolated edge, never a second contour. On the shared optical
    /// shell the expanded rim belongs to the Metal surface, so the drawn edge
    /// only survives as the closed hover glint and fades out with the reveal.
    private var edgeHighlights: some View {
        let r = Double(clampedReveal)
        let closed = Double(hoverAmount) * 0.22
        let expanded = opticalSurfaceActive || usesSystemGlass ? 0 : (usesSharedGlassShell ? 0.34 : 1)
        let base = ((1 - r) * closed + r * expanded) * effectiveLightIntensity
        return Group {
            shape.softEdgeHighlight(
                colors: [.white.opacity(0.35), .white.opacity(0.08), .clear, .white.opacity(0.14)],
                opacity: base
            )
            if !opticalSurfaceActive && !usesSystemGlass {
                shape.softEdgeHighlight(
                    colors: [.blue.opacity(0.55), .purple.opacity(0.35), .clear],
                    opacity: attentionGlow ? 0.5 * r * effectiveLightIntensity : 0
                )
            }
        }
    }

    private var hardwareCutoutFade: some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black.opacity(0.28))
                .frame(width: hardwareWidth + 6, height: headerHeight + 2)
                .blur(radius: 18)
                .offset(y: -5)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var systemGlassShoulder: some View {
        GeometryReader { proxy in
            let height = max(1, proxy.size.height)
            let top = min(height * 0.85, max(0, headerHeight))
            let body = height - top
            let span = min(body, max(38, min(77, body * 0.44)))
            // A Gaussian release begins with zero slope at the black header
            // and carries a soft tail into the glass without a gradient knee.
            let release = (0...24).map { index in
                let progress = Double(index) / 24
                return Gradient.Stop(
                    color: .black.opacity(exp(-8 * progress * progress)),
                    location: (top + span * progress) / height
                )
            }
            ZStack {
                LinearGradient(stops: [.init(color: .black, location: 0)] + release + [
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
                // Reuse the physical cutout's feathered depth so the release
                // extends slightly further beneath the real camera region.
                hardwareCutoutFade.opacity(0.5)
            }
        }
    }

    /// One native shader layer for the shared shell, mounted for both states so
    /// it never remounts or fades against the black veil. It receives the same
    /// interpolated `shape` used by the single outer clip.
    @ViewBuilder
    private func opticalSurfaceLayer(edgeOnly: Bool) -> some View {
        if #available(macOS 14.0, *) {
            NotchOpticalSurface(
                shape: shape,
                reveal: clampedReveal,
                headerHeight: headerHeight,
                hardwareWidth: hardwareWidth,
                intensity: effectiveLightIntensity,
                density: density,
                tint: tint,
                motionActive: motionActive || attentionGlow,
                attentionGlow: attentionGlow,
                reduceMotion: reduceMotion,
                edgeOnly: edgeOnly,
                musicSignal: musicSignal
            )
        }
    }

    /// A local, feathered lobe under the controls instead of a full-width band.
    /// The soft ellipse keeps the lower area from flattening into a gray strip
    /// while leaving both the middle and the bottom edge clear. Shared by every
    /// expanded page.
    private var lowerContrastPillow: some View {
        let ink: Color = colorScheme == .dark ? .black : .white
        let strength = 0.12
        return GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let height = max(1, proxy.size.height)
            Ellipse()
                .fill(
                    LinearGradient(stops: [
                        .init(color: ink.opacity(strength * 0.55), location: 0),
                        .init(color: ink.opacity(strength), location: 0.34),
                        .init(color: ink.opacity(strength * 0.82), location: 0.70),
                        .init(color: ink.opacity(strength * 0.24), location: 1),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .frame(width: width * 0.62, height: height * 0.38)
                .blur(radius: 22)
                .position(x: width * 0.575, y: height * 0.75)
        }
        .mask {
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.80),
                .init(color: .clear, location: 0.98),
            ], startPoint: .top, endPoint: .bottom)
        }
    }

    /// The shoulder stays dark behind content and opens into a clear lower lip.
    /// Keeping depth in this gradient, rather than in a uniformly tinted glass
    /// sheet, gives the bottom edge room to transmit the desktop. The centre
    /// lobe connects that depth to the physical cutout without a vertical seam.
    private var upperBlackFade: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let height = max(1, proxy.size.height)
            // Keep a little room for the tail even when a transitional frame is
            // shorter than the header itself. Real layouts sit well below this.
            let safeTop = min(max(0, headerHeight), height * 0.82)

            // Most controls sit in the upper 72% of the body. Keep contrast
            // there, then release the depth in the empty lower optical lip.
            let fadeSpan = max(0, height - safeTop)
            let safeLocation = safeTop / height
            let fadeMidLocation = (safeTop + fadeSpan * 0.38) / height
            let fadeKneeLocation = (safeTop + fadeSpan * 0.72) / height
            let fadeLipLocation = (safeTop + fadeSpan * 0.92) / height

            // Centre extension: roughly the hardware width plus 130pt, clamped
            // to the available width. Its longer 56pt tail carries the black
            // down past the shoulders without pressing the page content.
            let extensionWidth = min(width, max(0, hardwareWidth) + 130)
            let extensionSpan = min(56, max(0, height - safeTop))
            let extensionEndLocation = (safeTop + extensionSpan) / height

            ZStack {
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: safeLocation),
                    .init(color: .black.opacity(0.86), location: fadeMidLocation),
                    .init(color: .black.opacity(0.74), location: fadeKneeLocation),
                    .init(color: .black.opacity(0.30), location: fadeLipLocation),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)

                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.10), location: 0.18),
                    .init(color: .black.opacity(0.34), location: 0.42),
                    .init(color: .black.opacity(0.40), location: 0.50),
                    .init(color: .black.opacity(0.34), location: 0.58),
                    .init(color: .black.opacity(0.10), location: 0.82),
                    .init(color: .clear, location: 1),
                ], startPoint: .leading, endPoint: .trailing)
                    .frame(width: extensionWidth)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: safeLocation),
                            .init(color: .black.opacity(0.52), location: (safeTop + extensionSpan * 0.45) / height),
                            .init(color: .clear, location: extensionEndLocation),
                        ], startPoint: .top, endPoint: .bottom)
                    }
            }
        }
    }

    @ViewBuilder
    private var baseSurface: some View {
        let glassShape = RoundedRectangle(cornerRadius: max(12, shape.panelCornerRadius), style: .continuous)
        let isBorderless = glassBorderless || glassPreset == .borderless
        let autoThemeGlass = !glassUserCustomized && glassPreset != .pureBlack && glassPreset != .siriFade
        if !effectiveGlassEnabled {
            shape.fill(.black)
        } else if reduceTransparency {
            shape.fill(Color(nsColor: .windowBackgroundColor))
        } else if #available(macOS 26.0, *) {
            // 使用原生 SwiftUI .glassEffect(.clear, in: RoundedRectangle) 获取真正的光学折射液态玻璃，
            // 配合窗口层完整活跃外观覆写，在非激活或置顶失焦时也不会退化为灰底。
            // 默认日间保持晶莹通透，夜间自动叠加暗色；用户手动调节后按自定义参数响应。
            Group {
                if autoThemeGlass {
                    if usesDarkGlassAppearance && !isBorderless {
                        Color.clear
                            .glassEffect(.clear.tint(Color.black.opacity(0.18)), in: glassShape)
                    } else {
                        Color.clear
                            .glassEffect(.clear, in: glassShape)
                    }
                } else if transmission >= 0.94 || isBorderless {
                    Color.clear
                        .glassEffect(.clear, in: glassShape)
                } else {
                    let effectiveTint = min(0.32, max(0.04, 0.05 + 0.27 * pow(1.0 - transmission, 1.20)))
                    let tintColor = usesDarkGlassAppearance
                        ? Color.black.opacity(effectiveTint)
                        : Color.white.opacity(effectiveTint * 0.55)
                    Color.clear
                        .glassEffect(.clear.tint(tintColor), in: glassShape)
                }
            }
            .background(HarborGlassRimController(borderless: isBorderless))
        } else {
            shape.fill(usesDarkGlassAppearance ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.regularMaterial))
        }
    }
}

/// 动态调整底层 CoreAnimation `glassBackground` 滤镜的边缘高光强度：
/// 开启「无框融屏」时将 `inputKeyFillHighlightAmount` 归零，消除系统液态玻璃自带的白色边框高光环，
/// 实现真正的无边框融屏效果。
struct HarborGlassRimController: NSViewRepresentable {
    let borderless: Bool

    func makeNSView(context: Context) -> RimProbeView {
        let view = RimProbeView()
        view.borderless = borderless
        return view
    }

    func updateNSView(_ nsView: RimProbeView, context: Context) {
        nsView.borderless = borderless
        nsView.scheduleApply()
    }

    final class RimProbeView: NSView {
        var borderless: Bool = false {
            didSet {
                if oldValue != borderless { scheduleApply() }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleApply()
        }

        override func layout() {
            super.layout()
            applyIfPossible()
        }

        func scheduleApply() {
            applyIfPossible()
            DispatchQueue.main.async { [weak self] in
                self?.applyIfPossible()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.applyIfPossible()
            }
        }

        private func applyIfPossible() {
            guard let rootLayer = superview?.layer ?? window?.contentView?.layer else { return }
            let targetHighlight: Double = borderless ? 0.0 : 0.4
            Self.updateGlassFilters(in: rootLayer, highlight: targetHighlight)
        }

        private static func updateGlassFilters(in layer: CALayer, highlight: Double) {
            if let filters = layer.filters {
                for filter in filters {
                    let obj = filter as AnyObject
                    let name = (obj.value(forKey: "name") as? String) ?? ""
                    let type = (obj.value(forKey: "type") as? String) ?? ""
                    if name.contains("glass") || type.contains("glass") {
                        obj.setValue(highlight, forKey: "inputKeyFillHighlightAmount")
                    }
                }
            }
            if let sublayers = layer.sublayers {
                for sub in sublayers {
                    updateGlassFilters(in: sub, highlight: highlight)
                }
            }
        }
    }
}

/// Authentic translucent Liquid Glass backing matching FloatingDockGlassSurface,
/// with continuous slider response for transparency, top darkness, coverage, and caustics.
private struct NotchGlassBacking: View {
    let darkAppearance: Bool
    let conversation: CGFloat
    let reduceTransparency: Bool
    let transparency: Double
    var topDarkness: Double = 0.24
    var blackCoverage: Double = 0.16
    var bottomCaustics: Double = 0.15
    var tint: Color? = nil
    var userCustomized: Bool = false

    var body: some View {
        if reduceTransparency {
            darkAppearance ? Color(red: 0.07, green: 0.08, blue: 0.10) : Color(red: 0.94, green: 0.95, blue: 0.97)
        } else {
            let emphasis = Double(conversation)
            let dark = min(1.0, max(0.0, topDarkness))
            let cov = min(0.90, max(0.0, blackCoverage))
            let clearness = min(1.0, max(0.0, transparency))

            let density = 1.0 - clearness
            let isSiriFade = dark >= 0.65 && cov >= 0.28
            let midTint = Color(red: 0.05, green: 0.06, blue: 0.09)

            ZStack {
                if !userCustomized {
                    if darkAppearance {
                        // 默认夜间模式：自动加上一层柔和暗色烟熏，避免过亮刺眼
                        LinearGradient(
                            stops: [
                                .init(color: Color.black.opacity(min(0.55, 0.38 + 0.08 * emphasis)), location: 0.0),
                                .init(color: midTint.opacity(min(0.38, 0.24 + 0.06 * emphasis)), location: 0.52),
                                .init(color: Color.clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        // 默认日间模式：保持晶莹通透，仅叠加极轻光学清亮层
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.08), location: 0.0),
                                .init(color: Color.white.opacity(0.02), location: 0.52),
                                .init(color: Color.clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else if isSiriFade {
                    // Siri AI 风格「上黑下透」：顶部衔接物理刘海顺滑压黑，下半部渐变转为纯透液态玻璃
                    let shoulderStop = max(0.14, min(0.45, cov * 0.60))
                    let fadeEnd = max(shoulderStop + 0.22, min(0.84, cov + 0.28))
                    let lowerTint = min(0.32, max(0.0, 0.26 * pow(density, 1.30) + 0.05 * emphasis))
                    LinearGradient(
                        stops: [
                            .init(color: Color.black.opacity(min(0.98, 0.72 + 0.26 * dark)), location: 0.0),
                            .init(color: Color.black.opacity(min(0.90, 0.52 + 0.36 * dark)), location: shoulderStop),
                            .init(color: midTint.opacity(max(lowerTint, 0.20 * dark)), location: (shoulderStop + fadeEnd) * 0.52),
                            .init(color: midTint.opacity(lowerTint), location: fadeEnd),
                            .init(color: Color.clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    // 用户自定义透明度/暗度：夜间叠黑，日间叠极轻白纱避免发黑发灰
                    let baseTop = min(0.66, max(0.0, 0.04 + 0.60 * pow(density, 1.05) + 0.08 * emphasis))
                    let baseMid = min(0.56, max(0.0, 0.02 + 0.50 * pow(density, 1.12) + 0.06 * emphasis))
                    let extraTopDark = dark * 0.14 * (1.0 - clearness * 0.55)
                    let topA = min(0.74, baseTop + extraTopDark)
                    let midLocation = max(0.32, min(0.68, 0.42 + cov * 0.24))

                    LinearGradient(
                        stops: darkAppearance
                            ? [
                                .init(color: Color.black.opacity(topA), location: 0.0),
                                .init(color: midTint.opacity(baseMid), location: midLocation),
                                .init(color: Color.clear, location: 1.0),
                            ]
                            : [
                                .init(color: Color.white.opacity(topA * 0.40), location: 0.0),
                                .init(color: Color.white.opacity(baseMid * 0.28), location: midLocation),
                                .init(color: Color.clear, location: 1.0),
                            ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }

                if bottomCaustics > 0.01 {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.93),
                            .init(color: (tint ?? Color.white).opacity(0.06 * bottomCaustics), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
    }
}

/// Countdown and hover illumination share the popup's existing glass outline.
struct CompactAlertEdgeLight: View {
    let shape: NotchShape
    let countdown: CompactAlertCountdown
    let hovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : HarborMotion.frameInterval(fps: 60),
                                    paused: countdown.isPaused || hovered)) { _ in
                let now = ContinuousClock.now
                let remaining = countdown.fractionRemaining(at: now)
                let fade = min(1, countdown.remaining(at: now) / .milliseconds(220))
                Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                    guard remaining > 0, size.width > 6, size.height > 6 else { return }
                    let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
                    let band = shape.path(in: bounds).trimmedPath(from: 0, to: remaining)
                    var context = context
                    context.opacity = fade
                    context.stroke(band, with: .color(.white.opacity(0.13)),
                                   style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    context.stroke(band, with: .linearGradient(
                        Gradient(colors: [.white.opacity(0.46), .white.opacity(0.9)]),
                        startPoint: CGPoint(x: bounds.midX, y: bounds.minY),
                        endPoint: CGPoint(x: bounds.midX, y: bounds.maxY)
                    ), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                }
            }
            .opacity(hovered ? 0 : 1)

            Canvas { context, size in
                guard size.width > 6, size.height > 6 else { return }
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
                let rim = shape.path(in: bounds)
                // 双层柔光描边替代离屏模糊滤镜，保持柔和光晕同时消除每帧 GPU 模糊开销
                context.stroke(rim, with: .color(.white.opacity(0.08)),
                               style: StrokeStyle(lineWidth: 5.5, lineJoin: .round))
                context.stroke(rim, with: .color(.white.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 2.8, lineJoin: .round))
                context.stroke(rim, with: .color(.white.opacity(0.36)),
                               style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
            }
            .opacity(hovered ? 1 : 0)
        }
        .animation(reduceMotion ? nil : HarborMotion.quick, value: hovered)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Fluorescent completion glow: wraps the entire Dynamic Island when visible,
/// or hugs the Notch U-edge when collapsed/hidden.
struct AgentCompletionHalo: View {
    enum Mode: Equatable {
        case fullIsland(CGSize)
        case notchEdge(CGSize)
    }

    let startedAt: Date
    let duration: TimeInterval
    let mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(startedAt: Date, duration: TimeInterval, cutout: CGSize) {
        self.startedAt = startedAt
        self.duration = duration
        self.mode = .notchEdge(cutout)
    }

    init(startedAt: Date, duration: TimeInterval, mode: Mode) {
        self.startedAt = startedAt
        self.duration = duration
        self.mode = mode
    }

    private var targetSize: CGSize {
        switch mode {
        case .fullIsland(let size), .notchEdge(let size):
            return CGSize(width: max(60, size.width), height: max(24, size.height))
        }
    }

    private var isFullIsland: Bool {
        if case .fullIsland = mode { return true }
        return false
    }

    var body: some View {
        let base = targetSize
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 30), paused: reduceMotion)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startedAt))
            let progress = min(1, elapsed / max(0.2, duration))
            let fade = reduceMotion ? 0.85 : notchPhase(progress, from: 0, to: 0.06)
                * (1 - notchPhase(progress, from: 0.84, to: 1))
            let breath = reduceMotion ? 0.92 : 0.88 + 0.12 * sin(elapsed * 3.6)
            let angle = Angle.degrees(reduceMotion ? 35 : elapsed * 115)

            Canvas { context, size in
                guard fade > 0.002 else { return }
                let padX: CGFloat = 22
                if isFullIsland {
                    let islandRect = CGRect(x: padX, y: 3, width: base.width, height: base.height)
                    let islandPath = NotchShape.panel(expanded: false).path(in: islandRect)
                    let center = CGPoint(x: islandRect.midX, y: islandRect.midY)
                    let aurora = Gradient(colors: [
                        Color(red: 0.16, green: 0.98, blue: 0.76),
                        Color(red: 0.14, green: 0.78, blue: 1.0),
                        Color(red: 0.48, green: 0.46, blue: 1.0),
                        Color(red: 0.20, green: 0.96, blue: 0.88),
                        Color(red: 0.16, green: 0.98, blue: 0.76),
                    ])

                    context.drawLayer { layer in
                        layer.opacity = Double(fade) * breath
                        layer.drawLayer { outer in
                            outer.addFilter(.blur(radius: 8.5))
                            outer.stroke(
                                islandPath,
                                with: .conicGradient(aurora, center: center, angle: angle),
                                style: StrokeStyle(lineWidth: 9.5, lineCap: .round, lineJoin: .round)
                            )
                        }
                        layer.drawLayer { mid in
                            mid.addFilter(.blur(radius: 3.0))
                            mid.stroke(
                                islandPath,
                                with: .conicGradient(aurora, center: center, angle: angle),
                                style: StrokeStyle(lineWidth: 4.0, lineCap: .round, lineJoin: .round)
                            )
                        }
                        layer.stroke(
                            islandPath,
                            with: .conicGradient(aurora, center: center, angle: angle),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                        )
                        layer.blendMode = .destinationOut
                        let innerPath = NotchShape.panel(expanded: false).path(in: islandRect.insetBy(dx: 0.6, dy: 0.6))
                        layer.fill(innerPath, with: .color(.white))
                        // The island's top edge sits against the menu bar's black
                        // strip. A ring lighting up there reads as a glowing seam
                        // on the screen bezel, so the halo is carved away over the
                        // first stretch and only the sides and bottom edge light.
                        // A gradient alone still left a visible wash across the
                        // top rim: at the top of a 14 pt ramp the cut is almost
                        // fully transparent, so the ring kept lighting the seam
                        // where the notch meets the bezel. Hold the cut at full
                        // strength for the first stretch above the edge and only
                        // then let the sides fade in.
                        let topCut = GraphicsContext.Shading.linearGradient(
                            Gradient(stops: [
                                .init(color: .white, location: 0),
                                .init(color: .white, location: 0.36),
                                .init(color: .white.opacity(0), location: 1),
                            ]),
                            startPoint: CGPoint(x: 0, y: 0),
                            endPoint: CGPoint(x: 0, y: islandRect.minY + 18)
                        )
                        layer.fill(
                            Path(CGRect(x: 0, y: 0, width: size.width, height: islandRect.minY + 19)),
                            with: topCut
                        )
                    }
                } else {
                    let camera = CGRect(x: (size.width - base.width) / 2, y: -14,
                                        width: base.width, height: base.height + 14)
                    let silhouette = NotchShape(topCornerRadius: 6, bottomCornerRadius: 10,
                                                topCornerIsConvex: true).path(in: camera)
                    let center = CGPoint(x: camera.midX, y: base.height * 0.5)
                    let edgeAurora = Gradient(colors: [
                        Color(red: 0.18, green: 0.98, blue: 0.78),
                        Color(red: 0.18, green: 0.80, blue: 1.0),
                        Color(red: 0.45, green: 0.52, blue: 1.0),
                        Color(red: 0.22, green: 0.96, blue: 0.84),
                        Color(red: 0.18, green: 0.98, blue: 0.78),
                    ])

                    context.drawLayer { halo in
                        halo.opacity = Double(fade) * breath
                        halo.drawLayer { bloom in
                            bloom.addFilter(.blur(radius: 6.5))
                            bloom.stroke(
                                silhouette,
                                with: .conicGradient(edgeAurora, center: center, angle: angle),
                                style: StrokeStyle(lineWidth: 8.5, lineCap: .round, lineJoin: .round)
                            )
                        }
                        halo.drawLayer { crisp in
                            crisp.addFilter(.blur(radius: 1.8))
                            crisp.stroke(
                                silhouette,
                                with: .conicGradient(edgeAurora, center: center, angle: angle),
                                style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
                            )
                        }
                        halo.stroke(
                            silhouette,
                            with: .conicGradient(edgeAurora, center: center, angle: angle),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
                        )
                        halo.blendMode = .destinationOut
                        halo.fill(silhouette, with: .color(.white))
                        // Same reasoning as the full island: the notch edge
                        // touches the bezel at the very top, and light there is
                        // the artefact being removed. Only the lower sides and
                        // the bottom rim keep their glow.
                        let topCut = GraphicsContext.Shading.linearGradient(
                            Gradient(stops: [
                                .init(color: .white, location: 0),
                                .init(color: .white, location: 0.36),
                                .init(color: .white.opacity(0), location: 1),
                            ]),
                            startPoint: CGPoint(x: 0, y: 0),
                            endPoint: CGPoint(x: 0, y: 18)
                        )
                        halo.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: 18)), with: topCut)
                    }
                }
            }
        }
        .frame(width: base.width + 44, height: base.height + (isFullIsland ? 24 : 20))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Preserves the light phase when a page settles or resumes real activity.
/// Shared by the Canvas fallback and the Metal optical surface.
struct NotchLightClock {
    private var accumulated: TimeInterval = 0
    private var runningSince: Date?

    func elapsed(at date: Date) -> TimeInterval {
        accumulated + (runningSince.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    mutating func setRunning(_ running: Bool, at date: Date) {
        if running {
            if runningSince == nil { runningSince = date }
        } else if runningSince != nil {
            accumulated = elapsed(at: date)
            runningSince = nil
        }
    }
}

/// One Canvas drives the shoulder and bottom lights. Static pages settle after
/// entry; active content can resume the same light phase across navigation.
private struct NotchWaveBands: View {
    var tint: Color?
    var reduceMotion: Bool
    var headerHeight: CGFloat
    /// Physical cutout width, used to place the shoulder's centre sag.
    var hardwareWidth: CGFloat
    var motionActive: Bool
    var musicSignal: MusicSpectrumSignal?
    @State private var clock = NotchLightClock()
    @State private var isEntering = true

    private var minimumFrameInterval: TimeInterval {
        isEntering || motionActive || musicSignal != nil ? 1.0 / 30.0 : 1.0 / 8.0
    }

    private static let steps = 72
    /// The bottom bands step back ~15% so the shoulder stays the focal light.
    private static let bottomBandOpacity: Double = 0.85

    var body: some View {
        TimelineView(.animation(minimumInterval: minimumFrameInterval, paused: reduceMotion)) { timeline in
            let music = (reduceMotion ? nil : musicSignal)?.lightResponse()
            let phase = reduceMotion ? 0.9 : clock.elapsed(at: timeline.date) * 1.15
            let time = phase
            Canvas { context, size in
                guard size.width > 0, size.height > 70 else { return }

                let ice = Color.white
                let violet = Color.white
                let warm = Color.white

                // Shoulder first: a short curved specular just under the header.
                Self.drawShoulder(
                    in: &context, size: size, time: time,
                    headerHeight: headerHeight, hardwareWidth: hardwareWidth,
                    warm: warm, cool: ice
                )

                let bands = music ?? .zero
                let musicWeight = min(1, max(0, Double((bands.max() - 0.02) / 0.15)))
                var bandContext = context
                let strip = CGRect(x: 0, y: size.height - 39, width: size.width, height: 35)
                bandContext.clip(to: Path(strip))
                var ambient = bandContext
                ambient.opacity = Self.bottomBandOpacity * (1 - 0.64 * musicWeight)
                Self.drawBand(
                    in: &ambient, size: size, time: time,
                    index: 0, colorA: ice, colorB: violet, core: warm, tint: nil
                )
                Self.drawBand(
                    in: &ambient, size: size, time: time,
                    index: 1, colorA: violet, colorB: ice, core: warm, tint: nil
                )
                Self.drawRidge(in: &ambient, size: size, time: time, warm: warm)

                if musicWeight > 0 {
                    let intervals = MusicSpectrumSignal.lightBandCount - 1
                    var band = Path()
                    for step in 0...Self.steps {
                        let fraction = CGFloat(step) / CGFloat(Self.steps)
                        let x = 0.025 + 0.95 * fraction
                        let position = min(1, max(0, (x - 0.14) / 0.72)) * CGFloat(intervals)
                        let left = min(Int(position), intervals - 1)
                        let t = position - CGFloat(left)
                        let blend = t * t * (3 - 2 * t)
                        let low = 0.8 * bands[left] + 0.1 * (bands[max(0, left - 1)] + bands[left + 1])
                        let high = 0.8 * bands[left + 1] + 0.1 * (bands[left] + bands[min(intervals, left + 2)])
                        let level = CGFloat(low) * (1 - blend) + CGFloat(high) * blend
                        let endFade = min(1, min(fraction, 1 - fraction) * 8)
                        let point = CGPoint(x: size.width * x, y: size.height - 4 - (14 + 10 * level) * endFade)
                        if step == 0 { band.move(to: point) } else { band.addLine(to: point) }
                    }
                    band.addLine(to: CGPoint(x: size.width * 0.975, y: size.height))
                    band.addLine(to: CGPoint(x: size.width * 0.025, y: size.height))
                    band.closeSubpath()
                    bandContext.opacity = 0.54 * musicWeight
                    bandContext.addFilter(.blur(radius: 4))
                    bandContext.fill(band, with: .linearGradient(
                        Gradient(colors: [.clear, .white.opacity(0.85), .white.opacity(0.50)]),
                        startPoint: CGPoint(x: 0, y: size.height - 29),
                        endPoint: CGPoint(x: 0, y: size.height)
                    ))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: reduceMotion, initial: true) { _, reduced in
            clock.setRunning(!reduced, at: Date())
        }
        .task {
            do { try await Task.sleep(for: .seconds(1.2)) }
            catch { return }
            isEntering = false
        }
    }

    /// A narrow white-warm core inside a faint cool halo, centred under the
    /// header and fading out toward both sides. Purely decorative; it does not
    /// sample the desktop or the album artwork. The light is slightly brighter
    /// as the panel opens, then settles without a second timeline. The centre
    /// sags ~4pt below the sides across the physical cutout width, echoing the
    /// curve where the black shoulder meets the glass.
    private static func drawShoulder(
        in context: inout GraphicsContext,
        size: CGSize,
        time: Double,
        headerHeight: CGFloat,
        hardwareWidth: CGFloat,
        warm: Color,
        cool: Color
    ) {
        // Reserve room for the sag so a short transitional frame keeps the
        // whole curve under the header and clear of the bottom bands.
        let dipDepth = 4.0
        let baseCenter = max(
            Double(headerHeight),
            min(Double(size.height) - 26 - dipDepth, Double(headerHeight) + 10.5)
        )
        // The sag spans the cutout only; outside it the shoulder stays flat.
        let dipHalfWidth = min(
            0.5,
            max(0.10, Double(max(0, hardwareWidth)) * 0.5 / Double(max(size.width, 1)))
        )
        let drift = sin(time * 0.11) * 0.032 + sin(time * 0.047 + 1.3) * 0.012
        let peak = min(0.70, max(0.30, 0.50 + drift))
        let coreHalfWidth = 0.085 // bright core spans ~17% of the panel width
        // Opens a touch brighter, then eases back instead of staying at full.
        let settle = 0.86 + 0.14 * exp(-time * 0.5)

        let centerline: (Double) -> Double = { u in
            let arc = (u - 0.5) * (u - 0.5) * 4
            let edgeDistance = abs(u - 0.5) / dipHalfWidth
            let dip = edgeDistance >= 1 ? 0 : 0.5 * (1 + cos(edgeDistance * .pi))
            return baseCenter + arc * 2.2 + dipDepth * dip + sin(time * 0.22) * 0.35
        }

        // Cool, blurred halo. It stays under the title and transport buttons.
        var halo = context
        halo.addFilter(.blur(radius: 4.5))
        halo.fill(
            ribbon(size: size, centerline: centerline, halfThickness: 3.2),
            with: shading(size: size, stops: [
                (0, .clear),
                (max(0.0, peak - coreHalfWidth * 2.4), .clear),
                (max(0.0, peak - coreHalfWidth * 1.5), cool.opacity(0.10 * settle)),
                (peak, cool.opacity(0.17 * settle)),
                (min(1.0, peak + coreHalfWidth * 1.5), cool.opacity(0.10 * settle)),
                (min(1.0, peak + coreHalfWidth * 2.4), .clear),
                (1, .clear),
            ])
        )

        // Narrow warm heart.
        context.fill(
            ribbon(size: size, centerline: centerline, halfThickness: 1.15),
            with: shading(size: size, stops: [
                (0, .clear),
                (max(0.0, peak - coreHalfWidth * 1.9), .clear),
                (max(0.0, peak - coreHalfWidth * 1.1), cool.opacity(0.10 * settle)),
                (max(0.0, peak - coreHalfWidth * 0.5), warm.opacity(0.30 * settle)),
                (peak, .white.opacity(0.55 * settle)),
                (min(1.0, peak + coreHalfWidth * 0.5), warm.opacity(0.30 * settle)),
                (min(1.0, peak + coreHalfWidth * 1.1), cool.opacity(0.10 * settle)),
                (min(1.0, peak + coreHalfWidth * 1.9), .clear),
                (1, .clear),
            ])
        )
    }

    private static func drawBand(
        in context: inout GraphicsContext,
        size: CGSize,
        time: Double,
        index: Int,
        colorA: Color,
        colorB: Color,
        core: Color,
        tint: Color?
    ) {
        let bottom = Double(size.height)
        let first = index == 0

        // Distinct centre, thickness, curvature and phase per band.
        let center = first ? 8.8 : 15.2
        let halfThickness = first ? 2.0 : 2.9
        let curvature = first ? 1.8 : -2.5
        let frequency = first ? 3.4 : 2.6
        let phase = first ? 0.0 : 2.2

        let centerline: (Double) -> Double = { u in
            let envelope = sin(u * .pi)
            let wave = sin(u * frequency * .pi + time * 0.95 + phase)
            let travel = sin(u * 1.5 * .pi - time * 0.58 + phase) * 0.34
            return bottom - center + (wave * curvature + travel) * envelope
        }

        // Wide soft halo: light gathers as a loose lobe, slides, then dissolves.
        let haloPeak = movingPeak(time: time, phase: phase + 0.6, span: 0.30, rate: 0.49)
        var halo = context
        halo.addFilter(.blur(radius: first ? 2.4 : 3.2))
        halo.fill(
            ribbon(size: size, centerline: centerline, halfThickness: halfThickness * 3.0),
            with: shading(size: size, stops: [
                (0, .clear),
                (max(0.02, haloPeak - 0.32), colorA.opacity(first ? 0.10 : 0.08)),
                (haloPeak, colorB.opacity(0.18)),
                (min(0.98, haloPeak + 0.28), colorA.opacity(0.08)),
                (1, .clear),
            ])
        )

        // A restrained cover-colour reflection, only while music is playing.
        if let tint, !first {
            let reflectionPeak = movingPeak(time: time, phase: phase + 1.9, span: 0.26, rate: 0.33)
            var reflection = context
            reflection.addFilter(.blur(radius: 4.5))
            reflection.fill(
                ribbon(size: size, centerline: centerline, halfThickness: halfThickness * 3.8),
                with: shading(size: size, stops: [
                    (0, .clear),
                    (max(0.02, reflectionPeak - 0.24), .clear),
                    (reflectionPeak, tint.opacity(0.16)),
                    (min(0.98, reflectionPeak + 0.24), .clear),
                    (1, .clear),
                ])
            )
        }

        // Narrow moving peak: the visible concentration of light inside the band.
        let peak = movingPeak(time: time, phase: phase + 1.1, span: 0.32, rate: 0.64)
        context.fill(
            ribbon(size: size, centerline: centerline, halfThickness: halfThickness),
            with: shading(size: size, stops: [
                (0, .clear),
                (max(0.02, peak - 0.26), colorA.opacity(first ? 0.16 : 0.13)),
                (max(0.05, peak - 0.10), colorB.opacity(0.30)),
                (max(0.06, peak - 0.035), core.opacity(0.38)),
                (peak, core.opacity(first ? 0.62 : 0.52)),
                (min(0.94, peak + 0.035), colorB.opacity(0.32)),
                (min(0.97, peak + 0.20), colorA.opacity(0.13)),
                (1, .clear),
            ])
        )
    }

    private static func drawRidge(
        in context: inout GraphicsContext,
        size: CGSize,
        time: Double,
        warm: Color
    ) {
        let bottom = Double(size.height)
        let center = 12.4
        let centerline: (Double) -> Double = { u in
            let envelope = sin(u * .pi)
            return bottom - center + sin(u * 2.2 * .pi - time * 0.82 + 4.1) * 1.4 * envelope
        }
        let peak = movingPeak(time: time, phase: 4.6, span: 0.32, rate: 0.74)
        context.fill(
            ribbon(size: size, centerline: centerline, halfThickness: 0.4),
            with: shading(size: size, stops: [
                (0, .clear),
                (max(0.02, peak - 0.20), warm.opacity(0.10)),
                (max(0.06, peak - 0.04), .white.opacity(0.50)),
                (peak, warm.opacity(0.78)),
                (min(0.94, peak + 0.04), .white.opacity(0.48)),
                (min(0.98, peak + 0.20), warm.opacity(0.10)),
                (1, .clear),
            ])
        )
    }

    private static func ribbon(
        size: CGSize,
        centerline: (Double) -> Double,
        halfThickness: Double
    ) -> Path {
        var leading: [CGPoint] = []
        var trailing: [CGPoint] = []
        leading.reserveCapacity(steps + 1)
        trailing.reserveCapacity(steps + 1)

        for step in 0...steps {
            let u = Double(step) / Double(steps)
            let taper = sin(u * .pi) // transparent ends
            let x = u * Double(size.width)
            let y = centerline(u)
            let thickness = halfThickness * taper
            leading.append(CGPoint(x: x, y: y - thickness))
            trailing.append(CGPoint(x: x, y: y + thickness))
        }

        var path = Path()
        path.move(to: leading[0])
        for point in leading.dropFirst() { path.addLine(to: point) }
        for point in trailing.reversed() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }

    private static func shading(
        size: CGSize,
        stops: [(Double, Color)]
    ) -> GraphicsContext.Shading {
        GraphicsContext.Shading.linearGradient(
            Gradient(stops: stops.map { Gradient.Stop(color: $0.1, location: $0.0) }),
            startPoint: .zero,
            endPoint: CGPoint(x: size.width, y: 0)
        )
    }

    /// A lobe that slides across the band and narrows as it dissipates.
    private static func movingPeak(
        time: Double,
        phase: Double,
        span: Double,
        rate: Double
    ) -> Double {
        let primary = sin(time * rate + phase)
        let secondary = sin(time * rate * 0.47 + phase * 1.7) * 0.25
        return min(0.76, max(0.24, 0.5 + (primary * 0.75 + secondary) * span))
    }
}

/// Restrained feedback for controls on the main glass surface; no second blur.
struct NotchControlStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        // The envelope latches one click into a full click pulse, which is what
        // glyph moves and the pressed glyph pose read.
        HarborPressEnvelope(pressed: configuration.isPressed) {
            configuration.label
                .opacity(isEnabled ? 1 : 0.4)
                .harborButtonMotion(pressed: configuration.isPressed)
                .contentShape(Rectangle())
        }
    }
}

/// A thin raised surface over the shared shell. It reuses the panel's
/// translucency and reserves contrast for the actual button footprint.
struct NotchControlSurface<S: InsettableShape>: View {
    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    /// Increased contrast hardens the rim instead of relying on the gradient.
    private var rimBoost: Double { contrast == .increased ? 0.16 : 0 }
    var shape: S
    var emphasized = false
    var isHovered = false

    var body: some View {
        if usesSharedGlassShell && !reduceTransparency {
            shape
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity((isHovered ? 0.24 : emphasized ? 0.18 : 0.11) + rimBoost), location: 0),
                            .init(color: .white.opacity(emphasized ? 0.06 : 0.025), location: 0.48),
                            .init(color: .black.opacity(isHovered ? 0.08 : 0.18), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity((isHovered || emphasized ? 0.46 : 0.26) + rimBoost), location: 0),
                                .init(color: .white.opacity(0.06), location: 0.52),
                                .init(color: .white.opacity(0.16), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                }
                .background(.black.opacity(emphasized ? 0.26 : 0.20), in: shape)
        } else {
            shape.fill(.primary.opacity(isHovered ? 0.14 : emphasized ? 0.11 : 0.055))
        }
    }
}

/// True only for expanded content mounted on the shared clear-glass shell.
/// The collapsed HUD, hardware header and settings leave this false, so their
/// original foreground treatment is untouched.
private struct SharedGlassShellEnvironmentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var usesSharedGlassShell: Bool {
        get { self[SharedGlassShellEnvironmentKey.self] }
        set { self[SharedGlassShellEnvironmentKey.self] = newValue }
    }
}

/// A 1pt contact shadow for small foreground glyphs on clear glass. It is a
/// no-op whenever the shared shell is inactive (glass off, Reduce Transparency
/// or first launch), so those paths render exactly as before. Apply it to the
/// glyph or text itself, never to a card, cover or video surface.
struct SharedGlassForeground: ViewModifier {
    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    var opacity: Double = 0.32

    @ViewBuilder
    func body(content: Content) -> some View {
        if usesSharedGlassShell {
            content.shadow(color: .black.opacity(opacity), radius: 1, x: 0, y: 1)
        } else {
            content
        }
    }
}

extension View {
    func sharedGlassForeground(opacity: Double = 0.32) -> some View {
        modifier(SharedGlassForeground(opacity: opacity))
    }
}

private extension NotchShape {
    func softEdgeHighlight(colors: [Color], opacity: Double) -> some View {
        self.stroke(
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
            lineWidth: 1
        )
        .blur(radius: 0.8)
        .opacity(opacity)
    }
}
