import AppKit
import SwiftUI

/// 重绘后的实时功率与能量流向卡片：液态玻璃基底、响应式对称拓扑、动态供电色光束与 Core Animation 能量粒子。
struct MenuPowerFlowDetail: View {
    let sample: MenuPowerSample?
    let measured: Bool
    let animates: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }
    private var isPluggedIn: Bool { sample?.pluggedIn ?? true }

    private var flowTint: Color {
        isPluggedIn ? palette.emerald : palette.amber
    }

    private var batteryTint: Color {
        let batteryFlow = sample?.flow.toBattery ?? 0
        if batteryFlow > 0.05 { return palette.emerald }
        if batteryFlow < -0.05 { return palette.amber }
        return palette.tertiary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar

            if sample == nil && measured {
                HStack(spacing: 8) {
                    LucideIcon(glyph: .zapOff, size: 14, strokeWidth: 1.75)
                        .foregroundStyle(palette.tertiary)
                    Text("暂无功率读数")
                        .harborFont(11.5, weight: .medium)
                        .foregroundStyle(palette.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 86)
            } else {
                diagram
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .harborLiquidGlassCard(radius: 14, emphasized: true)
        .accessibilityIdentifier("menu-power-detail")
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                LucideIcon(glyph: .zap, size: 12, strokeWidth: 1.85)
                    .foregroundStyle(flowTint)
                Text("实时能量流向")
                    .harborFont(12, weight: .semibold)
                    .foregroundStyle(palette.primary)
            }

            Spacer(minLength: 6)

            if sample?.isLive == false {
                Text("系统采样")
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(palette.tertiary)
                    .help("读数由 macOS 定期更新")
            }

            if let sample {
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(sample.pluggedIn ? palette.emerald : palette.amber)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: (sample.pluggedIn ? palette.emerald : palette.amber).opacity(0.6), radius: 3)
                    Text(sample.pluggedIn ? "外接电源" : "电池放电")
                        .harborFont(9.5, weight: .semibold)
                        .foregroundStyle(palette.primary.opacity(0.86))
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 2.5)
                .background(
                    Capsule()
                        .fill(palette.subtleFill)
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                )
            }
        }
    }

    private var diagram: some View {
        GeometryReader { geometry in
            let width = max(210, geometry.size.width)
            let layout = PowerFlowLayout(width: width)
            let flow = sample?.flow
            let moving = animates && flow?.hasFlow == true

            ZStack(alignment: .topLeading) {
                ZStack {
                    Canvas { context, _ in
                        for route in layout.routes(flow: flow) {
                            drawTrack(in: context, route: route)
                        }
                        drawJunctionHub(in: context, at: layout.junction, active: flow?.hasFlow == true)
                    }

                    if moving, let flow {
                        PowerFlowAnimation(
                            flow: flow,
                            color: NSColor(flowTint),
                            dark: colorScheme == .dark
                        )
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                sourceNode(
                    glyph: .plug,
                    title: sample?.pluggedIn == false ? "未接电源" : "电源输入",
                    watts: sample?.adapter,
                    active: (flow?.fromAdapter ?? 0) > 0.05,
                    tint: flowTint
                )
                .frame(width: layout.leftNodeWidth, height: 38, alignment: .leading)
                .position(x: layout.leftNodeWidth / 2, y: layout.topY)

                sourceNode(
                    glyph: (flow?.toBattery ?? 0) > 0.05 ? .batteryCharging : .battery,
                    title: batteryLabel(flow?.toBattery ?? 0),
                    watts: sample?.battery.map(abs),
                    active: abs(flow?.toBattery ?? 0) > 0.05,
                    tint: batteryTint
                )
                .frame(width: layout.leftNodeWidth, height: 38, alignment: .leading)
                .position(x: layout.leftNodeWidth / 2, y: layout.bottomY)

                loadHeroNode(
                    watts: sample?.system,
                    active: (flow?.toSystem ?? 0) > 0.05
                )
                .frame(width: layout.rightNodeWidth, height: 80)
                .position(x: width - layout.rightNodeWidth / 2, y: layout.centerY)
            }
        }
        .frame(height: 86)
    }

    private func batteryLabel(_ flow: Double) -> LocalizedStringKey {
        if flow > 0.05 { return "电池充电" }
        if flow < -0.05 { return "电池供电" }
        return sample?.battery == nil ? "电池" : "电池待机"
    }

    private func sourceNode(
        glyph: LucideGlyph,
        title: LocalizedStringKey,
        watts: Double?,
        active: Bool,
        tint: Color
    ) -> some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(active ? tint.opacity(0.16) : palette.subtleFill)
                    .overlay(
                        Circle().strokeBorder(
                            active ? tint.opacity(0.42) : palette.hairline,
                            lineWidth: 0.85
                        )
                    )
                LucideIcon(glyph: glyph, size: 12, strokeWidth: 1.75)
                    .foregroundStyle(active ? tint : palette.tertiary)
            }
            .frame(width: 23, height: 23)
            .shadow(color: active ? tint.opacity(0.20) : .clear, radius: 4)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0.5) {
                HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                    Text(watts?.formatted(.number.precision(.fractionLength(1))) ?? "—")
                        .harborFont(13.5, weight: .bold, design: .rounded)
                        .foregroundStyle(active ? palette.primary : palette.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if watts != nil {
                        Text("W")
                            .harborFont(8.5, weight: .semibold)
                            .foregroundStyle(palette.tertiary)
                    }
                }
                Text(title)
                    .harborFont(9, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.subtleFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(active ? tint.opacity(0.26) : palette.hairline, lineWidth: 0.8)
                )
        )
        .accessibilityElement(children: .combine)
    }

    private func loadHeroNode(watts: Double?, active: Bool) -> some View {
        VStack(spacing: 3.5) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                flowTint.opacity(active ? 0.24 : 0.08),
                                flowTint.opacity(0.02),
                            ],
                            center: .center,
                            startRadius: 2,
                            endRadius: 18
                        )
                    )
                    .overlay(
                        Circle().strokeBorder(
                            active ? flowTint.opacity(0.45) : palette.hairline,
                            lineWidth: 0.85
                        )
                    )
                LucideIcon(glyph: .laptop, size: 13.5, strokeWidth: 1.75)
                    .foregroundStyle(active ? flowTint : palette.secondary)
            }
            .frame(width: 26, height: 26)
            .shadow(color: active ? flowTint.opacity(0.24) : .clear, radius: 5)
            .accessibilityHidden(true)

            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                Text(watts?.formatted(.number.precision(.fractionLength(1))) ?? "—")
                    .harborFont(17, weight: .bold, design: .rounded)
                    .foregroundStyle(palette.primary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if watts != nil {
                    Text("W")
                        .harborFont(9, weight: .semibold)
                        .foregroundStyle(palette.tertiary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.78)

            Text("本机功耗")
                .harborFont(9, weight: .medium)
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            flowTint.opacity(active ? 0.12 : 0.04),
                            palette.subtleFill,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            active ? flowTint.opacity(0.36) : palette.hairline,
                            lineWidth: 0.85
                        )
                )
        )
        .accessibilityElement(children: .combine)
    }

    private func drawTrack(in context: GraphicsContext, route: PowerFlowRoute) {
        let active = abs(route.watts) > 0.05
        let style = StrokeStyle(lineWidth: active ? route.thickness : 1.5, lineCap: .round)
        context.stroke(
            route.path,
            with: .color(active ? flowTint.opacity(0.34) : palette.hairline),
            style: style
        )
    }

    private func drawJunctionHub(in context: GraphicsContext, at point: CGPoint, active: Bool) {
        let outerRect = CGRect(x: point.x - 5.5, y: point.y - 5.5, width: 11, height: 11)
        context.fill(
            Path(ellipseIn: outerRect),
            with: .color(active ? flowTint.opacity(0.20) : palette.subtleFill)
        )
        let innerRect = CGRect(x: point.x - 2.4, y: point.y - 2.4, width: 4.8, height: 4.8)
        context.fill(
            Path(ellipseIn: innerRect),
            with: .color(active ? flowTint.opacity(0.92) : palette.tertiary)
        )
    }
}

private struct PowerFlowLayout {
    let width: CGFloat
    var leftNodeWidth: CGFloat { min(110, width * 0.39) }
    var rightNodeWidth: CGFloat { min(84, width * 0.30) }
    let topY: CGFloat = 21
    let bottomY: CGFloat = 65
    var centerY: CGFloat { (topY + bottomY) / 2 }

    var junction: CGPoint {
        let leftEdge = leftNodeWidth + 4
        let rightEdge = width - rightNodeWidth - 4
        return CGPoint(x: leftEdge + (rightEdge - leftEdge) * 0.54, y: centerY)
    }

    func routes(flow: MenuPowerSample.Flow?) -> [PowerFlowRoute] {
        let leftEdge = leftNodeWidth + 4
        let rightEdge = width - rightNodeWidth - 4
        return [
            .init(start: CGPoint(x: leftEdge, y: topY), end: junction, watts: flow?.fromAdapter ?? 0),
            .init(start: CGPoint(x: leftEdge, y: bottomY), end: junction, watts: -(flow?.toBattery ?? 0)),
            .init(start: junction, end: CGPoint(x: rightEdge, y: centerY), watts: flow?.toSystem ?? 0),
        ]
    }
}

private struct PowerFlowRoute {
    let start: CGPoint
    let end: CGPoint
    let watts: Double

    var thickness: CGFloat { 2.4 + min(3.8, sqrt(abs(watts)) * 0.42) }

    var path: Path { path(reversed: false) }

    func path(reversed: Bool) -> Path {
        let span = end.x - start.x
        let outgoing = CGPoint(x: start.x + span * 0.56, y: start.y)
        let incoming = CGPoint(x: end.x - span * 0.42, y: end.y)
        var path = Path()
        path.move(to: reversed ? end : start)
        path.addCurve(
            to: reversed ? start : end,
            control1: reversed ? incoming : outgoing,
            control2: reversed ? outgoing : incoming
        )
        return path
    }
}

struct PowerFlowAnimation: NSViewRepresentable {
    let flow: MenuPowerSample.Flow
    let color: NSColor
    let dark: Bool

    func makeNSView(context: Context) -> PowerFlowAnimationView { PowerFlowAnimationView() }

    func updateNSView(_ view: PowerFlowAnimationView, context: Context) {
        view.update(flow: flow, color: color, dark: dark)
    }
}

/// Core Animation drives the flow independently of SwiftUI's popup refresh cadence.
final class PowerFlowAnimationView: NSView {
    private final class Ribbon {
        let container = CALayer()
        let mask = CAShapeLayer()
        let gleam = CAGradientLayer()
        let particles = [CALayer(), CALayer()]
        var direction: Int = 0
        var extent: ClosedRange<CGFloat>?

        init() {
            container.mask = mask
            mask.fillColor = nil
            mask.strokeColor = NSColor.white.cgColor
            mask.lineCap = .round
            gleam.startPoint = CGPoint(x: 0, y: 0.5)
            gleam.endPoint = CGPoint(x: 1, y: 0.5)
            gleam.locations = [0, 0.25, 0.58, 0.83, 1]
            container.addSublayer(gleam)
            for particle in particles {
                particle.bounds = CGRect(x: 0, y: 0, width: 3.6, height: 3.6)
                particle.cornerRadius = 1.8
                particle.opacity = 0
                container.addSublayer(particle)
            }
        }
    }

    private let ribbons = (0..<3).map { _ in Ribbon() }
    private let hubRing = CAShapeLayer()
    private var flow: MenuPowerSample.Flow?
    private var color: NSColor = .systemGreen
    private var dark = true
    private var hubActive = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        for ribbon in ribbons { layer?.addSublayer(ribbon.container) }
        hubRing.bounds = CGRect(x: 0, y: 0, width: 22, height: 22)
        hubRing.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 14, height: 14), transform: nil)
        hubRing.fillColor = nil
        hubRing.lineWidth = 1.2
        hubRing.opacity = 0
        layer?.addSublayer(hubRing)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(flow: MenuPowerSample.Flow, color: NSColor, dark: Bool) {
        self.flow = flow
        self.color = color
        self.dark = dark
        updateLayers()
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    private func updateLayers() {
        guard bounds.width > 200, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let layout = PowerFlowLayout(width: bounds.width)
        hubRing.position = layout.junction
        hubRing.strokeColor = color.cgColor

        for (index, route) in layout.routes(flow: flow).enumerated() {
            let ribbon = ribbons[index]
            let direction = abs(route.watts) <= 0.05 ? 0 : route.watts > 0 ? 1 : -1
            ribbon.container.isHidden = direction == 0
            guard direction != 0 else {
                ribbon.direction = 0
                ribbon.gleam.removeAllAnimations()
                for particle in ribbon.particles { particle.removeAllAnimations() }
                continue
            }

            ribbon.container.frame = bounds
            ribbon.mask.frame = bounds
            ribbon.mask.path = route.path.cgPath
            ribbon.mask.lineWidth = route.thickness + 0.9
            let bright = dark ? NSColor(red: 0.85, green: 1, blue: 0.96, alpha: 1) : color
            let clear = bright.withAlphaComponent(0).cgColor
            let stops = [
                clear,
                color.withAlphaComponent(0.38).cgColor,
                bright.cgColor,
                bright.withAlphaComponent(0.52).cgColor,
                clear,
            ]
            ribbon.gleam.colors = direction > 0 ? stops : Array(stops.reversed())
            for particle in ribbon.particles {
                particle.backgroundColor = bright.cgColor
            }

            let extent = (route.start.x - 18)...(route.end.x + 18)
            if ribbon.direction != direction || ribbon.extent != extent {
                ribbon.direction = direction
                ribbon.extent = extent
                ribbon.gleam.bounds = CGRect(x: 0, y: 0, width: 42, height: bounds.height)
                let origin = direction > 0 ? extent.lowerBound : extent.upperBound
                let destination = direction > 0 ? extent.upperBound : extent.lowerBound
                ribbon.gleam.position = CGPoint(x: origin, y: bounds.midY)
                let move = CABasicAnimation(keyPath: "position.x")
                move.fromValue = origin
                move.toValue = destination
                move.duration = 1.4
                move.repeatCount = .infinity
                move.timingFunction = CAMediaTimingFunction(name: .linear)
                ribbon.gleam.add(move, forKey: "power-flow")

                let routePath = route.path(reversed: direction < 0).cgPath
                let cycle = CFTimeInterval(1.4)
                for (pIndex, particle) in ribbon.particles.enumerated() {
                    let motion = CAKeyframeAnimation(keyPath: "position")
                    motion.path = routePath
                    motion.calculationMode = .paced
                    motion.duration = cycle
                    let fade = CAKeyframeAnimation(keyPath: "opacity")
                    fade.values = [0, 0.95, 0.95, 0]
                    fade.keyTimes = [0, 0.16, 0.84, 1]
                    fade.duration = cycle
                    let travel = CAAnimationGroup()
                    travel.animations = [motion, fade]
                    travel.duration = cycle
                    travel.repeatCount = .infinity
                    travel.beginTime = particle.convertTime(CACurrentMediaTime(), from: nil) + Double(pIndex) * cycle / 2
                    particle.add(travel, forKey: "flow-particle")
                }
            }
        }

        let active = flow?.hasFlow == true
        if active != hubActive {
            hubActive = active
            hubRing.removeAllAnimations()
            if active {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.72
                scale.toValue = 1.42
                scale.duration = 1.5
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0, 0.55, 0]
                fade.duration = scale.duration
                let pulse = CAAnimationGroup()
                pulse.animations = [scale, fade]
                pulse.duration = scale.duration
                pulse.repeatCount = .infinity
                hubRing.add(pulse, forKey: "hub-pulse")
            }
        }
    }
}
