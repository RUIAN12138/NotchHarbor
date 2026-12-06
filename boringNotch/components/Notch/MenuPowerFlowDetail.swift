import SwiftUI

struct MenuPowerFlowDetail<MemoryDetail: View>: View {
    let sample: MenuPowerSample?
    let measured: Bool
    @ViewBuilder let memoryDetail: () -> MemoryDetail

    @ObservedObject private var history = HarborWaveHistory.shared
    @AppStorage(HarborMenuMetric.key) private var menuMode = HarborMenuMetric.quota
    @AppStorage(HarborWaveMetric.key) private var pinned = HarborWaveMetric.cpu
    // A fresh key gives the dashboard a one-time reset to memory (the page
    // people open this panel for), after which the last tab is remembered.
    @AppStorage("harborPowerDetailMetric.dashboard") private var selected = HarborWaveMetric.memory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var tabNamespace
    @State private var highlighted: HarborWaveMetric?
    @State private var peakMetrics: Set<HarborWaveMetric> = []

    private let hardwareTabs: [HarborWaveMetric] = [.cpu, .gpu, .temperature, .memory]
    private var focused: HarborWaveMetric { highlighted ?? selected }
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    private func tint(for metric: HarborWaveMetric) -> Color {
        switch metric {
        case .cpu: HarborHardwareRings.cpuTint
        case .gpu: HarborHardwareRings.gpuTint
        case .memory: HarborHardwareRings.memoryTint
        case .temperature: palette.amber
        case .battery: palette.emerald
        default: palette.amber
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            hero
                .frame(height: 252)
                .harborLiquidGlassCard(radius: 20, emphasized: true)

            HStack(spacing: 3) {
                ForEach(hardwareTabs) { metric in tab(metric) }
            }
            .padding(4)
            .background(.primary.opacity(0.045), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.075), lineWidth: 1))
            .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.16), value: selected)

            Group {
                if focused == .memory {
                    memoryDetail()
                } else {
                    detail(focused)
                        .harborLiquidGlassCard(radius: 20)
                }
            }
            .id(selected)
            .transition(.asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.985, anchor: .top))
                    .combined(with: .offset(y: 6)),
                removal: .opacity
            ))
            .frame(maxHeight: .infinity)
        }
        .accessibilityIdentifier("menu-power-detail")
        .onAppear { history.activate() }
        .onDisappear { history.deactivate() }
    }

    // MARK: - Hero

    private var hero: some View {
        let now = Date()
        let start = now.addingTimeInterval(-60)
        let systemSamples = (history.series[.system] ?? []).filter { $0.date >= start }
        let trendWindow = HarborWaveGeometry.window(of: systemSamples)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("整机功率")
                        .harborFont(12, weight: .semibold)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(watts(sample?.system))
                            .harborFont(44, weight: .bold, design: .rounded)
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : .spring(duration: 0.55, bounce: 0.18),
                                       value: sample?.system)
                        Text("W")
                            .harborFont(15, weight: .semibold)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                }
                Spacer(minLength: 2)
                statusCapsule
            }

            HStack(spacing: 4) {
                Text("功率趋势")
                    .harborFont(8.5, weight: .medium)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if let peak = systemSamples.max(by: { $0.value < $1.value }) {
                    Text("峰值 \(peak.value.formatted(.number.precision(.fractionLength(1)))) W")
                        .harborFont(8.5, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            PowerMiniTrend(samples: systemSamples, window: trendWindow,
                           tint: palette.amber)
                .frame(height: 30)

            HStack(spacing: 6) {
                branchCard(.cpu)
                branchCard(.gpu)
                branchCard(.system)
            }
        }
        .padding(12)
    }

    private func branchCard(_ metric: HarborWaveMetric) -> some View {
        let tint = tint(for: metric)
        let active = highlighted == metric
        let cpuUse = history.latest?.cpu
        let gpuUse = history.latest?.gpu
        let system = sample?.system ?? 0
        let total = max(1, system)
        let cpuPower = history.latest?.cpuPower
        let gpuPower = history.latest?.gpuPower
        let data: (text: String, unit: String, fraction: Double, caption: String, glyph: LucideGlyph) = {
            switch metric {
            case .cpu:
                let value = min(1, max(0, cpuUse ?? 0))
                return ("\(Int((value * 100).rounded()))", "%", value,
                        cpuPower.map { "\(watts($0)) W" } ?? "负载", .cpu)
            case .gpu:
                let value = min(1, max(0, gpuUse ?? 0))
                return ("\(Int((value * 100).rounded()))", "%", value,
                        gpuPower.map { "\(watts($0)) W" } ?? "负载", .layers)
            default:
                return (watts(system), "W", min(1, max(0, system / total)), "整机", .laptop)
            }
        }()

        return Button { select(metric) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Circle().fill(tint).frame(width: 5, height: 5)
                    Text(metric == .system ? "系统" : metric.title)
                        .harborFont(9.5, weight: .semibold)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    LucideIcon(glyph: data.glyph, size: 9)
                        .foregroundStyle(tint.opacity(0.8))
                }
                ZStack {
                    Circle()
                        .inset(by: 2.25)
                        .stroke(.primary.opacity(0.075), lineWidth: 4.5)
                    if data.fraction > 0.006 {
                        Circle()
                            .inset(by: 2.25)
                            .trim(from: 0, to: min(1, data.fraction))
                            .stroke(tint, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(reduceMotion ? nil : .spring(duration: 0.55, bounce: 0.12),
                                       value: data.fraction)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(data.text)
                            .harborFont(11.5, weight: .semibold, design: .rounded)
                            .monospacedDigit()
                        Text(data.unit)
                            .harborFont(7, weight: .semibold)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .padding(.horizontal, 2)
                }
                .frame(width: 38, height: 38)
                Text(data.caption)
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(7)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
            .background(tint.opacity(active ? 0.15 : 0.06),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(tint.opacity(active ? 0.38 : 0.14), lineWidth: active ? 1 : 0.75)
            )
            .scaleEffect(active ? 1.02 : 1)
            .shadow(color: active ? tint.opacity(0.12) : .clear, radius: active ? 7 : 0)
            .animation(.spring(duration: 0.3, bounce: 0.22), value: active)
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(HarborJellyButtonStyle())
        .onHover { over in
            highlighted = over ? metric : (highlighted == metric ? nil : highlighted)
        }
        .help(metric == .system ? Text("整机功率趋势") : Text(metric.title))
        .accessibilityLabel(metric == .system ? Text("系统") : Text(metric.title))
        .accessibilityValue(Text(data.text + data.unit))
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
        let statusTint = fast ? palette.emeraldBright
            : charging ? palette.emerald
            : sample?.pluggedIn == true ? palette.blue : palette.amber
        return HStack(spacing: 5) {
            LucideIcon(glyph: sample?.pluggedIn == true ? .plug : .battery, size: 12)
                .foregroundStyle(statusTint)
            Text(status)
                .lineLimit(1)
            if fast { PowerPulseDot(tint: statusTint) }
        }
        .harborFont(11, weight: .semibold)
        .foregroundStyle(statusTint)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(statusTint.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(statusTint.opacity(0.24), lineWidth: 0.7))
    }

    // MARK: - Hardware tabs

    private func tab(_ metric: HarborWaveMetric) -> some View {
        let accent = tint(for: metric)
        return Button { select(metric) } label: {
            HStack(spacing: 5) {
                LucideIcon(glyph: metric.powerGlyph, size: 13)
                    .foregroundStyle(selected == metric ? accent : accent.opacity(0.72))
                    .scaleEffect(selected == metric ? 1.08 : 1)
                Text(metric.title)
                    .lineLimit(1)
                if isPinned(metric) {
                    Circle().fill(accent).frame(width: 4, height: 4)
                }
            }
            .harborFont(11.5, weight: selected == metric ? .semibold : .medium)
            .foregroundStyle(selected == metric ? accent : palette.secondary)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background {
                if selected == metric {
                    Capsule()
                        .fill(accent.opacity(0.16))
                        .matchedGeometryEffect(id: "power-tab-selection", in: tabNamespace)
                        .overlay(Capsule().strokeBorder(accent.opacity(0.26), lineWidth: 0.7))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .accessibilityAddTraits(selected == metric ? .isSelected : [])
        .accessibilityIdentifier("menu-power-tab-\(metric.rawValue)")
    }

    // MARK: - Detail card

    private func detail(_ metric: HarborWaveMetric) -> some View {
        let enabled = peakMetrics.contains(metric)
        let now = Date()
        let start = now.addingTimeInterval(-60)
        let samples = (history.series[metric] ?? []).filter { $0.date >= start }
        let live = samples.last.flatMap { now.timeIntervalSince($0.date) < 4 ? $0.value : nil }
        let peak = samples.max { abs($0.value) < abs($1.value) }
        let display = metric.text(live)
        let hot = metric == .temperature && (live ?? 0) > 85
        let accent = tint(for: metric)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                LucideIcon(glyph: metric.powerGlyph, size: 15)
                    .foregroundStyle(accent)
                Text(metric.title)
                    .harborFont(14, weight: .semibold)
                    .foregroundStyle(accent)
                if hot { PowerPulseDot(tint: .orange) }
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
                    .harborFont(34, weight: .bold, design: .rounded)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.14), value: live)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    if metric == .temperature {
                        fanPill
                    }
                    if enabled, let peak {
                        Text("峰值 \(metric.text(peak.value))\(metric.unit)")
                            .harborFont(10, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }

            PowerTrendChart(samples: samples, window: start...now, metric: metric,
                            peak: enabled ? peak : nil, tint: accent)
                .id(metric)
                .frame(maxHeight: .infinity)

            auxiliary(metric)
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("menu-power-reading-\(metric.rawValue)")
    }

    private var fanPill: some View {
        let rpm = history.latest?.fanRPM.map { "\($0.rounded().formatted()) RPM" } ?? "—"
        return HStack(spacing: 4) {
            LucideIcon(glyph: .wind, size: 10)
            Text(rpm).harborFont(10, weight: .semibold).monospacedDigit()
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.primary.opacity(0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.07), lineWidth: 0.6))
    }

    @ViewBuilder
    private func auxiliary(_ metric: HarborWaveMetric) -> some View {
        if metric == .battery {
            let battery = sample?.batteryDetails
            HStack(spacing: 7) {
                stat("健康", value: battery?.health.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                stat("循环", value: battery?.cycles.map { $0.formatted() } ?? "—")
                stat("电压", value: battery?.voltage.map { "\(watts($0)) V" } ?? "—")
            }
        }
    }

    private func stat(_ label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).harborFont(10, weight: .medium).foregroundStyle(.secondary)
            Text(value).harborFont(13, weight: .semibold).monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
    }

    private func iconButton(_ glyph: LucideGlyph, label: LocalizedStringKey, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(glyph: glyph, size: 13)
                .frame(width: 27, height: 27)
                .background(.primary.opacity(active ? 0.15 : 0.05), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func select(_ metric: HarborWaveMetric) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.16)) {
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

private struct PowerPulseDot: View {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            dot
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 2.0) / 2.0
                ZStack {
                    Circle()
                        .stroke(tint.opacity(0.46 * (1 - phase)), lineWidth: 1)
                        .frame(width: 6, height: 6)
                        .scaleEffect(1 + phase * 2.4)
                    dot
                }
                .frame(width: 10, height: 10)
            }
        }
    }

    private var dot: some View {
        Circle()
            .fill(tint.opacity(0.92))
            .frame(width: 4.5, height: 4.5)
            .shadow(color: tint.opacity(0.45), radius: 3)
            .accessibilityHidden(true)
    }
}

// MARK: - Animated energy flow

private struct PowerSankey: View {
    let sample: MenuPowerSample?
    let componentPower: MenuComponentPower
    let hardware: HarborHardwareSample?
    let selected: HarborWaveMetric
    @Binding var highlighted: HarborWaveMetric?
    let choose: (HarborWaveMetric) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var appearance
    @State private var reveal: CGFloat = 0

    private var activeMetric: HarborWaveMetric { highlighted ?? selected }
    private var flowInk: Color { appearance == .dark ? .white : .black }
    private var palette: HarborPalette { HarborPalette(scheme: appearance) }

    private func flowTint(_ metric: HarborWaveMetric?) -> Color {
        switch metric {
        case .cpu?: HarborHardwareRings.cpuTint
        case .gpu?: HarborHardwareRings.gpuTint
        case .system?: palette.amber
        case .battery?: palette.blue
        default: palette.emerald
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let layout = Layout(size: size, sample: sample, components: componentPower)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    drawTracks(layout.routes, reveal: reveal, size: size, context: context)
                }
                .allowsHitTesting(false)

                if !reduceMotion, layout.routes.contains(where: { $0.watts >= 0.15 }) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
                        Canvas { context, _ in
                            drawMotion(layout, context: context,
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

                node("输入", primary: watts(sample?.adapter) + " W", secondary: "电源",
                     glyph: .plug)
                    .position(x: 45, y: layout.inputY)
                    .allowsHitTesting(false)

                node("电池", primary: watts(sample?.battery) + " W", secondary: "电量",
                     glyph: .battery, metric: .battery, level: sample?.batteryDetails?.level)
                    .position(x: 45, y: layout.batteryY)

                busButton(layout)
                    .position(x: layout.busX, y: layout.busY)

                branchRing(.cpu, layout: layout)
                    .position(x: size.width - 48, y: layout.outputY(0))

                branchRing(.gpu, layout: layout)
                    .position(x: size.width - 48, y: layout.outputY(1))

                branchRing(.system, layout: layout)
                    .position(x: size.width - 48, y: layout.outputY(2))
            }
            .onAppear {
                reveal = 0
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.9)) { reveal = 1 }
            }
        }
    }

    /// The three power branches use the same ring card as the Status Trio
    /// hardware summary: one glass card, a tinted ring, the live value in the
    /// middle and the label underneath. CPU and GPU read as utilisation because
    /// this Mac exposes no CPU energy counter; the system ring shows how much
    /// of the machine's draw is left after the two compute branches.
    private func branchRing(_ metric: HarborWaveMetric, layout: Layout) -> some View {
        let active = metric == activeMetric
        let cpuUse = hardware?.cpu
        let gpuUse = hardware?.gpu
        let system = layout.otherWatts ?? 0
        let total = max(1, sample?.system ?? system)
        let detail: (text: String, unit: String, fraction: Double) = {
            switch metric {
            case .cpu:
                let value = min(1, max(0, cpuUse ?? 0))
                return ("\(Int((value * 100).rounded()))", "%", value)
            case .gpu:
                let value = min(1, max(0, gpuUse ?? 0))
                return ("\(Int((value * 100).rounded()))", "%", value)
            default:
                return (watts(system), "W", min(1, max(0, system / total)))
            }
        }()
        let label: LocalizedStringKey = metric == .system ? "系统" : metric.title

        return PowerRingNode(label: label,
                             text: detail.text,
                             unit: detail.unit,
                             fraction: detail.fraction,
                             tint: flowTint(metric),
                             active: active,
                             action: { choose(metric) })
            .onHover { over in
                highlighted = over ? metric : (highlighted == metric ? nil : highlighted)
            }
            .help(metric == .system ? Text("整机功率趋势") : Text(metric.title))
            .accessibilityLabel(metric == .system ? Text("系统支路") : Text(metric.title))
            .accessibilityValue(Text(detail.text + detail.unit))
    }

    private func busButton(_ layout: Layout) -> some View {
        Button { choose(.system) } label: {
            ZStack {
                Circle()
                    .fill(.primary.opacity(selected == .system ? 0.16 : 0.08))
                Circle()
                    .strokeBorder(.primary.opacity(selected == .system ? 0.28 : 0.15), lineWidth: 0.8)
                LucideIcon(glyph: .laptop, size: 17)
                    .foregroundStyle(.primary.opacity(0.92))
            }
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .scaleEffect(selected == .system ? 1.04 : 1)
            .animation(.spring(duration: 0.32, bounce: 0.26), value: selected)
        }
        .buttonStyle(HarborJellyButtonStyle())
        .accessibilityLabel("本机母线")
    }

    private func node(_ label: LocalizedStringKey, primary: String, secondary: String?,
                      glyph: LucideGlyph, metric: HarborWaveMetric? = nil,
                      level: Double? = nil) -> some View {
        let active = metric.map { $0 == activeMetric } ?? false
        let legend = HStack(spacing: 5) {
            ZStack {
                if let level {
                    Capsule()
                        .fill(.primary.opacity(0.10))
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(flowTint(.battery).opacity(0.55))
                                .frame(height: 26 * level)
                        }
                        .clipShape(Capsule())
                        .frame(width: 18, height: 26)
                }
                LucideIcon(glyph: glyph, size: 12)
                    .foregroundStyle(.primary.opacity(active ? 1 : 0.72))
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(label)
                    .harborFont(10, weight: .medium)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(primary)
                    .harborFont(13, weight: .semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                if let secondary {
                    Text(secondary)
                        .harborFont(8.5, weight: .medium)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(width: 78, height: 44)
        .background(.primary.opacity(active ? 0.125 : 0.045), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.primary.opacity(active ? 0.24 : 0.075), lineWidth: 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .scaleEffect(active ? 1.035 : 1)
        .shadow(color: .primary.opacity(active ? 0.13 : 0), radius: active ? 9 : 0)
        .animation(.spring(duration: 0.32, bounce: 0.24), value: active)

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

    // MARK: Drawing

    private func drawTracks(_ routes: [Route], reveal: CGFloat, size: CGSize,
                            context: GraphicsContext) {
        let ink = Color.primary
        for route in routes {
            let active = route.metric == activeMetric
            let dimmed = highlighted != nil && !active
            let accent = flowTint(route.metric)
            let path = route.path
            let clip = revealRect(route, reveal: reveal, size: size)
            let lineWidth = route.width

            if route.watts < 0.15 {
                context.drawLayer { layer in
                    layer.clip(to: Path(clip))
                    layer.stroke(path,
                                 with: .color(accent.opacity(dimmed ? 0.045 : active ? 0.34 : 0.18)),
                                 style: StrokeStyle(lineWidth: 0.9, lineCap: .round, dash: [2, 3]))
                }
                continue
            }

            context.drawLayer { layer in
                layer.clip(to: Path(clip))
                layer.stroke(path, with: .color(accent.opacity(dimmed ? 0.03 : active ? 0.20 : 0.10)),
                             style: StrokeStyle(lineWidth: lineWidth + 6, lineCap: .round))
                layer.stroke(path, with: .linearGradient(
                    Gradient(colors: active
                        ? [accent.opacity(0.12), accent.opacity(0.66), accent.opacity(0.14)]
                        : [accent.opacity(dimmed ? 0.03 : 0.08),
                           accent.opacity(dimmed ? 0.08 : 0.34),
                           accent.opacity(dimmed ? 0.03 : 0.08)]),
                    startPoint: route.start, endPoint: route.end
                ), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                layer.stroke(path,
                             with: .color(accent.opacity(dimmed ? 0.03 : active ? 0.52 : 0.26)),
                             style: StrokeStyle(lineWidth: max(0.7, lineWidth * 0.20), lineCap: .round))
            }
        }
    }

    private func drawMotion(_ layout: Layout, context: GraphicsContext, seconds: Double) {
        let active = activeMetric
        let ink = flowInk

        // The bus breathes and sends out slow rings, so the centre of the
        // diagram never reads as a static icon.
        let pulse = 0.5 + 0.5 * sin(seconds * 2.2)
        let halo = 29 + 6 * pulse
        context.fill(
            Path(ellipseIn: CGRect(x: layout.busX - halo, y: layout.busY - halo,
                                   width: halo * 2, height: halo * 2)),
            with: .radialGradient(
                Gradient(colors: [ink.opacity(0.16 + 0.06 * pulse), .clear]),
                center: CGPoint(x: layout.busX, y: layout.busY),
                startRadius: 6, endRadius: halo
            )
        )
        for ring in 0..<2 {
            let phase = (seconds * 0.52 + Double(ring) * 0.5)
                .truncatingRemainder(dividingBy: 1)
            let radius = 22 + 38 * phase
            context.stroke(
                Path(ellipseIn: CGRect(x: layout.busX - radius, y: layout.busY - radius,
                                       width: radius * 2, height: radius * 2)),
                with: .color(ink.opacity(0.18 * (1 - phase))),
                lineWidth: 0.9
            )
        }

        for (index, route) in layout.routes.enumerated() where route.watts >= 0.15 {
            let isActive = route.metric == active
            let accent = flowTint(route.metric)
            let speed = 0.34 + 0.46 * route.fraction
            let count = isActive ? 4 : 2
            for dot in 0..<count {
                let phase = (seconds * speed + Double(index) * 0.17
                    + Double(dot) / Double(count)).truncatingRemainder(dividingBy: 1)
                let point = route.point(at: phase)
                let glow = sin(phase * .pi)
                let radius = min(2.1, max(1.1, route.width * 0.30))
                let outer = radius * 3.2
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - outer, y: point.y - outer,
                                           width: outer * 2, height: outer * 2)),
                    with: .radialGradient(
                        Gradient(colors: [accent.opacity(glow * (isActive ? 0.34 : 0.22)), .clear]),
                        center: point, startRadius: 0, endRadius: outer
                    )
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                           width: radius * 2, height: radius * 2)),
                    with: .color(accent.opacity(glow * (isActive ? 0.96 : 0.70)))
                )
            }

            guard isActive else { continue }
            let head = (seconds * (0.34 + 0.34 * route.fraction) + Double(index) * 0.12)
                .truncatingRemainder(dividingBy: 1)
            let tail = max(0, head - 0.2)
            let segment = route.segment(from: tail, to: head)
            context.stroke(segment, with: .color(accent.opacity(0.34)),
                           style: StrokeStyle(lineWidth: max(2.2, route.width * 0.55), lineCap: .round))
            context.stroke(segment, with: .color(accent.opacity(0.92)),
                           style: StrokeStyle(lineWidth: max(1.1, route.width * 0.24), lineCap: .round))
        }
    }

    private func revealRect(_ route: Route, reveal: CGFloat, size: CGSize) -> CGRect {
        let minX = min(route.start.x, route.end.x)
        let maxX = max(route.start.x, route.end.x)
        let visible = (maxX - minX) * min(1, max(0, reveal))
        return CGRect(x: minX - 4, y: -20,
                      width: max(0, visible + 8), height: size.height + 40)
    }

    private struct Layout {
        let size: CGSize
        let sample: MenuPowerSample?
        let components: MenuComponentPower

        var busX: CGFloat { size.width / 2 }
        var busY: CGFloat { size.height / 2 }
        var inputY: CGFloat { size.height * 0.28 }
        var batteryY: CGFloat { size.height * 0.72 }
        func outputY(_ index: Int) -> CGFloat { 34 + (size.height - 68) * CGFloat(index) / 2 }

        var otherWatts: Double? {
            sample?.system.map { max(0, $0 - (components.cpu ?? 0) - (components.gpu ?? 0)) }
        }

        var routes: [Route] {
            let flow = sample?.flow
            let battery = flow?.toBattery ?? 0
            let componentsTotal = (components.cpu ?? 0) + (components.gpu ?? 0)
            let scale = max(1, flow?.fromAdapter ?? 0, flow?.toSystem ?? 0, abs(battery), componentsTotal)
            let batteryNode = CGPoint(x: 84, y: batteryY)
            let left = CGPoint(x: busX - 20, y: busY)
            let right = CGPoint(x: busX + 20, y: busY)
            var routes = [
                Route(start: CGPoint(x: 84, y: inputY), end: left,
                      watts: flow?.fromAdapter ?? 0, scale: scale, metric: nil),
                Route(start: battery > 0 ? left : batteryNode, end: battery > 0 ? batteryNode : left,
                      watts: abs(battery), scale: scale, metric: .battery)
            ]

            for (index, metric) in [HarborWaveMetric.cpu, .gpu, .system].enumerated() {
                let value = [components.cpu, components.gpu, otherWatts][index]
                routes.append(Route(start: right,
                                    end: CGPoint(x: size.width - 90, y: outputY(index)),
                                    watts: value ?? 0, scale: scale, metric: metric))
            }
            return routes
        }

        func metric(at point: CGPoint) -> HarborWaveMetric? {
            routes.filter { $0.metric != nil }
                .compactMap { route -> (HarborWaveMetric, CGFloat)? in
                    guard let metric = route.metric, let distance = route.distance(to: point),
                          distance < max(16, route.width / 2 + 6) else { return nil }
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
        var width: CGFloat { 2.2 + 15 * pow(fraction, 0.62) }
        private var midX: CGFloat { (start.x + end.x) / 2 }

        var path: Path {
            Path { path in
                path.move(to: start)
                path.addCurve(to: end,
                              control1: CGPoint(x: midX, y: start.y),
                              control2: CGPoint(x: midX, y: end.y))
            }
        }

        func point(at t: Double) -> CGPoint {
            let u = 1 - t
            let x = u * u * u * start.x
                + 3 * u * u * t * midX
                + 3 * u * t * t * midX
                + t * t * t * end.x
            let y = u * u * (1 + 2 * t) * start.y
                + t * t * (3 - 2 * t) * end.y
            return CGPoint(x: x, y: y)
        }

        func segment(from startT: Double, to endT: Double) -> Path {
            Path { path in
                let steps = 18
                for index in 0...steps {
                    let t = startT + (endT - startT) * Double(index) / Double(steps)
                    let point = point(at: t)
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
        }

        func distance(to point: CGPoint) -> CGFloat? {
            guard (min(start.x, end.x)...max(start.x, end.x)).contains(point.x) else { return nil }
            return (0...20).map { index in
                let at = self.point(at: Double(index) / 20)
                return hypot(at.x - point.x, at.y - point.y)
            }.min()
        }
    }
}

/// A compact copy of the Status Trio ring card, sized for the three power
/// branches. Keeping the ring, centre value and underlined label in the same
/// order is what makes the block read at a glance instead of as three boxes of
/// small print.
private struct PowerRingNode: View {
    let label: LocalizedStringKey
    let text: String
    let unit: String
    let fraction: Double
    let tint: Color
    let active: Bool
    let action: () -> Void

    private let diameter: CGFloat = 42
    private let lineWidth: CGFloat = 4.5

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                ZStack {
                    Circle()
                        .inset(by: lineWidth / 2)
                        .stroke(.primary.opacity(0.075), lineWidth: lineWidth)
                    if fraction > 0.006 {
                        Circle()
                            .inset(by: lineWidth / 2)
                            .trim(from: 0, to: min(1, fraction))
                            .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.spring(duration: 0.55, bounce: 0.12), value: fraction)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(text)
                            .harborFont(12.5, weight: .semibold, design: .rounded)
                            .monospacedDigit()
                        Text(unit)
                            .harborFont(7.5, weight: .semibold)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 3)
                }
                .frame(width: diameter, height: diameter)

                Text(label)
                    .harborFont(9, weight: .medium)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 4)
            .frame(width: 84, height: 64)
            .background(.primary.opacity(active ? 0.10 : 0.035),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? tint.opacity(0.42) : .primary.opacity(0.055),
                                  lineWidth: active ? 1 : 0.75)
            )
            .scaleEffect(active ? 1.035 : 1)
            .shadow(color: active ? tint.opacity(0.12) : .clear, radius: active ? 8 : 0)
            .animation(.spring(duration: 0.32, bounce: 0.24), value: active)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(HarborJellyButtonStyle())
    }
}

/// A calm 60-second power trace for the dashboard header. It is deliberately
/// static: the old Sankey redrew gradients and particles at 30 fps, which made
/// the page feel busy and cost more CPU than the rest of the menu combined.
private struct PowerMiniTrend: View {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 2
            context.stroke(
                Path { path in
                    path.move(to: CGPoint(x: inset, y: size.height - inset))
                    path.addLine(to: CGPoint(x: size.width - inset, y: size.height - inset))
                },
                with: .color(.primary.opacity(0.07)),
                lineWidth: 0.7
            )

            let peak = samples.map(\.value).max() ?? 0
            let upper = max(30, peak * 1.25)
            let points = HarborWaveGeometry.points(
                samples, domain: 0...upper, in: size, window: window, inset: inset
            )
            guard let start = points.first, let end = points.last else { return }
            let path = HarborWaveGeometry.path(points)
            if points.count > 1 {
                var area = path
                area.addLine(to: CGPoint(x: end.x, y: size.height - inset))
                area.addLine(to: CGPoint(x: start.x, y: size.height - inset))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(
                    Gradient(colors: [tint.opacity(0.20), tint.opacity(0.01)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(path, with: .color(tint.opacity(0.18)),
                               style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(tint.opacity(0.9)),
                               style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            }
            context.fill(Path(ellipseIn: CGRect(x: end.x - 2.4, y: end.y - 2.4,
                                                width: 4.8, height: 4.8)),
                         with: .color(tint))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Trend chart

private struct PowerTrendChart: View {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let metric: HarborWaveMetric
    let peak: HarborWavePoint?
    let tint: Color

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
                        VStack(spacing: 5) {
                            LucideIcon(glyph: .gauge, size: 16)
                                .foregroundStyle(.tertiary)
                            Text("等待读数")
                                .harborFont(11, weight: .medium)
                                .foregroundStyle(.secondary)
                        }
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
                        .foregroundStyle(tint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                Spacer(minLength: 0)
                Text("现在")
            }
            .harborFont(10, weight: .medium)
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
        for fraction in [0.2, 0.5, 0.8] {
            context.stroke(horizontal(size.height * fraction), with: .color(.primary.opacity(0.085)),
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
                    Gradient(colors: [tint.opacity(0.22), .clear]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(path, with: .color(tint.opacity(0.14)),
                               style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(tint.opacity(0.92)),
                               style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
            }
            let outer = CGRect(x: end.x - 5, y: end.y - 5, width: 10, height: 10)
            context.fill(Path(ellipseIn: outer), with: .color(tint.opacity(0.16)))
            context.fill(Path(ellipseIn: CGRect(x: end.x - 2.2, y: end.y - 2.2, width: 4.4, height: 4.4)),
                         with: .color(tint.opacity(0.92)))
        }

        if let peak {
            let point = position(peak)
            context.stroke(horizontal(point.y), with: .color(tint.opacity(0.32)),
                           style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
            context.stroke(Path(ellipseIn: CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7)),
                           with: .color(tint.opacity(0.85)), lineWidth: 1)
        }
        if let reading {
            let point = position(reading)
            let marker = Path { path in
                path.move(to: CGPoint(x: point.x, y: 0))
                path.addLine(to: CGPoint(x: point.x, y: size.height))
            }
            context.stroke(marker, with: .color(tint.opacity(0.5)), lineWidth: 0.8)
            context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                         with: .color(tint))
        }
    }
}
