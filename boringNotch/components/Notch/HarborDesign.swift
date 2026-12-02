import AppKit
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

/// Liquid Glass as iOS/macOS 27 define it: heavy diffusion of what sits behind,
/// a darkened edge for separation, and a brighter specular top. It also has to
/// give way to the accessibility settings — reduced transparency becomes an
/// opaque surface, increased contrast hardens the rim.
struct HarborGlassSpec {
    var reduceTransparency: Bool = false
    var contrast: ColorSchemeContrast = .standard
    var dark: Bool = true

    var rimTop: Double { contrast == .increased ? 0.78 : 0.56 }
    var rimSide: Double { contrast == .increased ? 0.30 : 0.16 }
    /// The dark edge is what keeps a light glass capsule from dissolving into a
    /// light background — the change Apple made for readability in 27.
    var edge: Double { contrast == .increased ? 0.42 : 0.26 }
    var specular: Double { contrast == .increased ? 0.50 : 0.36 }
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
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        // 5 % white over a black panel is within a couple of levels of the panel
        // itself, so every card looked like a floating label instead of a
        // surface. The fill is appearance-dependent: heavier on dark, lighter on
        // light, and solid when transparency is reduced.
        let fill: Double = reduceTransparency ? 0.10 : (colorScheme == .dark ? 0.072 : 0.05)
        let stroke: Double = colorScheme == .dark ? 0.085 : 0.055
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.primary.opacity(fill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.primary.opacity(stroke), lineWidth: 1)
            )
    }
}

extension View {
    func harborMenuCard(radius: CGFloat = 12) -> some View {
        modifier(HarborMenuCardSurface(radius: radius))
    }
}
