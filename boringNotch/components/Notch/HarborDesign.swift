import AppKit
import Defaults
import SwiftUI

/// The notch draws its own chrome, which is exactly where an app drifts away
/// from the platform: hand-picked point sizes, hand-mixed glass, one-off
/// springs. These tokens are the single place the shell reads those values
/// from, so a change lands everywhere at once and follows the system settings
/// (text size, contrast, transparency) instead of overriding them.
enum HarborMetrics {
    /// Everything sits on a 4 pt grid; 2 pt is the only half step allowed.
    enum Space {
        static let hair: CGFloat = 2
        static let tight: CGFloat = 4
        static let snug: CGFloat = 6
        static let base: CGFloat = 8
        static let roomy: CGFloat = 12
        static let loose: CGFloat = 16
    }

    /// A child corner radius must be the parent's minus the inset, otherwise
    /// nested shapes read as two unrelated curves.
    static func concentric(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(0, outer - inset)
    }

    /// The radii the shell actually uses. Five steps, one centre of curvature:
    /// a 9.5 pt control pill inside a 20 pt rail reads as the same material,
    /// because the ratio matches what the platform draws.
    enum Radius {
        /// Inside a 29 pt control: the selection pill.
        static let pill: CGFloat = 9.5
        /// A small button face.
        static let control: CGFloat = 11
        /// An inset card on glass.
        static let card: CGFloat = 15
        /// The popover / expanded panel itself.
        static let panel: CGFloat = 20
        /// Hairline capsule, edge handles.
        static let hairline: CGFloat = 6
    }

    /// Strokes are one physical pixel or a hair thinner; anything heavier turns
    /// a glass edge into a painted border.
    enum Stroke {
        static let rim: CGFloat = 0.75
        static let contour: CGFloat = 0.5
    }

    static let hairline: CGFloat = 1
}

extension View {
    /// System text styles are what make an app feel native: they follow the
    /// user's text size, and they pick the right optical cut of SF. Fixed point
    /// sizes look fine at 100% and break at 130%, so small chrome type goes
    /// through here — same designed base size, still scaling.
    func harborFont(_ size: CGFloat,
                    weight: Font.Weight = .regular,
                    relativeTo style: Font.TextStyle = .caption,
                    design: Font.Design = .default) -> some View {
        modifier(HarborScaledFont(size: size, weight: weight, relativeTo: style, design: design))
    }

    /// A hairline that stays one physical pixel at any scale.
    func harborHairline(_ color: Color = .primary.opacity(0.12)) -> some View {
        overlay(alignment: .bottom) {
            Rectangle().fill(color).frame(height: HarborMetrics.hairline).allowsHitTesting(false)
        }
    }
}

private struct HarborScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight
    private let design: Font.Design

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle, design: Font.Design) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
        self.design = design
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: design))
    }
}

/// Liquid Glass as iOS/macOS 26 define it: optical crystal transparency or
/// calibrated diffusion, a whisper-thin dark outer contour for separation over
/// bright wallpapers, and a crisp 315° dual-lobe specular meniscus rim.
/// Always yields to Reduce Transparency and Increased Contrast.
struct HarborGlassSpec {
    var reduceTransparency: Bool = false
    var contrast: ColorSchemeContrast = .standard
    var dark: Bool = true

    var rimTop: Double {
        if contrast == .increased { return dark ? 0.78 : 0.98 }
        return dark ? 0.54 : 0.92
    }
    var rimSide: Double {
        if contrast == .increased { return dark ? 0.28 : 0.42 }
        return dark ? 0.14 : 0.26
    }
    /// The lit belly. A rim that fades to nothing at the bottom loses volume:
    /// glass catches internal caustics underneath as well as overhead light.
    var rimBottom: Double {
        if contrast == .increased { return dark ? 0.46 : 0.76 }
        return dark ? 0.28 : 0.58
    }
    /// Subtle hairline outer contour keeping light glass readable on white
    /// windows and dark glass grounded on bright wallpapers.
    var edge: Double {
        if contrast == .increased { return dark ? 0.62 : 0.26 }
        return dark ? 0.42 : 0.12
    }
    var specular: Double {
        if contrast == .increased { return dark ? 0.52 : 0.72 }
        return dark ? 0.34 : 0.50
    }
    /// The meniscus: a 2–4 pt sheen immediately under the top rim. Pure GPU
    /// gradient — never a blur pass — so animating layers stay locked at 120 Hz.
    var meniscus: Double {
        if contrast == .increased { return dark ? 0.32 : 0.44 }
        return dark ? 0.18 : 0.30
    }
    /// Subtle bottom caustic lift for floating capsules and inset cards.
    var innerShade: Double { dark ? 0.18 : 0.05 }
    var bodyTop: Double {
        if reduceTransparency { return dark ? 0.34 : 0.96 }
        return dark ? 0.27 : 0.86
    }
    var bodyBottom: Double {
        if reduceTransparency { return dark ? 0.30 : 0.90 }
        return dark ? 0.11 : 0.55
    }
}

/// Native motion: the platform's spring curves rather than one-off easings.
enum HarborMotion {
    /// Four speeds, one rhythm: iOS keeps a control's press, its state change
    /// and a full surface transition on the same curve family so nothing feels
    /// borrowed from another app. Everything below is interruptible by design:
    /// the values are plain `Animation`s handed to state changes, never timers,
    /// so a second tap mid-flight retargets from wherever the layer is.
    ///
    /// Every token is a spring, because that is what the system uses: since
    /// iOS 17 SwiftUI's own transitions default to `spring(duration:bounce:)`,
    /// and the presets below are the same standardised curves UIKit and
    /// AppKit hand to their controls. A cubic-bezier ease is the one thing
    /// that instantly reads as "not made by Apple" - it decelerates on a fixed
    /// schedule instead of settling with weight.
    static let micro = Animation.snappy(duration: 0.14, extraBounce: 0)
    static let quick = Animation.snappy(duration: 0.20, extraBounce: 0.04)
    static let snappy = Animation.snappy(duration: 0.26, extraBounce: 0.08)
    static let bouncy = Animation.bouncy(duration: 0.42, extraBounce: 0.18)
    static let smooth = Animation.smooth(duration: 0.32)
    static let settle = Animation.spring(duration: 0.42, bounce: 0.10)
    /// Low bounce, short response: the curve to use when a gesture can reverse
    /// halfway, because overshoot on a reversed drag reads as a bounce-back.
    /// `interactive` is the pointer equivalent: it keeps gesture velocity, so
    /// a drag released mid-flick continues at the speed of the finger instead
    /// of restarting from zero.
    static let reversible = Animation.interactiveSpring(response: 0.30, dampingFraction: 0.88, blendDuration: 0.10)
    /// Shape changes — a button growing into a bar, a chip into a card. Slower
    /// than `reversible` and a touch springier, the way iOS 27 grows a control
    /// out of the thing you tapped.
    static let morph = Animation.spring(duration: 0.38, bounce: 0.14)

    /// Travel, not shape change: a selection pill sliding between two slots, a
    /// panel settling into its new height. Damped just below critical so it
    /// lands with weight and stops — no wobble, because the eye is tracking an
    /// edge across the screen, and any overshoot reads as a misalignment.
    static let glide = Animation.spring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.10)

    /// Pointer feedback: tiny, immediate, and interruptible. `interactive`
    /// keeps whatever velocity the pointer already had, so moving off a control
    /// reverses from where it got to instead of restarting.
    static let hover = Animation.interactiveSpring(response: 0.20, dampingFraction: 0.86, blendDuration: 0.06)

    /// Stagger for content that arrives after its container: the container
    /// lands on `morph`, the pieces follow 18 ms apart.
    static func stagger(_ index: Int, step: Double = 0.018) -> Animation {
        morph.delay(Double(max(0, index)) * step)
    }

    /// System-wide Reduce Motion. Views can read it from the environment, but
    /// the helper calls below are often made in places that never declared it,
    /// so they ask the same source AppKit does.
    static var systemReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Never animate when the system asked for stillness. Used at every call
    /// site that does not already carry an `@Environment` copy of the setting.
    static func respecting(_ animation: Animation?) -> Animation? {
        systemReduceMotion ? nil : animation
    }

    /// Adaptive frame interval for `TimelineView`: delivers full smoothness on
    /// AC / normal power and automatically halves cadence in macOS Low Power Mode.
    static func frameInterval(fps: Double) -> TimeInterval {
        let safeFPS = max(1, fps)
        let scale = ProcessInfo.processInfo.isLowPowerModeEnabled ? 2.0 : 1.0
        return scale / safeFPS
    }
}

/// `withAnimation` that honours Reduce Motion.
func harborAnimate(_ animation: Animation? = HarborMotion.snappy, _ body: () -> Void) {
    withAnimation(HarborMotion.respecting(animation), body)
}

extension View {
    /// `.animation` that honours Reduce Motion without every view having to
    /// declare the environment value.
    func harborAnimation<V: Equatable>(_ animation: Animation?, value: V) -> some View {
        self.animation(HarborMotion.respecting(animation), value: value)
    }
}

extension AnyTransition {
    /// A control item growing out of the trailing edge of the thing it came
    /// from: small, transparent, anchored where the parent button sits.
    static func harborMorphItem(index: Int) -> AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.2, anchor: .trailing)
                .combined(with: .opacity)
                .animation(HarborMotion.stagger(index)),
            removal: .opacity.animation(HarborMotion.micro)
        )
    }

    /// A list row arriving: a short rise plus a delay that grows with position,
    /// so a batch lands as a ripple instead of a wall. Capped at five rows -
    /// past that the user is already reading the last one, not watching it.
    static func harborListRow(index: Int) -> AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 5))
                .animation(HarborMotion.stagger(min(index, 5), step: 0.022)),
            removal: .opacity.combined(with: .scale(scale: 0.98))
                .animation(HarborMotion.micro)
        )
    }
}

/// The iOS half of the language, kept separate from the notch-specific tokens
/// so the two never get mixed up: iOS geometry is continuous, its cards are
/// 16 pt, and an empty screen always leads with a soft emblem before words.
enum HarborIOS {
    enum Radius {
        static let card: CGFloat = 16
        static let tile: CGFloat = 10
    }

    static let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
    static let tileShape = RoundedRectangle(cornerRadius: Radius.tile, style: .continuous)

    static let rowHeight: CGFloat = 40
    static let rowInset: CGFloat = 12
    static let emblemSize: CGFloat = 44
}

/// iOS empty state: tinted circle, symbol, one bold line, one quiet line.
struct HarborEmptyState: View {
    var symbol: String
    var title: String
    var message: String?
    var tint: Color?

    var body: some View {
        VStack(spacing: HarborMetrics.Space.base) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(width: HarborIOS.emblemSize, height: HarborIOS.emblemSize)
                HarborIcon(systemName: symbol)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(tint ?? Color.secondary)
            }
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                if let message {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message.map { "\(title)，\($0)" } ?? title)
    }
}

/// iOS 的内嵌分组卡片：12 pt 连续圆角、5% 的填充、一圈 1 pt 发丝边。菜单里
/// 每块内容都套这一层，才像同一张卡片表上的几条记录，而不是几个各自漂浮的
/// 半透明框。降低透明度打开时改成实心填充，避免内容花掉。
struct HarborMenuCardSurface: ViewModifier {
    var radius: CGFloat = 12
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.primary.opacity(reduceTransparency ? 0.09 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.055), lineWidth: 1)
            )
    }
}

extension View {
    func harborMenuCard(radius: CGFloat = 12) -> some View {
        modifier(HarborMenuCardSurface(radius: radius))
    }

    func harborLiquidGlassCard(radius: CGFloat = 15, emphasized: Bool = false) -> some View {
        modifier(HarborLiquidGlassCard(radius: radius, emphasized: emphasized))
    }
}

// MARK: - Adaptive Light / Dark Semantic Palette

/// Calibrated semantic ink, surface, divider, and accent tokens for both Light and Dark modes.
/// Never relies on naive color inversion or muddy grays.
///
/// The three ink levels are the whole hierarchy: a label, its supporting value,
/// and the metadata that is meant to be found only when looked for. They are
/// held far enough apart to survive a translucent backdrop — on glass, a 60%
/// and a 70% ink are the same colour to the eye, so the steps here are wider
/// than a flat background would need.
struct HarborPalette {
    let scheme: ColorScheme
    var isDark: Bool { scheme == .dark }

    /// Level 1 — the one thing the surface is about.
    var primary: Color {
        isDark ? Color.white : Color(red: 0.07, green: 0.08, blue: 0.10)
    }

    /// Level 2 — values, timings, the line under the title. Reads as a second
    /// voice, never as disabled.
    var secondary: Color {
        isDark ? Color.white.opacity(0.74) : Color(red: 0.13, green: 0.15, blue: 0.19).opacity(0.88)
    }

    /// Level 3 — counts, hints, chevrons. Present, quiet, never competing.
    var tertiary: Color {
        isDark ? Color.white.opacity(0.48) : Color(red: 0.21, green: 0.24, blue: 0.30).opacity(0.68)
    }

    /// The three ink levels, addressable as a value so views can carry a level
    /// instead of three separate opacity numbers.
    func color(for level: HarborTextLevel) -> Color {
        switch level {
        case .primary: return primary
        case .secondary: return secondary
        case .tertiary: return tertiary
        }
    }

    var hairline: Color {
        isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
    }

    var subtleFill: Color {
        isDark ? Color.white.opacity(0.065) : Color.white.opacity(0.56)
    }

    var activeFill: Color {
        isDark ? Color.white.opacity(0.16) : Color.white.opacity(0.86)
    }

    var trackFill: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)
    }

    var emerald: Color {
        isDark ? Color(red: 0.16, green: 0.92, blue: 0.48) : Color(red: 0.04, green: 0.62, blue: 0.31)
    }

    var emeraldBright: Color {
        isDark ? Color(red: 0.24, green: 0.97, blue: 0.56) : Color(red: 0.08, green: 0.72, blue: 0.38)
    }

    var amber: Color {
        isDark ? Color(red: 0.99, green: 0.68, blue: 0.22) : Color(red: 0.82, green: 0.45, blue: 0.02)
    }

    var blue: Color {
        isDark ? Color(red: 0.28, green: 0.62, blue: 1.00) : Color(red: 0.08, green: 0.42, blue: 0.88)
    }

    var crimson: Color {
        isDark ? Color(red: 0.96, green: 0.32, blue: 0.32) : Color(red: 0.82, green: 0.16, blue: 0.18)
    }

    var outerRim: Color {
        isDark ? Color.black.opacity(0.52) : Color.black.opacity(0.14)
    }
}

/// The three ink levels, named so a call site says what the text *is* rather
/// than what colour it should be.
enum HarborTextLevel {
    case primary, secondary, tertiary
}

private struct HarborTextLevelModifier: ViewModifier {
    var level: HarborTextLevel
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.foregroundStyle(HarborPalette(scheme: colorScheme).color(for: level))
    }
}

extension View {
    /// Applies one of the three calibrated ink levels for the current scheme.
    /// Prefer this over `.opacity()` on `.primary`: opacity compounds with the
    /// glass behind the text and drifts between light and dark.
    func harborText(_ level: HarborTextLevel) -> some View {
        modifier(HarborTextLevelModifier(level: level))
    }
}

// MARK: - Shared Liquid Glass Rim

/// One rim, drawn the same way everywhere: a lit top arc, quiet sides, a lit
/// belly, plus an optional meniscus band a few points high.
///
/// Everything here is a gradient or a stroke, so it composits on the GPU with
/// no raster pass. That matters because these rims sit on layers that animate
/// on every scroll, hover and page change — a blur or a drop shadow on the same
/// layer would force a re-render per frame and drop the panel off 120 Hz.
struct HarborLiquidRim<S: InsettableShape>: View {
    var shape: S
    var spec: HarborGlassSpec
    var lineWidth: CGFloat = HarborMetrics.Stroke.rim
    /// Height of the sheen band under the top rim; `nil` draws the rim alone.
    var sheenBand: CGFloat? = nil
    /// Overrides the spec's meniscus strength for this surface.
    var sheenOpacity: Double? = nil
    /// A hairline dark contour outside the rim. Off for surfaces that already
    /// sit on a dark panel, where a contour would double the edge.
    var contour: Bool = false
    /// Apple iOS 26 style 315° dual-lobe specular catchlight + opposite exit arc.
    var dualSpecular: Bool = true
    /// Scales the whole rim. Large surfaces (a dock panel) want a quieter edge
    /// than a 20 pt capsule, because the same alpha over a longer perimeter
    /// reads much brighter.
    var intensity: Double = 1

    var body: some View {
        let strong = sheenOpacity ?? spec.meniscus
        let gain = max(0, intensity)
        ZStack {
            // Base vertical meniscus stroke giving glass consistent thickness top-to-bottom.
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: Color.white.opacity(spec.rimTop * gain * (dualSpecular ? 0.72 : 1.0)), location: 0.0),
                        .init(color: Color.white.opacity(spec.rimSide * gain), location: 0.30),
                        .init(color: (spec.dark ? Color.white : Color.black).opacity((spec.dark ? 0.05 : 0.08) * gain), location: 0.60),
                        .init(color: Color.white.opacity(spec.rimBottom * gain * (dualSpecular ? 0.78 : 1.0)), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: lineWidth
            )

            // Inner Fresnel thickness bevel: gives floating capsules & sheets a convex
            // carved-glass edge without any blur or offscreen raster pass.
            if dualSpecular, gain > 0.001 {
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color(red: 0.90, green: 0.96, blue: 1.0).opacity((spec.dark ? 0.075 : 0.22) * gain), location: 0.0),
                            .init(color: Color.white.opacity((spec.dark ? 0.025 : 0.08) * gain), location: 0.24),
                            .init(color: Color.clear, location: 0.50),
                            .init(color: Color.white.opacity((spec.dark ? 0.03 : 0.10) * gain), location: 0.80),
                            .init(color: Color(red: 0.94, green: 0.97, blue: 1.0).opacity((spec.dark ? 0.065 : 0.18) * gain), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2.2
                )
            }

            // Diagonal 315° dual-lobe specular highlight (sharp top-left catchlight + subtle bottom-right exit bounce)
            // with whisper-thin optical crown dispersion tint.
            if dualSpecular, gain > 0.001 {
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(min(1.0, spec.rimTop * gain * 1.12)), location: 0.0),
                            .init(color: Color(red: 0.88, green: 0.96, blue: 1.0).opacity(spec.specular * gain * 0.46), location: 0.14),
                            .init(color: Color.clear, location: 0.34),
                            .init(color: Color.clear, location: 0.72),
                            .init(color: Color(red: 1.0, green: 0.98, blue: 0.95).opacity(spec.rimBottom * gain * 0.86), location: 0.92),
                            .init(color: Color.white.opacity(min(1.0, spec.rimBottom * gain * 1.08)), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: max(0.75, lineWidth)
                )
            }

            if let band = sheenBand, strong > 0.001, gain > 0.001 {
                shape
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(strong * gain), location: 0.0),
                                .init(color: Color.white.opacity(strong * 0.30 * gain), location: 0.56),
                                .init(color: Color.clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .mask(alignment: .top) {
                        Rectangle().frame(height: max(1, band))
                    }
            }

            if contour, gain > 0.001 {
                shape.stroke(
                    Color.black.opacity(max(spec.edge, spec.dark ? 0.44 : 0.14) * min(1.0, max(0.55, gain))),
                    lineWidth: HarborMetrics.Stroke.contour
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Pinched Surface-Tension Liquid Silhouette

/// Organic liquid-glass silhouette: gently pulls inward along the mid-waist to convey
/// fluid surface tension rather than a rigid rounded rectangle or standard capsule.
struct HarborSurfaceTensionShape: Shape {
    var cornerRadius: CGFloat = 20
    var pinch: CGFloat = 2.4

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(cornerRadius, pinch) }
        set { cornerRadius = newValue.first; pinch = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, min(rect.width, rect.height) * 0.42)
        let px = min(pinch, rect.width * 0.03)
        let py = min(pinch * 0.35, rect.height * 0.015)

        var p = Path()
        // Start top-left after corner
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        // Top edge with subtle inward surface-tension dip
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - r, y: rect.minY),
            control: CGPoint(x: rect.midX, y: rect.minY + py)
        )
        // Top-right corner
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + r),
            control: CGPoint(x: rect.maxX, y: rect.minY)
        )
        // Right edge with gentle inward waist pinch
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY - r),
            control: CGPoint(x: rect.maxX - px, y: rect.midY)
        )
        // Bottom-right corner
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - r, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        // Bottom edge with subtle inward dip
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + r, y: rect.maxY),
            control: CGPoint(x: rect.midX, y: rect.maxY - py)
        )
        // Bottom-left corner
        p.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - r),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        // Left edge with gentle inward waist pinch
        p.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.minY + r),
            control: CGPoint(x: rect.minX + px, y: rect.midY)
        )
        // Top-left corner
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + r, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        p.closeSubpath()
        return p
    }
}

// MARK: - Popover Glass Surface (True High-Transparency Liquid Glass)

/// Fallback behind-window translucent backdrop for macOS < 26.
struct HarborVisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.state = .active
    }
}

/// Unified Apple iOS 26 / macOS 26 Liquid Glass surface used across the menu bar popover,
/// floating dock, desktop lyrics tray, quota HUD, and sheets.
/// Single-pass `.glassEffect` (`.clear` ↔ `.regular` switched via `frost`) with zero muddy
/// double-stacked legacy `NSVisualEffectView`, calibrated Day pearl / Night obsidian readability
/// scrim, bottom caustics, and 315° dual-lobe specular meniscus rim.
struct HarborLiquidGlassSurface<S: InsettableShape>: View {
    var shape: S
    var cornerRadius: CGFloat = HarborMetrics.Radius.panel
    var scheme: ColorScheme
    var preset: NotchGlassPreset = .clearFlow
    var transparency: Double = 0.82
    var frost: Double = 0.24
    var readability: Double = 0.55
    var edgeHighlight: Double = 0.85
    var bottomCaustics: Double = 0.15
    var borderless: Bool = false
    var userCustomized: Bool = false
    var controlsNativeRim: Bool = false
    var rimIntensity: Double = 1.0
    var minReadability: Double = 0.0
    var maxTransparency: Double = 1.0
    var fallbackTint: Color? = nil

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isDark: Bool { scheme == .dark }
    private var isBorderless: Bool { borderless || preset == .borderless }
    private var t: Double { max(0.0, min(maxTransparency, transparency)) }
    private var f: Double { max(0.0, min(1.0, frost)) }
    private var r: Double { max(minReadability, min(1.0, readability)) }
    private var rimGain: Double { max(0.0, min(1.0, edgeHighlight)) * rimIntensity }
    private var caustics: Double { max(0.0, min(1.0, bottomCaustics)) }

    var body: some View {
        let pearlTint = Color(red: 0.96, green: 0.978, blue: 1.0)
        let obsidianMid = Color(red: 0.025, green: 0.036, blue: 0.062)

        if reduceTransparency || preset == .pureBlack {
            shape
                .fill(preset == .pureBlack
                      ? Color(red: 0.03, green: 0.032, blue: 0.045)
                      : (isDark
                         ? Color(red: 0.06, green: 0.068, blue: 0.085)
                         : Color(red: 0.955, green: 0.962, blue: 0.978)))
                .overlay {
                    if !isBorderless && preset != .pureBlack {
                        shape.strokeBorder(HarborPalette(scheme: scheme).hairline, lineWidth: 1)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            let autoThemeGlass = !userCustomized && preset != .pureBlack && preset != .siriFade
            let density = 1.0 - t
            let usesRegular = f >= 0.48
            let spec = HarborGlassSpec(reduceTransparency: reduceTransparency, contrast: contrast, dark: isDark)

            // Guard boost gently lifts legibility over noisy wallpapers even when transparency is high.
            let guardBoost = r * (0.16 + 0.24 * t)

            ZStack {
                // 1. Single-pass native macOS 26 Liquid Glass compositor base.
                if #available(macOS 26.0, *) {
                    let glassTintAlpha: Double = {
                        if isDark {
                            let base = autoThemeGlass ? 0.10 : (0.03 + 0.20 * pow(density, 1.15))
                            return min(0.36, base + 0.08 * r + 0.08 * f)
                        } else {
                            let base = autoThemeGlass ? 0.10 : (0.04 + 0.22 * pow(density, 1.15))
                            return min(0.42, base + 0.08 * r + 0.12 * f)
                        }
                    }()
                    let baseGlass: Glass = usesRegular ? .regular : .clear
                    let effectiveGlass: Glass = glassTintAlpha < 0.015
                        ? baseGlass
                        : baseGlass.tint((fallbackTint ?? (isDark ? obsidianMid : pearlTint)).opacity(glassTintAlpha))
                    ZStack {
                        Color.clear
                            .glassEffect(effectiveGlass, in: shape)
                        if f > 0.14 {
                            let frostedAlpha = isDark
                                ? min(0.22, (f - 0.14) * 0.20)
                                : min(0.30, (f - 0.14) * 0.28)
                            shape.fill(isDark
                                ? Color(red: 0.055, green: 0.068, blue: 0.102).opacity(frostedAlpha)
                                : pearlTint.opacity(frostedAlpha))
                        }
                    }
                    .background {
                        if controlsNativeRim {
                            HarborGlassRimController(
                                borderless: isBorderless,
                                highlightAmount: isBorderless ? 0.0 : edgeHighlight * 0.62
                            )
                        }
                    }
                } else {
                    HarborVisualEffectBackdrop(material: isDark ? .hudWindow : .popover)
                        .clipShape(shape)
                }

                // 2. Calibrated Day crystal-pearl / Night sapphire-obsidian readability scrim.
                if autoThemeGlass {
                    shape.fill(
                        LinearGradient(
                            stops: isDark
                                ? [
                                    .init(color: Color.black.opacity(min(0.62, 0.22 + r * 0.24 + (1.0 - t) * 0.14)), location: 0.0),
                                    .init(color: obsidianMid.opacity(min(0.44, 0.10 + r * 0.15 + (1.0 - t) * 0.10)), location: 0.50),
                                    .init(color: obsidianMid.opacity(min(0.28, 0.04 + r * 0.09 + (1.0 - t) * 0.08)), location: 1.0),
                                ]
                                : [
                                    .init(color: pearlTint.opacity(min(0.60, 0.18 + r * 0.22 + (1.0 - t) * 0.18)), location: 0.0),
                                    .init(color: pearlTint.opacity(min(0.46, 0.09 + r * 0.14 + (1.0 - t) * 0.14)), location: 0.54),
                                    .init(color: pearlTint.opacity(min(0.38, 0.05 + r * 0.10 + (1.0 - t) * 0.12)), location: 1.0),
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else if preset == .siriFade {
                    let lowerTint = min(0.44, max(0.03, 0.22 * pow(density, 1.22) + 0.14 * r))
                    shape.fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.black.opacity(0.86), location: 0.0),
                                .init(color: Color.black.opacity(0.58), location: 0.26),
                                .init(color: obsidianMid.opacity(max(lowerTint, 0.20)), location: 0.56),
                                .init(color: obsidianMid.opacity(lowerTint * 0.56), location: 0.88),
                                .init(color: obsidianMid.opacity(lowerTint * 0.24), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    let topDark = min(0.76, 0.04 + 0.56 * pow(density, 1.10) + guardBoost * 0.90)
                    let midDark = min(0.60, 0.02 + 0.42 * pow(density, 1.18) + guardBoost * 0.68)
                    let botDark = min(0.42, 0.24 * pow(density, 1.26) + guardBoost * 0.40)
                    let topLight = min(0.78, 0.06 + 0.54 * pow(density, 1.08) + guardBoost * 0.90)
                    let midLight = min(0.64, 0.03 + 0.44 * pow(density, 1.15) + guardBoost * 0.68)
                    let botLight = min(0.54, 0.02 + 0.36 * pow(density, 1.20) + guardBoost * 0.52)
                    let obsidianFloor = preset == .obsidian ? (isDark ? 0.16 : 0.06) : 0.0

                    shape.fill(
                        LinearGradient(
                            stops: isDark
                                ? [
                                    .init(color: Color.black.opacity(min(0.86, topDark + obsidianFloor)), location: 0.0),
                                    .init(color: obsidianMid.opacity(min(0.70, midDark + obsidianFloor * 0.8)), location: 0.54),
                                    .init(color: obsidianMid.opacity(min(0.54, botDark + obsidianFloor * 0.7)), location: 1.0),
                                ]
                                : [
                                    .init(color: pearlTint.opacity(min(0.84, topLight + obsidianFloor)), location: 0.0),
                                    .init(color: pearlTint.opacity(min(0.72, midLight + obsidianFloor * 0.8)), location: 0.54),
                                    .init(color: pearlTint.opacity(min(0.62, botLight + obsidianFloor * 0.6)), location: 1.0),
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                // 3. Subtle optical meniscus crescent along the top lip + bottom glass caustics bounce.
                if !isBorderless {
                    shape.fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity((isDark ? 0.10 : 0.36) * max(0.35, edgeHighlight)), location: 0.0),
                                .init(color: Color.white.opacity((isDark ? 0.025 : 0.11) * max(0.35, edgeHighlight)), location: 0.08),
                                .init(color: Color.clear, location: 0.18),
                                .init(color: Color.clear, location: 0.78),
                                .init(color: Color.white.opacity((isDark ? 0.11 : 0.28) * max(0.15, caustics)), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                // 4. Unified 315° dual-lobe specular meniscus rim & hairline outer contour.
                if !isBorderless && rimGain > 0.01 {
                    HarborLiquidRim(
                        shape: shape,
                        spec: spec,
                        lineWidth: isDark ? 0.82 : 0.92,
                        sheenBand: min(14, max(6, cornerRadius * 0.42)),
                        sheenOpacity: spec.meniscus * (isDark ? 0.82 : 1.05),
                        contour: true,
                        dualSpecular: true,
                        intensity: rimGain
                    )
                }
            }
            .clipShape(shape)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Menu bar Agent Usage popover surface backed by the unified `HarborLiquidGlassSurface`.
struct HarborPopoverLiquidGlassBackground: View {
    var cornerRadius: CGFloat? = nil
    var scheme: ColorScheme? = nil
    @Default(.liquidGlassCornerRadius) private var configuredCornerRadius
    @Default(.notchGlassPreset) private var glassPreset
    @Default(.siriGlassTransparency) private var glassTransparency
    @Default(.liquidGlassFrost) private var glassFrost
    @Default(.liquidGlassReadability) private var glassReadability
    @Default(.notchEdgeHighlight) private var edgeHighlight
    @Default(.notchBottomCaustics) private var bottomCaustics
    @Default(.notchGlassBorderless) private var glassBorderless
    @Default(.notchGlassUserCustomized) private var glassUserCustomized
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let radius = CGFloat(cornerRadius ?? configuredCornerRadius)
        let resolvedScheme = scheme ?? colorScheme
        HarborLiquidGlassSurface(
            shape: RoundedRectangle(cornerRadius: radius, style: .continuous),
            cornerRadius: radius,
            scheme: resolvedScheme,
            preset: glassPreset,
            transparency: glassTransparency,
            frost: glassFrost,
            readability: glassReadability,
            edgeHighlight: edgeHighlight,
            bottomCaustics: bottomCaustics,
            borderless: glassBorderless,
            userCustomized: glassUserCustomized,
            controlsNativeRim: true,
            rimIntensity: resolvedScheme == .dark ? 0.92 : 1.08,
            minReadability: 0.24
        )
    }
}

/// 内嵌液态玻璃卡片：适配上黑下透的夜间/日间双模式，保证透明区域文字依然清晰锐利。
struct HarborLiquidGlassCard: ViewModifier {
    var radius: CGFloat = HarborMetrics.Radius.card
    var emphasized: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isDark: Bool { colorScheme == .dark }

    private var spec: HarborGlassSpec {
        HarborGlassSpec(reduceTransparency: reduceTransparency, contrast: contrast, dark: isDark)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        if reduceTransparency {
            content
                .background(
                    shape.fill(isDark
                               ? Color(red: 0.10, green: 0.11, blue: 0.13)
                               : Color(red: 0.92, green: 0.93, blue: 0.95))
                )
                .overlay(shape.strokeBorder(HarborPalette(scheme: colorScheme).hairline, lineWidth: 1))
        } else {
            content
                .background {
                    ZStack {
                        // Dark-mode uses sheer deep sapphire-obsidian backing; Light-mode uses crisp translucent pearl glass without chalky fog.
                        shape.fill(
                            isDark
                                ? Color(red: 0.025, green: 0.036, blue: 0.062).opacity(emphasized ? 0.30 : 0.22)
                                : Color(red: 0.97, green: 0.985, blue: 1.0).opacity(emphasized ? 0.46 : 0.34)
                        )
                        // Top inner reflection: narrow and bright at the very rim,
                        // gone by a quarter of the height. A wide wash is what
                        // makes hand-mixed glass look like fog.
                        shape.fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(isDark ? (emphasized ? 0.095 : 0.055) : (emphasized ? 0.36 : 0.24)), location: 0.0),
                                    .init(color: Color.white.opacity(isDark ? 0.02 : 0.07), location: 0.14),
                                    .init(color: Color.clear, location: 0.28),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        // Belly caustic: the card needs a floor, otherwise a
                        // translucent panel on white paper has no lower edge.
                        shape.fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.clear, location: 0.68),
                                    .init(color: Color.white.opacity(isDark ? 0.055 : 0.18), location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
                .overlay {
                    // One rim, same construction as every other glass surface:
                    // inner Fresnel bevel, 315° dual-lobe specular catchlight, and quiet contact contour.
                    HarborLiquidRim(
                        shape: shape,
                        spec: spec,
                        lineWidth: HarborMetrics.Stroke.rim,
                        sheenBand: max(5, radius * 0.46),
                        sheenOpacity: spec.meniscus * (emphasized ? 1.15 : 0.90),
                        contour: true,
                        dualSpecular: true,
                        intensity: isDark ? 0.88 : 1.02
                    )
                }
        }
    }
}

// MARK: - Jelly Press & Drag-Over-Text Optical Lens Modifiers

private struct HarborControlHoveredKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var harborControlHovered: Bool {
        get { self[HarborControlHoveredKey.self] }
        set { self[HarborControlHoveredKey.self] = newValue }
    }
}

/// Jelly-like elastic press deformation + automatic hover propagation so nested
/// Lucide Animated icons play their hover animation whenever the parent button is hovered.
struct HarborJellyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HarborJellyButtonContainer(pressed: configuration.isPressed) {
            configuration.label
        }
    }
}

private struct HarborJellyButtonContainer<Content: View>: View {
    let pressed: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let activePress = pressed && !reduceMotion
        HarborPressEnvelope(pressed: pressed) {
            content()
                .environment(\.harborControlHovered, isHovered)
                .scaleEffect(
                    x: activePress ? 1.014 : 1.0,
                    y: activePress ? 0.968 : 1.0,
                    anchor: .center
                )
                .animation(
                    reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72, blendDuration: 0.08),
                    value: pressed
                )
                .onHover { inside in
                    isHovered = inside
                }
        }
    }
}

/// Dragging across content in Liquid Glass mode creates a live convex optical lens
/// that magnifies text with subtle RGB chromatic dispersion along its edge.
struct HarborLiquidLensDragModifier: ViewModifier {
    @Default(.liquidGlassIOR) private var ior
    @Default(.liquidGlassDispersion) private var dispersion
    @Default(.liquidGlassThickness) private var thickness
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var pointer: CGPoint = .zero
    @State private var strength: Double = 0

    func body(content: Content) -> some View {
        let enabled = !reduceMotion && !reduceTransparency && NotchOpticalSupport.isAvailable
        content
            .modifier(LiquidLensEffectLayer(
                enabled: enabled && strength > 0.001,
                pointer: pointer,
                strength: strength,
                ior: ior,
                dispersion: dispersion,
                thickness: thickness
            ))
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .local)
                    .onChanged { value in
                        guard enabled else { return }
                        pointer = value.location
                        if strength < 1 {
                            withAnimation(.snappy(duration: 0.16, extraBounce: 0.12)) {
                                strength = 1
                            }
                        }
                    }
                    .onEnded { _ in
                        withAnimation(.spring(duration: 0.34, bounce: 0.28)) {
                            strength = 0
                        }
                    }
            )
    }
}

private struct LiquidLensEffectLayer: ViewModifier {
    let enabled: Bool
    let pointer: CGPoint
    let strength: Double
    let ior: Double
    let dispersion: Double
    let thickness: Double

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *), enabled {
            content.layerEffect(
                ShaderLibrary.default.liquidGlassLensDistort(
                    .float4(Float(pointer.x), Float(pointer.y), 46.0, Float(strength)),
                    .float4(Float(ior), Float(dispersion), Float(thickness), 0)
                ),
                maxSampleOffset: CGSize(width: 24, height: 24)
            )
        } else {
            content
        }
    }
}

extension View {
    func harborLiquidLensDrag() -> some View {
        modifier(HarborLiquidLensDragModifier())
    }
}

// MARK: - Lucide 24×24 Uniform-Stroke Linear Icon System

/// Unified Lucide linear icons (24×24 viewBox, round lineCap, round lineJoin, consistent stroke weight).
enum LucideGlyph: String {
    case layoutGrid
    case barChart3
    case zap
    case zapOff
    case scanFace
    case cpu
    case layers
    case thermometer
    case wind
    case gauge
    case hardDrive
    case arrowLeftRight
    case refreshCw
    case settings
    case pin
    case pinOff
    case chevronRight
    case chevronsUpDown
    case arrowUpRight
    case plug
    case batteryCharging
    case battery
    case laptop
    case lock
    case lockOpen
    case shieldCheck
    case fingerprint
    case keyRound
    case accessibility
    case checkCircle2
    case circleDashed
    case eyeOff
    case scan
    case sun
    case moon
    case monitor
    case droplets
    case layers2
    case network
}

struct LucideIcon: View {
    let glyph: LucideGlyph
    var size: CGFloat = 14
    var strokeWidth: CGFloat = 1.75
    var isHovered: Bool? = nil

    @Environment(\.harborControlHovered) private var parentHovered
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selfHovered = false
    @State private var pulseStep = false

    private var activeHover: Bool {
        (isHovered ?? false) || parentHovered || selfHovered
    }

    var body: some View {
        let active = activeHover && !reduceMotion
        LucideShape(glyph: glyph)
            .trim(from: 0, to: active && usesStrokePulse ? (pulseStep ? 1.0 : 0.72) : 1.0)
            .stroke(
                style: StrokeStyle(
                    lineWidth: strokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: size, height: size)
            .scaleEffect(
                x: active ? hoverScale.width : 1.0,
                y: active ? hoverScale.height : 1.0
            )
            .rotationEffect(.degrees(active ? hoverDegrees : 0))
            .offset(
                x: active ? hoverOffset.width : 0,
                y: active ? hoverOffset.height : 0
            )
            .animation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.42), value: activeHover)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: pulseStep)
            .onHover { inside in
                selfHovered = inside
            }
            .onChange(of: activeHover) { _, nowHovered in
                guard nowHovered, usesStrokePulse, !reduceMotion else {
                    pulseStep = false
                    return
                }
                pulseStep = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    pulseStep = true
                }
            }
            .accessibilityHidden(true)
    }

    private var usesStrokePulse: Bool {
        switch glyph {
        case .zap, .batteryCharging, .scanFace, .scan, .fingerprint, .shieldCheck, .checkCircle2, .network:
            return true
        default:
            return false
        }
    }

    private var hoverDegrees: Double {
        switch glyph {
        case .settings: 90
        case .refreshCw: 180
        case .sun: 45
        case .moon: -18
        case .layoutGrid: 12
        case .zap, .batteryCharging: -10
        case .keyRound: -22
        case .pin, .pinOff: -15
        case .lock, .lockOpen: -8
        case .gauge: 16
        case .circleDashed: 60
        default: 0
        }
    }

    private var hoverScale: CGSize {
        switch glyph {
        case .barChart3: CGSize(width: 1.04, height: 1.14)
        case .thermometer: CGSize(width: 1.0, height: 1.12)
        case .scanFace, .scan, .fingerprint, .cpu, .hardDrive, .droplets: CGSize(width: 1.10, height: 1.10)
        case .zap, .batteryCharging: CGSize(width: 1.12, height: 1.12)
        case .shieldCheck, .checkCircle2: CGSize(width: 1.09, height: 1.09)
        default: CGSize(width: 1.06, height: 1.06)
        }
    }

    private var hoverOffset: CGSize {
        switch glyph {
        case .chevronRight, .wind: CGSize(width: 2.0, height: 0)
        case .arrowUpRight: CGSize(width: 1.6, height: -1.6)
        case .chevronsUpDown, .thermometer, .barChart3: CGSize(width: 0, height: -1.5)
        case .plug, .pin: CGSize(width: 0, height: 1.4)
        case .arrowLeftRight: CGSize(width: 1.5, height: 0)
        default: .zero
        }
    }
}

private struct LucideShape: Shape {
    let glyph: LucideGlyph

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        func rrect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: rect.minX + x * sx, y: rect.minY + y * sy, width: w * sx, height: h * sy),
                 cornerRadius: r * min(sx, sy))
        }
        func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: rect.minX + (cx - r) * sx, y: rect.minY + (cy - r) * sy,
                                   width: 2 * r * sx, height: 2 * r * sy))
        }
        var p = Path()
        switch glyph {
        case .layoutGrid:
            p.addPath(rrect(3, 3, 7, 7, 1.5))
            p.addPath(rrect(14, 3, 7, 7, 1.5))
            p.addPath(rrect(14, 14, 7, 7, 1.5))
            p.addPath(rrect(3, 14, 7, 7, 1.5))
        case .barChart3:
            p.move(to: pt(3, 3)); p.addLine(to: pt(3, 21)); p.addLine(to: pt(21, 21))
            p.move(to: pt(18, 17)); p.addLine(to: pt(18, 9))
            p.move(to: pt(13, 17)); p.addLine(to: pt(13, 5))
            p.move(to: pt(8, 17)); p.addLine(to: pt(8, 14))
        case .zap:
            p.move(to: pt(13, 2)); p.addLine(to: pt(3, 14)); p.addLine(to: pt(12, 14))
            p.addLine(to: pt(11, 22)); p.addLine(to: pt(21, 10)); p.addLine(to: pt(12, 10))
            p.closeSubpath()
        case .zapOff:
            p.move(to: pt(10.5, 5)); p.addLine(to: pt(13, 2)); p.addLine(to: pt(12, 10)); p.addLine(to: pt(21, 10)); p.addLine(to: pt(16, 16))
            p.move(to: pt(8, 8)); p.addLine(to: pt(3, 14)); p.addLine(to: pt(12, 14)); p.addLine(to: pt(11, 22)); p.addLine(to: pt(14.5, 18))
            p.move(to: pt(2, 2)); p.addLine(to: pt(22, 22))
        case .scanFace:
            p.move(to: pt(3, 7)); p.addLine(to: pt(3, 5)); p.addQuadCurve(to: pt(5, 3), control: pt(3, 3)); p.addLine(to: pt(7, 3))
            p.move(to: pt(17, 3)); p.addLine(to: pt(19, 3)); p.addQuadCurve(to: pt(21, 5), control: pt(21, 3)); p.addLine(to: pt(21, 7))
            p.move(to: pt(21, 17)); p.addLine(to: pt(21, 19)); p.addQuadCurve(to: pt(19, 21), control: pt(21, 21)); p.addLine(to: pt(17, 21))
            p.move(to: pt(7, 21)); p.addLine(to: pt(5, 21)); p.addQuadCurve(to: pt(3, 19), control: pt(3, 21)); p.addLine(to: pt(3, 17))
            p.move(to: pt(9, 9)); p.addLine(to: pt(9, 9.5))
            p.move(to: pt(15, 9)); p.addLine(to: pt(15, 9.5))
            p.move(to: pt(8, 14)); p.addQuadCurve(to: pt(16, 14), control: pt(12, 17.5))
        case .cpu:
            p.addPath(rrect(4, 4, 16, 16, 2))
            p.addPath(rrect(9, 9, 6, 6, 1))
            for x in [9.0, 15.0] {
                p.move(to: pt(x, 2)); p.addLine(to: pt(x, 4))
                p.move(to: pt(x, 20)); p.addLine(to: pt(x, 22))
            }
            for y in [9.0, 15.0] {
                p.move(to: pt(2, y)); p.addLine(to: pt(4, y))
                p.move(to: pt(20, y)); p.addLine(to: pt(22, y))
            }
        case .layers:
            p.move(to: pt(12, 2)); p.addLine(to: pt(2, 7)); p.addLine(to: pt(12, 12)); p.addLine(to: pt(22, 7)); p.closeSubpath()
            p.move(to: pt(2, 12)); p.addLine(to: pt(12, 17)); p.addLine(to: pt(22, 12))
            p.move(to: pt(2, 17)); p.addLine(to: pt(12, 22)); p.addLine(to: pt(22, 17))
        case .thermometer:
            p.move(to: pt(14, 14.76)); p.addLine(to: pt(14, 4)); p.addQuadCurve(to: pt(10, 4), control: pt(12, 1.8)); p.addLine(to: pt(10, 14.76))
            p.addPath(circle(12, 17.5, 3.5))
        case .wind:
            p.move(to: pt(2, 8)); p.addLine(to: pt(14, 8)); p.addQuadCurve(to: pt(14, 4), control: pt(17, 6))
            p.move(to: pt(2, 12)); p.addLine(to: pt(19, 12)); p.addQuadCurve(to: pt(19, 8), control: pt(22, 10))
            p.move(to: pt(2, 16)); p.addLine(to: pt(12, 16)); p.addQuadCurve(to: pt(12, 20), control: pt(15, 18))
        case .gauge:
            p.move(to: pt(12, 14)); p.addLine(to: pt(16, 10))
            p.addArc(center: pt(12, 14), radius: 8.5 * min(sx, sy), startAngle: .degrees(155), endAngle: .degrees(25), clockwise: false)
        case .hardDrive:
            p.addPath(rrect(2, 13, 20, 7, 2))
            p.move(to: pt(5.45, 5.11)); p.addLine(to: pt(2, 13))
            p.move(to: pt(18.55, 5.11)); p.addLine(to: pt(22, 13))
            p.move(to: pt(5.45, 5.11)); p.addLine(to: pt(18.55, 5.11))
            p.move(to: pt(6, 16.5)); p.addLine(to: pt(6.5, 16.5))
            p.move(to: pt(10, 16.5)); p.addLine(to: pt(10.5, 16.5))
        case .arrowLeftRight:
            p.move(to: pt(8, 3)); p.addLine(to: pt(4, 7)); p.addLine(to: pt(8, 11))
            p.move(to: pt(4, 7)); p.addLine(to: pt(20, 7))
            p.move(to: pt(16, 21)); p.addLine(to: pt(20, 17)); p.addLine(to: pt(16, 13))
            p.move(to: pt(20, 17)); p.addLine(to: pt(4, 17))
        case .refreshCw:
            p.addArc(center: pt(12, 12), radius: 8.2 * min(sx, sy), startAngle: .degrees(-135), endAngle: .degrees(145), clockwise: false)
            p.move(to: pt(17, 4)); p.addLine(to: pt(21, 4)); p.addLine(to: pt(21, 8))
        case .settings:
            p.addPath(circle(12, 12, 3.2))
            p.addPath(circle(12, 12, 7.6))
            for idx in 0..<8 {
                let a = Double(idx) * .pi / 4.0
                p.move(to: pt(12 + 7.6 * cos(a), 12 + 7.6 * sin(a)))
                p.addLine(to: pt(12 + 9.8 * cos(a), 12 + 9.8 * sin(a)))
            }
        case .pin:
            p.move(to: pt(12, 17)); p.addLine(to: pt(12, 22))
            p.move(to: pt(5, 17)); p.addLine(to: pt(19, 17))
            p.move(to: pt(7, 17)); p.addLine(to: pt(9, 11)); p.addLine(to: pt(8, 4)); p.addLine(to: pt(16, 4)); p.addLine(to: pt(15, 11)); p.addLine(to: pt(17, 17))
        case .pinOff:
            p.move(to: pt(12, 17)); p.addLine(to: pt(12, 22))
            p.move(to: pt(5, 17)); p.addLine(to: pt(15, 17))
            p.move(to: pt(9, 4)); p.addLine(to: pt(16, 4)); p.addLine(to: pt(15, 11))
            p.move(to: pt(2, 2)); p.addLine(to: pt(22, 22))
        case .chevronRight:
            p.move(to: pt(9, 6)); p.addLine(to: pt(15, 12)); p.addLine(to: pt(9, 18))
        case .chevronsUpDown:
            p.move(to: pt(7, 15)); p.addLine(to: pt(12, 20)); p.addLine(to: pt(17, 15))
            p.move(to: pt(7, 9)); p.addLine(to: pt(12, 4)); p.addLine(to: pt(17, 9))
        case .arrowUpRight:
            p.move(to: pt(7, 17)); p.addLine(to: pt(17, 7))
            p.move(to: pt(7, 7)); p.addLine(to: pt(17, 7)); p.addLine(to: pt(17, 17))
        case .plug:
            p.move(to: pt(12, 22)); p.addLine(to: pt(12, 17))
            p.move(to: pt(9, 8)); p.addLine(to: pt(9, 2))
            p.move(to: pt(15, 8)); p.addLine(to: pt(15, 2))
            p.move(to: pt(6, 8)); p.addLine(to: pt(18, 8)); p.addLine(to: pt(18, 11))
            p.addQuadCurve(to: pt(12, 17), control: pt(18, 17))
            p.addQuadCurve(to: pt(6, 11), control: pt(6, 17))
            p.closeSubpath()
        case .batteryCharging:
            p.addPath(rrect(2, 7, 16, 10, 2))
            p.move(to: pt(22, 11)); p.addLine(to: pt(22, 13))
            p.move(to: pt(11, 9)); p.addLine(to: pt(8.5, 12)); p.addLine(to: pt(11.5, 12)); p.addLine(to: pt(9, 15))
        case .battery:
            p.addPath(rrect(2, 7, 16, 10, 2))
            p.move(to: pt(22, 11)); p.addLine(to: pt(22, 13))
            p.move(to: pt(6, 10)); p.addLine(to: pt(6, 14))
            p.move(to: pt(10, 10)); p.addLine(to: pt(10, 14))
        case .laptop:
            p.addPath(rrect(4, 4, 16, 11, 2))
            p.move(to: pt(2, 19)); p.addLine(to: pt(22, 19))
        case .lock:
            p.addPath(rrect(4, 11, 16, 10, 2))
            p.move(to: pt(8, 11)); p.addLine(to: pt(8, 7)); p.addQuadCurve(to: pt(16, 7), control: pt(12, 2)); p.addLine(to: pt(16, 11))
        case .lockOpen:
            p.addPath(rrect(4, 11, 16, 10, 2))
            p.move(to: pt(8, 11)); p.addLine(to: pt(8, 7)); p.addQuadCurve(to: pt(15.5, 5.5), control: pt(11.5, 2.2))
        case .shieldCheck:
            p.move(to: pt(12, 2)); p.addLine(to: pt(4, 5)); p.addLine(to: pt(4, 12))
            p.addQuadCurve(to: pt(12, 22), control: pt(4, 18.5))
            p.addQuadCurve(to: pt(20, 12), control: pt(20, 18.5))
            p.addLine(to: pt(20, 5)); p.closeSubpath()
            p.move(to: pt(9, 12)); p.addLine(to: pt(11, 14)); p.addLine(to: pt(15.5, 9.5))
        case .fingerprint:
            p.addArc(center: pt(12, 12), radius: 8.5 * min(sx, sy), startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
            p.addArc(center: pt(12, 12), radius: 5.5 * min(sx, sy), startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            p.move(to: pt(12, 11)); p.addLine(to: pt(12, 19))
            p.move(to: pt(8.5, 13)); p.addLine(to: pt(8.5, 18))
            p.move(to: pt(15.5, 13)); p.addLine(to: pt(15.5, 17.5))
        case .keyRound:
            p.addPath(circle(8, 15, 4.5))
            p.move(to: pt(11.5, 11.5)); p.addLine(to: pt(20, 3))
            p.move(to: pt(17, 6)); p.addLine(to: pt(19.5, 8.5))
            p.move(to: pt(14.5, 8.5)); p.addLine(to: pt(16.5, 10.5))
        case .accessibility:
            p.addPath(circle(12, 4.5, 1.8))
            p.move(to: pt(5, 9)); p.addLine(to: pt(19, 9))
            p.move(to: pt(12, 9)); p.addLine(to: pt(12, 15))
            p.move(to: pt(12, 15)); p.addLine(to: pt(8.5, 21))
            p.move(to: pt(12, 15)); p.addLine(to: pt(15.5, 21))
        case .checkCircle2:
            p.addPath(circle(12, 12, 9))
            p.move(to: pt(8.5, 12.2)); p.addLine(to: pt(11, 14.7)); p.addLine(to: pt(15.8, 9.6))
        case .circleDashed:
            for idx in 0..<6 {
                let start = Double(idx) * 60.0 + 10.0
                p.addArc(center: pt(12, 12), radius: 9 * min(sx, sy), startAngle: .degrees(start), endAngle: .degrees(start + 32), clockwise: false)
            }
        case .eyeOff:
            p.move(to: pt(3, 12)); p.addQuadCurve(to: pt(21, 12), control: pt(12, 4.5))
            p.move(to: pt(3, 12)); p.addQuadCurve(to: pt(21, 12), control: pt(12, 19.5))
            p.move(to: pt(3, 3)); p.addLine(to: pt(21, 21))
        case .scan:
            p.move(to: pt(3, 7)); p.addLine(to: pt(3, 5)); p.addQuadCurve(to: pt(5, 3), control: pt(3, 3)); p.addLine(to: pt(7, 3))
            p.move(to: pt(17, 3)); p.addLine(to: pt(19, 3)); p.addQuadCurve(to: pt(21, 5), control: pt(21, 3)); p.addLine(to: pt(21, 7))
            p.move(to: pt(21, 17)); p.addLine(to: pt(21, 19)); p.addQuadCurve(to: pt(19, 21), control: pt(21, 21)); p.addLine(to: pt(17, 21))
            p.move(to: pt(7, 21)); p.addLine(to: pt(5, 21)); p.addQuadCurve(to: pt(3, 19), control: pt(3, 21)); p.addLine(to: pt(3, 17))
            p.addPath(circle(12, 12, 3))
        case .sun:
            p.addPath(circle(12, 12, 4))
            for idx in 0..<8 {
                let a = Double(idx) * .pi / 4.0
                p.move(to: pt(12 + 7.2 * cos(a), 12 + 7.2 * sin(a)))
                p.addLine(to: pt(12 + 9.6 * cos(a), 12 + 9.6 * sin(a)))
            }
        case .moon:
            p.move(to: pt(19.5, 14.5))
            p.addQuadCurve(to: pt(9.5, 4.5), control: pt(10, 14))
            p.addArc(center: pt(12, 12), radius: 8.2 * min(sx, sy), startAngle: .degrees(-105), endAngle: .degrees(20), clockwise: true)
        case .monitor:
            p.addPath(rrect(2, 3, 20, 14, 2))
            p.move(to: pt(8, 21)); p.addLine(to: pt(16, 21))
            p.move(to: pt(12, 17)); p.addLine(to: pt(12, 21))
        case .droplets:
            p.move(to: pt(12, 2.5))
            p.addQuadCurve(to: pt(18, 14.5), control: pt(18, 9.5))
            p.addArc(center: pt(12, 14.5), radius: 6 * min(sx, sy), startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
            p.addQuadCurve(to: pt(12, 2.5), control: pt(6, 9.5))
        case .layers2:
            p.move(to: pt(12, 3)); p.addLine(to: pt(3, 8.5)); p.addLine(to: pt(12, 14)); p.addLine(to: pt(21, 8.5)); p.closeSubpath()
            p.move(to: pt(3, 14.5)); p.addLine(to: pt(12, 20)); p.addLine(to: pt(21, 14.5))
        case .network:
            p.addPath(circle(12, 12, 9))
            p.move(to: pt(3, 12)); p.addLine(to: pt(21, 12))
            p.move(to: pt(12, 3)); p.addQuadCurve(to: pt(12, 21), control: pt(16.5, 12))
            p.move(to: pt(12, 3)); p.addQuadCurve(to: pt(12, 21), control: pt(7.5, 12))
        }
        return p
    }
}

// MARK: - Morphicons Polar-Interpolation Stateful Icon

/// Uses Morphicons polar path interpolation (`HarborMorphShape`) to morph smoothly
/// between two Lucide outlines (e.g. Lock ↔ Unlock, Pin ↔ Unpin, Check ↔ Dashed)
/// instead of swapping or crossfading.
struct HarborMorphToggleIcon: View {
    let isActive: Bool
    let from: [[SIMD2<Double>]]
    let to: [[SIMD2<Double>]]
    var size: CGFloat = 13
    var strokeWidth: CGFloat = 1.75
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HarborMorphShape(progress: isActive ? 1 : 0, from: from, to: to)
            .stroke(
                style: StrokeStyle(
                    lineWidth: strokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: size, height: size)
            .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16), value: isActive)
            .accessibilityHidden(true)
    }

    static let lockOutline: [[SIMD2<Double>]] = [
        Self.resample([SIMD2(0.20, 0.48), SIMD2(0.80, 0.48), SIMD2(0.80, 0.88), SIMD2(0.20, 0.88), SIMD2(0.20, 0.48)]),
        Self.resample([SIMD2(0.34, 0.48), SIMD2(0.34, 0.28), SIMD2(0.50, 0.16), SIMD2(0.66, 0.28), SIMD2(0.66, 0.48)]),
    ]

    static let unlockOutline: [[SIMD2<Double>]] = [
        Self.resample([SIMD2(0.20, 0.48), SIMD2(0.80, 0.48), SIMD2(0.80, 0.88), SIMD2(0.20, 0.88), SIMD2(0.20, 0.48)]),
        Self.resample([SIMD2(0.34, 0.48), SIMD2(0.34, 0.26), SIMD2(0.50, 0.15), SIMD2(0.66, 0.23), SIMD2(0.68, 0.27)]),
    ]

    static let pinOutline: [[SIMD2<Double>]] = [
        Self.resample([SIMD2(0.50, 0.70), SIMD2(0.50, 0.92)]),
        Self.resample([SIMD2(0.22, 0.70), SIMD2(0.78, 0.70), SIMD2(0.64, 0.46), SIMD2(0.68, 0.18), SIMD2(0.32, 0.18), SIMD2(0.36, 0.46), SIMD2(0.22, 0.70)]),
    ]

    static let pinActiveOutline: [[SIMD2<Double>]] = [
        Self.resample([SIMD2(0.50, 0.66), SIMD2(0.50, 0.94)]),
        Self.resample([SIMD2(0.26, 0.66), SIMD2(0.74, 0.66), SIMD2(0.62, 0.42), SIMD2(0.66, 0.14), SIMD2(0.34, 0.14), SIMD2(0.38, 0.42), SIMD2(0.26, 0.66)]),
    ]

    static func resample(_ pts: [SIMD2<Double>], count: Int = HarborMorphGlyphs.samples) -> [SIMD2<Double>] {
        guard pts.count >= 2, count >= 2 else { return Array(repeating: pts.first ?? .zero, count: max(2, count)) }
        var lengths: [Double] = [0]
        for i in 1..<pts.count {
            let d = pts[i] - pts[i - 1]
            lengths.append(lengths.last! + sqrt(d.x * d.x + d.y * d.y))
        }
        let total = max(1e-9, lengths.last!)
        var out: [SIMD2<Double>] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let target = total * Double(i) / Double(count - 1)
            var seg = 0
            while seg + 1 < lengths.count - 1 && lengths[seg + 1] < target { seg += 1 }
            let segLen = max(1e-9, lengths[seg + 1] - lengths[seg])
            let t = (target - lengths[seg]) / segLen
            let a = pts[seg], b = pts[seg + 1]
            out.append(SIMD2(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
        }
        return out
    }
}

/// Dedicated Lobe-Icons-style AI mark for Antigravity (clean geometric delta-orbit emblem).
struct AntigravityLobeMark: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(12, 2.5))
        p.addQuadCurve(to: pt(20.5, 19.5), control: pt(17.5, 9.5))
        p.addQuadCurve(to: pt(12, 15.2), control: pt(16.2, 16.5))
        p.addQuadCurve(to: pt(3.5, 19.5), control: pt(7.8, 16.5))
        p.addQuadCurve(to: pt(12, 2.5), control: pt(6.5, 9.5))
        p.closeSubpath()
        return p
    }
}

// MARK: - Data Loading Shimmer, Reveal & Animated Unavailable States

/// Lightweight diagonal shimmer placeholder for numeric/bar/list loading states.
struct HarborShimmerBlock: View {
    var cornerRadius: CGFloat = 6
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let baseAlpha: Double = colorScheme == .dark ? 0.08 : 0.07
        let highlightAlpha: Double = colorScheme == .dark ? 0.16 : 0.22

        if reduceMotion {
            shape.fill(Color.primary.opacity(baseAlpha))
                .accessibilityHidden(true)
        } else {
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 20))) { timeline in
                let phase = timeline.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1.45) / 1.45
                let shift = -0.6 + phase * 2.2
                shape
                    .fill(Color.primary.opacity(baseAlpha))
                    .overlay {
                        GeometryReader { geo in
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: Color.white.opacity(highlightAlpha), location: 0.5),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: max(36, geo.size.width * 0.55))
                            .offset(x: geo.size.width * CGFloat(shift) - geo.size.width * 0.28)
                        }
                        .clipShape(shape)
                    }
            }
            .accessibilityHidden(true)
        }
    }
}

/// Gentle animated radar/breathing badge for unavailable, failed-to-load, or searching states.
struct HarborAnimatedSignalBadge: View {
    let glyph: LucideGlyph
    var tint: Color? = nil
    var size: CGFloat = 28
    var isSearching: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let resolvedTint = tint ?? (colorScheme == .dark ? Color.white.opacity(0.68) : Color.primary.opacity(0.58))
        if reduceMotion {
            ZStack {
                Circle()
                    .fill(resolvedTint.opacity(0.10))
                LucideIcon(glyph: glyph, size: size * 0.46, strokeWidth: 1.75)
                    .foregroundStyle(resolvedTint)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        } else {
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 15))) { timeline in
                let period: Double = isSearching ? 1.8 : 2.8
                let t = timeline.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: period) / period
                let wave = 0.5 + 0.5 * sin(t * .pi * 2)
                let ringProgress = t
                let ringAlpha = (1.0 - ringProgress) * (isSearching ? 0.34 : 0.22)

                ZStack {
                    Circle()
                        .stroke(resolvedTint.opacity(ringAlpha), lineWidth: 1.0)
                        .scaleEffect(0.72 + CGFloat(ringProgress) * 0.56)

                    Circle()
                        .fill(resolvedTint.opacity(0.08 + 0.05 * wave))
                        .scaleEffect(0.94 + CGFloat(wave) * 0.06)

                    LucideIcon(glyph: glyph, size: size * 0.46, strokeWidth: 1.75)
                        .foregroundStyle(resolvedTint.opacity(0.78 + 0.22 * wave))
                        .offset(y: CGFloat(sin(t * .pi * 2)) * (isSearching ? -1.2 : -0.7))
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }
}

/// Smooth entrance transition for data cards/sections so numbers and charts glide in rather than popping abruptly.
struct HarborDataRevealModifier: ViewModifier {
    var delay: Double = 0
    var offsetY: CGFloat = 4
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    func body(content: Content) -> some View {
        content
            .opacity(reduceMotion || revealed ? 1 : 0)
            .offset(y: reduceMotion || revealed ? 0 : offsetY)
            .onAppear {
                guard !reduceMotion else {
                    revealed = true
                    return
                }
                if !revealed {
                    withAnimation(.easeOut(duration: 0.22).delay(delay)) {
                        revealed = true
                    }
                }
            }
    }
}

extension View {
    func harborDataReveal(delay: Double = 0, offsetY: CGFloat = 6) -> some View {
        modifier(HarborDataRevealModifier(delay: delay, offsetY: offsetY))
    }
}


