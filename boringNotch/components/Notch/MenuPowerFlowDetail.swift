import SwiftUI

struct MenuPowerFlowDetail<MemoryDetail: View>: View {
    let sample: MenuPowerSample?
    let measured: Bool
    @ViewBuilder let memoryDetail: () -> MemoryDetail

    @ObservedObject private var history = HarborWaveHistory.shared
    @AppStorage(HarborMenuMetric.key) private var menuMode = HarborMenuMetric.quota
    @AppStorage(HarborWaveMetric.key) private var pinned = HarborWaveMetric.cpu
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selected = HarborWaveMetric.system
    @State private var highlighted: HarborWaveMetric?
    @State private var peakMetrics: Set<HarborWaveMetric> = []

    private let hardwareTabs: [HarborWaveMetric] = [.cpu, .gpu, .temperature, .memory]
    private var focused: HarborWaveMetric { highlighted ?? selected }

    var body: some View {
        VStack(spacing: 9) {
            hero
                .frame(height: 234)
                .harborLiquidGlassCard(radius: 20, emphasized: true)

            HStack(spacing: 4) {
                ForEach(hardwareTabs) { metric in tab(metric) }
            }
            .padding(4)
            .background(.primary.opacity(0.045), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.075), lineWidth: 1))

            Group {
                if focused == .memory {
                    memoryDetail()
                } else {
                    detail(focused)
                        .harborLiquidGlassCard(radius: 20)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .accessibilityIdentifier("menu-power-detail")
        .onAppear { history.activate() }
        .onDisappear { history.deactivate() }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("整机功率")
                        .harborFont(11.5, weight: .semibold)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(watts(sample?.system))
                            .harborFont(38, weight: .semibold, design: .rounded)
                            .contentTransition(.numericText())
                        Text("W")
                            .harborFont(15, weight: .semibold)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                }
                Spacer(minLength: 2)
                statusCapsule
            }
            .padding(.horizontal, 13)
            .padding(.top, 12)

            PowerSankey(sample: sample,
                        componentPower: MenuComponentPower(cpu: history.latest?.cpuPower,
                                                           gpu: history.latest?.gpuPower),
                        hardware: history.latest,
                        selected: selected, highlighted: $highlighted, choose: select)
                .frame(maxHeight: .infinity)
                .padding(.horizontal, 9)
                .padding(.bottom, 10)
        }
    }

    private var statusCapsule: some View {
        let charging = (sample?.flow.toBattery ?? 0) > 0
        let fast = charging && sample?.batteryDetails?.isFastCharging == true
        let status: LocalizedStringKey
        if let sample {
            status = fast ? "快充" : charging ? "充电中" : sample.pluggedIn ? "外接电源" : "电池供电"
        } else {
            status = measured ? "无功率读数" : "正在采样"
        }
        return HStack(spacing: 5) {
            LucideIcon(glyph: sample?.pluggedIn == true ? .plug : .battery, size: 12)
            Text(status)
                .lineLimit(1)
            if fast {
                PowerStatusLight(tint: .mint)
            }
        }
        .harborFont(10.5, weight: .semibold)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.primary.opacity(0.07), in: Capsule())
    }

    private func tab(_ metric: HarborWaveMetric) -> some View {
        Button { select(metric) } label: {
            HStack(spacing: 5) {
                LucideIcon(glyph: metric.powerGlyph, size: 13)
                Text(metric.title)
                    .lineLimit(1)
                if isPinned(metric) {
                    Circle().fill(.primary.opacity(0.65)).frame(width: 3.5, height: 3.5)
                }
            }
            .harborFont(11, weight: selected == metric ? .semibold : .medium)
            .foregroundStyle(selected == metric ? Color.primary : Color.primary.opacity(0.67))
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(.primary.opacity(selected == metric ? 0.09 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .accessibilityAddTraits(selected == metric ? .isSelected : [])
        .accessibilityIdentifier("menu-power-tab-\(metric.rawValue)")
    }

    private func detail(_ metric: HarborWaveMetric) -> some View {
        let enabled = peakMetrics.contains(metric)
        let now = Date()
        let start = now.addingTimeInterval(-60)
        let samples = (history.series[metric] ?? []).filter { $0.date >= start }
        let live = samples.last.flatMap { now.timeIntervalSince($0.date) < 4 ? $0.value : nil }
        let peak = samples.max { abs($0.value) < abs($1.value) }
        let display = metric.text(live)
        let hot = metric == .temperature && (live ?? 0) > 85
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                LucideIcon(glyph: metric.powerGlyph, size: 14)
                Text(metric.title).harborFont(13, weight: .semibold)
                if hot { PowerStatusLight(tint: .orange) }
                Spacer(minLength: 4)
                iconButton(isPinned(metric) ? .pinOff : .pin,
                           label: isPinned(metric) ? "取消固定" : "固定到菜单栏",
                           active: isPinned(metric)) {
                    if isPinned(metric) {
                        menuMode = .quota
                    } else {
                        pinned = metric
                        menuMode = .wave
                    }
                }
                iconButton(.gauge, label: "峰值监测", active: enabled) {
                    if enabled { peakMetrics.remove(metric) }
                    else { peakMetrics.insert(metric) }
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(display + (live == nil ? "" : metric.unit))
                    .harborFont(27, weight: .semibold, design: .rounded)
                    .monospacedDigit()
                Spacer(minLength: 4)
                if enabled, let peak {
                    Text("峰值 \(metric.text(peak.value))\(metric.unit)")
                        .harborFont(10.5, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            PowerTrendChart(samples: samples, window: start...now, metric: metric, peak: enabled ? peak : nil)
                .id(metric)
                .frame(maxHeight: .infinity)

            auxiliary(metric)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("menu-power-reading-\(metric.rawValue)")
    }

    @ViewBuilder
    private func auxiliary(_ metric: HarborWaveMetric) -> some View {
        if metric == .temperature {
            let rpm = history.latest?.fanRPM.map { "\($0.rounded().formatted()) RPM" } ?? "—"
            stat("风扇", value: rpm)
        } else if metric == .battery {
            let battery = sample?.batteryDetails
            HStack(spacing: 8) {
                stat("健康", value: battery?.health.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                stat("循环", value: battery?.cycles.map { $0.formatted() } ?? "—")
                stat("电压", value: battery?.voltage.map { "\(watts($0)) V" } ?? "—")
            }
        }
    }

    private func stat(_ label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).harborFont(10, weight: .medium).foregroundStyle(.secondary)
            Text(value).harborFont(12, weight: .semibold).monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    private func iconButton(_ glyph: LucideGlyph, label: LocalizedStringKey, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(glyph: glyph, size: 13)
                .frame(width: 26, height: 26)
                .background(.primary.opacity(active ? 0.14 : 0.05), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func select(_ metric: HarborWaveMetric) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            highlighted = nil
            selected = metric
        }
    }

    private func isPinned(_ metric: HarborWaveMetric) -> Bool { menuMode == .wave && pinned == metric }
}

private extension HarborWaveMetric {
    var powerGlyph: LucideGlyph {
        switch self {
        case .system: .laptop
        case .battery: .battery
        case .cpu: .cpu
        case .gpu: .layers
        case .temperature: .thermometer
        case .memory: .hardDrive
        }
    }
}

private func watts(_ value: Double?) -> String {
    value?.formatted(.number.precision(.fractionLength(1))) ?? "—"
}

private struct PowerStatusLight: View {
    let tint: Color
    var body: some View {
        Circle().fill(tint.opacity(0.8)).frame(width: 4, height: 4)
            .shadow(color: tint.opacity(0.38), radius: 3)
            .accessibilityHidden(true)
    }
}

private struct PowerSankey: View {
    let sample: MenuPowerSample?
    let componentPower: MenuComponentPower
    let hardware: HarborHardwareSample?
    let selected: HarborWaveMetric
    @Binding var highlighted: HarborWaveMetric?
    let choose: (HarborWaveMetric) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var appearance

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let layout = Layout(size: size, sample: sample, components: componentPower)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    drawTracks(layout.routes, context: context)
                }
                .allowsHitTesting(false)

                if !reduceMotion && layout.routes.contains(where: { $0.watts >= 0.15 }) {
                    TimelineView(.animation(minimumInterval: 1.0 / 24)) { time in
                        Canvas { context, _ in
                            drawParticles(layout.routes, context: context,
                                          seconds: time.date.timeIntervalSinceReferenceDate)
                        }
                    }
                    .allowsHitTesting(false)
                }

                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hover(layout.metric(at: point))
                        case .ended: hover(nil)
                        }
                    }
                    .gesture(SpatialTapGesture().onEnded { tap in
                        if let metric = layout.metric(at: tap.location) { choose(metric) }
                    })
                    .accessibilityHidden(true)

                node("输入", value: sample?.adapter, glyph: .plug)
                    .position(x: 34, y: layout.inputY)
                    .allowsHitTesting(false)
                node("电池", value: sample?.battery, glyph: .battery, metric: .battery,
                     level: sample?.batteryDetails?.level)
                    .position(x: 34, y: layout.batteryY)
                Button { choose(.system) } label: {
                    LucideIcon(glyph: .laptop, size: 15)
                        .frame(width: 33, height: 33)
                        .background(.primary.opacity(selected == .system ? 0.13 : 0.065), in: Circle())
                        .overlay(Circle().strokeBorder(.primary.opacity(0.16), lineWidth: 0.8))
                        .contentShape(Circle())
                }
                .buttonStyle(HarborJellyButtonStyle())
                .accessibilityLabel("本机母线")
                .position(x: layout.busX, y: layout.busY)

                node("CPU", value: componentPower.cpu, glyph: .cpu, metric: .cpu,
                     fallbackText: componentPower.cpu == nil ? utilizationText(hardware?.cpu) : nil)
                    .position(x: size.width - 34, y: layout.outputY(0))
                node("GPU", value: componentPower.gpu, glyph: .layers, metric: .gpu,
                     fallbackText: componentPower.gpu == nil ? utilizationText(hardware?.gpu) : nil)
                    .position(x: size.width - 34, y: layout.outputY(1))
                node(layout.otherIsRemainder ? "系统" : "其余系统", value: layout.otherWatts,
                     glyph: .gauge, metric: .system)
                    .position(x: size.width - 34, y: layout.outputY(2))
            }
        }
    }

    private func node(_ label: LocalizedStringKey, value: Double?, glyph: LucideGlyph,
                      metric: HarborWaveMetric? = nil, level: Double? = nil,
                      fallbackText: String? = nil) -> some View {
        let active = metric.map { $0 == (highlighted ?? selected) } ?? false
        let legend = HStack(spacing: 4) {
            ZStack {
                if let level {
                    Capsule()
                        .fill(.primary.opacity(0.095))
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(.primary.opacity(0.20)).frame(height: 25 * level)
                        }
                        .clipShape(Capsule())
                        .frame(width: 19, height: 25)
                }
                LucideIcon(glyph: glyph, size: 12)
                    .foregroundStyle(.primary.opacity(active ? 0.98 : 0.72))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(label).harborFont(9.5, weight: .medium).foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(fallbackText ?? (watts(value) + (value == nil ? "" : " W")))
                    .harborFont(10.5, weight: .semibold)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .frame(width: 68, height: 34)
        .background(.primary.opacity(active ? 0.105 : 0.04), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(RoundedRectangle(cornerRadius: 9))

        return Group {
            if let metric {
                Button { choose(metric) } label: { legend }
                    .buttonStyle(HarborJellyButtonStyle())
                    .onHover { over in
                        hover(over ? metric : (highlighted == metric ? nil : highlighted))
                    }
                    .help(metric == .system ? Text("整机功率趋势") : Text(metric.title))
            } else {
                legend
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private func utilizationText(_ value: Double?) -> String? {
        guard let value, value.isFinite else { return nil }
        return "\(Int((min(1, max(0, value)) * 100).rounded()))%"
    }

    private func hover(_ metric: HarborWaveMetric?) {
        guard highlighted != metric else { return }
        highlighted = metric
    }

    private func drawTracks(_ routes: [Route], context: GraphicsContext) {
        for route in routes {
            let isActive = route.metric == (highlighted ?? selected)
            let width = route.width
            let path = route.path
            let ink = Color.primary
            guard route.watts >= 0.15 else {
                context.stroke(path, with: .color(ink.opacity(isActive ? 0.22 : 0.11)),
                               style: StrokeStyle(lineWidth: 0.8, lineCap: .round, dash: [2, 3]))
                continue
            }
            context.stroke(path, with: .color(ink.opacity(isActive ? 0.24 : 0.12)),
                           style: StrokeStyle(lineWidth: width + 1, lineCap: .round))
            context.stroke(path, with: .linearGradient(
                Gradient(colors: [ink.opacity(0.10), ink.opacity(isActive ? 0.44 : 0.27), ink.opacity(0.12)]),
                startPoint: route.start, endPoint: route.end
            ), style: StrokeStyle(lineWidth: width, lineCap: .round))
            context.stroke(path, with: .color(Color.white.opacity(appearance == .dark ? 0.16 : 0.55)),
                style: StrokeStyle(lineWidth: max(0.4, width * 0.17), lineCap: .round))
        }
    }

    private func drawParticles(_ routes: [Route], context: GraphicsContext, seconds: Double) {
        for (index, route) in routes.enumerated() where route.watts >= 0.15 {
            let active = route.metric == (highlighted ?? selected)
            for dot in 0..<3 {
                let phase = (seconds * (0.52 + 0.18 * route.fraction) +
                             Double(index) * 0.17 + Double(dot) / 3).truncatingRemainder(dividingBy: 1)
                let point = route.point(at: phase)
                let glow = sin(phase * .pi)
                let radius = min(1.65, route.width * 0.29)
                let outer = radius * 2.2
                context.fill(Path(ellipseIn: CGRect(x: point.x - outer, y: point.y - outer,
                                                    width: outer * 2, height: outer * 2)),
                             with: .radialGradient(Gradient(colors: [.primary.opacity(glow * 0.22), .clear]),
                                                   center: point, startRadius: 0, endRadius: outer))
                context.fill(Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                    width: radius * 2, height: radius * 2)),
                             with: .color(.primary.opacity(glow * (active ? 0.83 : 0.57))))
            }
        }
    }

    private struct Layout {
        let size: CGSize
        let sample: MenuPowerSample?
        let components: MenuComponentPower

        var busX: CGFloat { size.width / 2 }
        var busY: CGFloat { size.height / 2 }
        var inputY: CGFloat { size.height * 0.29 }
        var batteryY: CGFloat { size.height * 0.71 }
        func outputY(_ index: Int) -> CGFloat { 19 + (size.height - 38) * CGFloat(index) / 2 }

        var otherIsRemainder: Bool { components.cpu != nil && components.gpu != nil }
        var otherWatts: Double? {
            sample?.system.map { max(0, $0 - (components.cpu ?? 0) - (components.gpu ?? 0)) }
        }

        var routes: [Route] {
            let flow = sample?.flow
            let battery = flow?.toBattery ?? 0
            let componentsTotal = (components.cpu ?? 0) + (components.gpu ?? 0)
            let scale = max(1, flow?.fromAdapter ?? 0, flow?.toSystem ?? 0, abs(battery), componentsTotal)
            let batteryNode = CGPoint(x: 68, y: batteryY)
            let left = CGPoint(x: busX - 16, y: busY)
            let right = CGPoint(x: busX + 16, y: busY)
            var routes = [
                Route(start: CGPoint(x: 68, y: inputY), end: left,
                      watts: flow?.fromAdapter ?? 0, scale: scale, metric: nil),
                Route(start: battery > 0 ? left : batteryNode, end: battery > 0 ? batteryNode : left,
                      watts: abs(battery), scale: scale, metric: .battery)
            ]

            for (index, metric) in [HarborWaveMetric.cpu, .gpu, .system].enumerated() {
                let value = [components.cpu, components.gpu, otherWatts][index]
                routes.append(Route(start: right, end: CGPoint(x: size.width - 68, y: outputY(index)),
                                    watts: value ?? 0, scale: scale, metric: metric))
            }
            return routes
        }

        func metric(at point: CGPoint) -> HarborWaveMetric? {
            routes.filter { $0.metric != nil }
                .compactMap { route -> (HarborWaveMetric, CGFloat)? in
                    guard let metric = route.metric, let distance = route.distance(to: point),
                          distance < max(9, route.width / 2) else { return nil }
                    return (metric, distance)
                }
                .min { $0.1 < $1.1 }?.0
        }
    }

    private struct Route {
        let start: CGPoint
        let end: CGPoint
        let watts: Double
        let scale: Double
        let metric: HarborWaveMetric?

        var fraction: Double { min(1, watts / scale) }
        var width: CGFloat { 1.25 + 15 * fraction }
        private var midX: CGFloat { (start.x + end.x) / 2 }

        var path: Path {
            Path { path in
                path.move(to: start)
                path.addCurve(to: end, control1: CGPoint(x: midX, y: start.y),
                              control2: CGPoint(x: midX, y: end.y))
            }
        }

        func point(at t: Double) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * u * start.x + 3 * u * t * midX + t * t * t * end.x,
                           y: u * u * (1 + 2 * t) * start.y + t * t * (3 - 2 * t) * end.y)
        }

        func distance(to point: CGPoint) -> CGFloat? {
            guard (min(start.x, end.x)...max(start.x, end.x)).contains(point.x) else { return nil }
            return (0...14).map { index in
                let at = self.point(at: Double(index) / 14)
                return hypot(at.x - point.x, at.y - point.y)
            }.min()
        }
    }
}

private struct PowerTrendChart: View {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let metric: HarborWaveMetric
    let peak: HarborWavePoint?

    @State private var hoverFraction: Double?
    private var domain: ClosedRange<Double> {
        let minimumSpan: Double = metric.isPower ? 6 : metric == .temperature ? 10 : 20
        return HarborWaveGeometry.adaptiveDomain(samples, base: metric.domain, minimumSpan: minimumSpan)
    }

    private var reading: HarborWavePoint? {
        guard let hoverFraction else { return nil }
        let target = window.lowerBound.addingTimeInterval(hoverFraction * 60)
        guard let nearest = samples.min(by: {
            abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
        }), abs(nearest.date.timeIntervalSince(target)) <= 1.5 else { return nil }
        return nearest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                Canvas { context, size in
                    draw(context, size: size)
                }
                .overlay {
                    if samples.isEmpty {
                        Text("等待读数")
                            .harborFont(11, weight: .medium)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hoverFraction = min(1, max(0, (point.x - 4) / max(1, geometry.size.width - 8)))
                    case .ended:
                        hoverFraction = nil
                    }
                }
                .accessibilityLabel("最近 60 秒趋势")
            }
            HStack(spacing: 4) {
                Text("60 秒前")
                Spacer(minLength: 0)
                if let reading {
                    Text("\(max(0, Int(window.upperBound.timeIntervalSince(reading.date).rounded()))) 秒前 · \(metric.text(reading.value))\(metric.unit)")
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 0)
                Text("现在")
            }
            .harborFont(9.5, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize) {
        let inset: CGFloat = 4
        func horizontal(_ y: CGFloat) -> Path {
            Path { path in
                path.move(to: CGPoint(x: inset, y: y))
                path.addLine(to: CGPoint(x: size.width - inset, y: y))
            }
        }
        for fraction in [0.18, 0.5, 0.82] {
            context.stroke(horizontal(size.height * fraction), with: .color(.primary.opacity(0.09)),
                           style: StrokeStyle(lineWidth: 0.65, dash: [2, 3]))
        }

        func position(_ point: HarborWavePoint) -> CGPoint {
            let elapsed = point.date.timeIntervalSince(window.lowerBound)
            let y = HarborWaveGeometry.y(for: point.value, domain: domain, in: size, inset: inset) ?? 0
            return CGPoint(x: inset + elapsed / 60 * max(1, size.width - 2 * inset), y: y)
        }

        // Break the chart across periods in which no sensor sample was available.
        var segments: [[HarborWavePoint]] = []
        for sample in samples {
            if let last = segments.last?.last, sample.date.timeIntervalSince(last.date) <= 2.8 {
                segments[segments.count - 1].append(sample)
            } else {
                segments.append([sample])
            }
        }
        for segment in segments {
            let coordinates = segment.map(position)
            guard let start = coordinates.first, let end = coordinates.last else { continue }
            if coordinates.count > 1 {
                let path = HarborWaveGeometry.path(coordinates)
                var area = path
                area.addLine(to: CGPoint(x: end.x, y: size.height))
                area.addLine(to: CGPoint(x: start.x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(
                    Gradient(colors: [.primary.opacity(0.15), .clear]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(path, with: .color(.primary.opacity(0.81)),
                               style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
            }
            context.fill(Path(ellipseIn: CGRect(x: end.x - 1.7, y: end.y - 1.7, width: 3.4, height: 3.4)),
                         with: .color(.primary.opacity(0.85)))
        }

        if let peak {
            let point = position(peak)
            context.stroke(horizontal(point.y), with: .color(.primary.opacity(0.25)),
                           style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
            context.stroke(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                           with: .color(.primary.opacity(0.8)), lineWidth: 1)
        }
        if let reading {
            let point = position(reading)
            let marker = Path { path in
                path.move(to: CGPoint(x: point.x, y: 0))
                path.addLine(to: CGPoint(x: point.x, y: size.height))
            }
            context.stroke(marker, with: .color(.primary.opacity(0.38)), lineWidth: 0.75)
            context.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)),
                         with: .color(.primary))
        }
    }
}
