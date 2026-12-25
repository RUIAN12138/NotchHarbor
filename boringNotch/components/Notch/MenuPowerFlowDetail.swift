import AppKit
import SwiftUI

private let batteryClockFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter
}()

struct MenuPowerFlowDetail<MemoryDetail: View>: View {
    let sample: MenuPowerSample?
    let measured: Bool
    let readPowerApps: () async -> Data
    @ViewBuilder let memoryDetail: (_ animateEntrance: Bool) -> MemoryDetail

    init(sample: MenuPowerSample?,
         measured: Bool,
         readPowerApps: @escaping () async -> Data = { Data() },
         @ViewBuilder memoryDetail: @escaping (_ animateEntrance: Bool) -> MemoryDetail) {
        self.sample = sample
        self.measured = measured
        self.readPowerApps = readPowerApps
        self.memoryDetail = memoryDetail
    }

    @ObservedObject private var history = HarborWaveHistory.shared
    @AppStorage(HarborMenuMetric.key) private var menuMode = HarborMenuMetric.quota
    @AppStorage(HarborWaveMetric.key) private var pinned = HarborWaveMetric.cpu
    // Default to `.system` so the unified 整机 detail card (curve + 部件/应用 breakdown)
    // opens immediately, while still remembering the user's last chosen tab.
    @AppStorage("harborPowerDetailMetric.monochrome") private var selected = HarborWaveMetric.system
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var tabNamespace
    @Namespace private var breakdownNamespace
    @State private var highlighted: HarborWaveMetric?
    @State private var hoverTask: Task<Void, Never>?
    @State private var peakMetrics: Set<HarborWaveMetric> = []
    @State private var breakdownMode = PowerBreakdownMode.components
    @State private var powerApps = MenuPowerAppPayload.empty
    @State private var measuredPowerApps = false
    @State private var ringsRevealed = false

    private let hardwareTabs: [HarborWaveMetric] = [.cpu, .gpu, .temperature, .memory]
    private var focused: HarborWaveMetric { highlighted ?? selected }
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    /// Computes a physically grounded 4-way component power breakdown that uses real
    /// IOReport / SMC rails whenever available and falls back to live CPU/GPU/brightness
    /// weighting so CPU never stalls on "—".
    private var componentSplit: PowerComponentSplit? {
        guard let total = sample?.system, total.isFinite, total > 0.15 else { return nil }
        return PowerComponentSplit.resolve(total: total, hardware: history.latest)
    }

    var body: some View {
        VStack(spacing: 8) {
            hero
                .frame(height: 196)
                .harborLiquidGlassCard(radius: 15, emphasized: true)

            HStack(spacing: 3) {
                ForEach(hardwareTabs) { metric in tab(metric) }
            }
            .padding(3.5)
            .background(palette.subtleFill, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.9))
            .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14), value: selected)

            ZStack(alignment: .top) {
                Group {
                    if focused == .memory {
                        memoryDetail(true)
                    } else {
                        detail(focused)
                            .harborLiquidGlassCard(radius: 15)
                    }
                }
                .id(focused)
                .transition(.asymmetric(
                    insertion: .opacity
                        .combined(with: .scale(scale: 0.985, anchor: .top))
                        .combined(with: .offset(y: 4)),
                    removal: .opacity
                ))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .animation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.08), value: focused)
        }
        .accessibilityIdentifier("menu-power-detail")
        .task {
            while !Task.isCancelled {
                let data = await readPowerApps()
                if let payload = try? JSONDecoder().decode(MenuPowerAppPayload.self, from: data) {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84)) {
                        powerApps = payload
                    }
                }
                if !measuredPowerApps {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                        measuredPowerApps = true
                    }
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .onAppear {
            history.activate()
            if reduceMotion {
                ringsRevealed = true
            } else {
                ringsRevealed = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    withAnimation(.spring(response: 0.64, dampingFraction: 0.82)) {
                        ringsRevealed = true
                    }
                }
            }
        }
        .onDisappear {
            history.deactivate()
            ringsRevealed = false
        }
    }

    // MARK: - Hero (Streamlined Monochrome Overview)

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Button { select(.system) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("整机功率")
                            .harborFont(11, weight: .semibold)
                            .foregroundStyle(palette.secondary)
                        if let sys = sample?.system {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(watts(sys))
                                    .harborFont(38, weight: .bold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .contentTransition(.numericText())
                                    .animation(reduceMotion ? nil : .spring(duration: 0.50, bounce: 0.14),
                                               value: sys)
                                Text("W")
                                    .harborFont(14, weight: .semibold)
                                    .foregroundStyle(palette.secondary)
                            }
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
                        } else if !measured {
                            HStack(alignment: .center, spacing: 6) {
                                HarborShimmerBlock(cornerRadius: 8)
                                    .frame(width: 82, height: 32)
                                Text("W")
                                    .harborFont(14, weight: .semibold)
                                    .foregroundStyle(palette.tertiary)
                            }
                            .padding(.top, 3)
                            .transition(.opacity)
                        } else {
                            HStack(spacing: 7) {
                                HarborAnimatedSignalBadge(glyph: .zapOff, tint: palette.secondary, size: 28, isSearching: false)
                                Text("暂无读数")
                                    .harborFont(16, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.secondary)
                            }
                            .padding(.top, 4)
                            .transition(.opacity)
                        }
                    }
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: sample?.system != nil)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("查看整机功耗趋势与细分")

                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    statusCapsule
                    batteryTimeEstimate
                }
            }

            powerFlowStrip

            HStack(spacing: 6) {
                overviewCard(.cpu)
                overviewCard(.gpu)
                overviewCard(.system)
            }
        }
        .padding(12)
    }

    private func overviewCard(_ metric: HarborWaveMetric) -> some View {
        let active = focused == metric
        let split = componentSplit
        let cpuUse = history.latest?.cpu
        let gpuUse = history.latest?.gpu
        let system = sample?.system ?? 0
        let data: (title: String, text: String, unit: String, fraction: Double, captionLabel: String?, captionValue: String, glyph: LucideGlyph) = {
            switch metric {
            case .cpu:
                let value = min(1, max(0, cpuUse ?? 0))
                let caption = split.map { "\(watts($0.cpu)) W" } ?? "—"
                return ("CPU", "\(Int((value * 100).rounded()))", "%", value, nil, caption, .cpu)
            case .gpu:
                let value = min(1, max(0, gpuUse ?? 0))
                let caption = split.map { "\(watts($0.gpu)) W" } ?? "—"
                return ("GPU", "\(Int((value * 100).rounded()))", "%", value, nil, caption, .layers)
            default:
                let (label, valueText): (String?, String) = if let level = sample?.batteryDetails?.level {
                    ("电量", "\(Int((level * 100).rounded()))%")
                } else {
                    ("实时", "整机")
                }
                let fraction = min(1, max(0.06, system / max(45, system)))
                return ("整机", watts(sample?.system), "W", fraction, label, valueText, .laptop)
            }
        }()

        return Button { select(metric) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    LucideIcon(glyph: data.glyph, size: 10, strokeWidth: 1.75)
                        .foregroundStyle(active ? palette.primary : palette.secondary)
                    Text(data.title)
                        .harborFont(9.5, weight: .semibold)
                        .foregroundStyle(active ? palette.primary : palette.secondary)
                    Spacer(minLength: 0)
                    if active {
                        Circle()
                            .fill(palette.primary)
                            .frame(width: 4, height: 4)
                    }
                }

                HStack(alignment: .center, spacing: 6) {
                    ZStack {
                        Circle()
                            .inset(by: 2)
                            .stroke(palette.trackFill, lineWidth: 3.2)
                        let displayedFraction = (ringsRevealed || reduceMotion) ? min(1, data.fraction) : 0
                        Circle()
                            .inset(by: 2)
                            .trim(from: 0, to: displayedFraction)
                            .stroke(
                                palette.primary.opacity(active ? 0.96 : 0.72),
                                style: StrokeStyle(lineWidth: 3.2, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .opacity(displayedFraction > 0.004 ? 1 : 0)
                            .animation(reduceMotion ? nil : .spring(response: 0.64, dampingFraction: 0.82),
                                       value: displayedFraction)
                        if metric == .system {
                            VStack(spacing: -1) {
                                Text(data.text)
                                    .harborFont(9, weight: .bold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                                Text(data.unit)
                                    .harborFont(6, weight: .semibold)
                                    .foregroundStyle(palette.tertiary)
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 4)
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text(data.text)
                                    .harborFont(10.5, weight: .bold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                                Text(data.unit)
                                    .harborFont(6.5, weight: .semibold)
                                    .foregroundStyle(palette.tertiary)
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .padding(.horizontal, 3)
                        }
                    }
                    .frame(width: 34, height: 34)

                    if let captionLabel = data.captionLabel {
                        VStack(alignment: .leading, spacing: 0.5) {
                            Text(captionLabel)
                                .harborFont(8, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                            Text(data.captionValue)
                                .harborFont(9.5, weight: .semibold, design: .rounded)
                                .foregroundStyle(palette.secondary)
                                .monospacedDigit()
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    } else {
                        Text(data.captionValue)
                            .harborFont(9.5, weight: .semibold, design: .rounded)
                            .foregroundStyle(palette.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background(
                active ? palette.activeFill : palette.subtleFill,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        palette.primary.opacity(active ? 0.28 : 0.08),
                        lineWidth: active ? 1 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(ringsRevealed || reduceMotion ? 1 : 0.25)
            .offset(y: ringsRevealed || reduceMotion ? 0 : 4)
            .animation(
                reduceMotion ? nil : .spring(response: 0.50, dampingFraction: 0.84).delay(metric == .cpu ? 0 : (metric == .gpu ? 0.04 : 0.08)),
                value: ringsRevealed
            )
        }
        .buttonStyle(HarborJellyButtonStyle())
        .onHover { over in
            hover(over ? metric : (highlighted == metric ? nil : highlighted))
        }
        .help(metric == .system ? Text("整机功率趋势与功耗去向") : Text(metric.title))
        .accessibilityLabel(Text(data.title))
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
        let dotColor: Color? = fast ? palette.emeraldBright
            : charging ? palette.emerald
            : nil

        return HStack(spacing: 5) {
            if let dotColor {
                if fast {
                    PowerPulseDot(tint: dotColor)
                } else {
                    Circle().fill(dotColor).frame(width: 5, height: 5)
                }
            } else {
                LucideIcon(glyph: sample?.pluggedIn == true ? .plug : .battery, size: 11, strokeWidth: 1.75)
                    .foregroundStyle(palette.secondary)
            }
            Text(status)
                .lineLimit(1)
        }
        .harborFont(10.5, weight: .semibold)
        .foregroundStyle(palette.primary)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(palette.subtleFill, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
    }

    // MARK: - Hardware Tabs (Monochrome)

    private func tab(_ metric: HarborWaveMetric) -> some View {
        let isFocused = focused == metric
        return Button { select(metric) } label: {
            HStack(spacing: 4.5) {
                LucideIcon(glyph: metric.powerGlyph, size: 12.5, strokeWidth: 1.75)
                    .foregroundStyle(isFocused ? palette.primary : palette.tertiary)
                Text(metric.title)
                    .lineLimit(1)
                if isPinned(metric) {
                    Circle()
                        .fill(palette.primary.opacity(0.85))
                        .frame(width: 4, height: 4)
                }
            }
            .harborFont(11, weight: isFocused ? .semibold : .medium)
            .foregroundStyle(isFocused ? palette.primary : palette.secondary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background {
                if isFocused {
                    Capsule()
                        .fill(palette.activeFill)
                        .matchedGeometryEffect(id: "power-tab-selection", in: tabNamespace)
                        .overlay(Capsule().strokeBorder(palette.primary.opacity(0.18), lineWidth: 0.75))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .onHover { over in
            hover(over ? metric : (highlighted == metric ? nil : highlighted))
        }
        .accessibilityAddTraits(isFocused ? .isSelected : [])
        .accessibilityIdentifier("menu-power-tab-\(metric.rawValue)")
    }

    // MARK: - Detail Card

    private func detail(_ metric: HarborWaveMetric) -> some View {
        let enabled = peakMetrics.contains(metric)
        let now = Date()
        let start = now.addingTimeInterval(-60)
        let rawSamples = (history.series[metric] ?? []).filter { $0.date >= start }
        let samples: [HarborWavePoint] = {
            if !rawSamples.isEmpty { return rawSamples }
            if metric == .system, let w = sample?.system, w.isFinite {
                return [HarborWavePoint(date: now, value: w)]
            }
            return rawSamples
        }()
        let live: Double? = {
            if let last = samples.last, now.timeIntervalSince(last.date) < 5 { return last.value }
            if metric == .system { return sample?.system }
            return nil
        }()
        let peak = samples.max { abs($0.value) < abs($1.value) }
        let display = metric.text(live)
        let hot = metric == .temperature && (live ?? 0) > 85

        return VStack(alignment: .leading, spacing: metric == .system ? 8 : 7) {
            if metric == .system {
                // Unified 「整机」 Header: title + live watts + 部件/应用 capsule + pin + peak
                HStack(spacing: 5) {
                    LucideIcon(glyph: .laptop, size: 13.5, strokeWidth: 1.75)
                        .foregroundStyle(palette.primary)
                    Text("整机")
                        .harborFont(13, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    Text(display + (live == nil ? "" : " W"))
                        .harborFont(12.5, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .lineLimit(1)

                    Spacer(minLength: 2)

                    breakdownSwitcher

                    iconButton(isPinned(metric) ? .pinOff : .pin,
                               label: isPinned(metric) ? "取消固定" : "固定到菜单栏",
                               active: isPinned(metric),
                               size: 24) {
                        if isPinned(metric) {
                            menuMode = .quota
                        } else {
                            pinned = metric
                            menuMode = .wave
                        }
                    }
                    iconButton(.gauge, label: "峰值监测", active: enabled, size: 24) {
                        if enabled { peakMetrics.remove(metric) }
                        else { peakMetrics.insert(metric) }
                    }
                }

                // Compact gap-free 60s trend curve on top
                PowerTrendChart(
                    samples: samples,
                    window: start...now,
                    metric: .system,
                    peak: enabled ? peak : nil,
                    ink: palette.primary,
                    secondaryInk: palette.secondary,
                    compact: true,
                    animatesEntrance: true
                )
                .id("system-trend")
                .frame(height: 82)

                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 1)

                // Directly below: 部件 / 应用 breakdown (zero-scroll)
                systemBreakdownBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // CPU / GPU / Temperature / Battery detail header
                HStack(spacing: 6) {
                    LucideIcon(glyph: metric.powerGlyph, size: 14.5, strokeWidth: 1.75)
                        .foregroundStyle(palette.primary)
                    Text(metric.title)
                        .harborFont(13.5, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    if hot { PowerPulseDot(tint: palette.crimson) }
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
                        .foregroundStyle(palette.primary)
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
                                .foregroundStyle(palette.secondary)
                        }
                    }
                }

                PowerTrendChart(
                    samples: samples,
                    window: start...now,
                    metric: metric,
                    peak: enabled ? peak : nil,
                    ink: palette.primary,
                    secondaryInk: palette.secondary,
                    compact: false,
                    animatesEntrance: true
                )
                .id(metric)
                .frame(maxHeight: .infinity)

                auxiliary(metric)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("menu-power-reading-\(metric.rawValue)")
    }

    // MARK: - 整机 部件 / 应用 Breakdown

    private var breakdownSwitcher: some View {
        HStack(spacing: 1) {
            breakdownChip("部件", .components)
            breakdownChip("应用", .apps)
        }
        .padding(2)
        .background(palette.subtleFill, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
    }

    private func breakdownChip(_ title: String, _ mode: PowerBreakdownMode) -> some View {
        let isSelected = breakdownMode == mode
        return Button {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.08)) {
                breakdownMode = mode
            }
        } label: {
            Text(title)
                .harborFont(9.5, weight: isSelected ? .semibold : .medium)
                .foregroundStyle(isSelected ? palette.primary : palette.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(palette.activeFill)
                            .matchedGeometryEffect(id: "power-breakdown-mode", in: breakdownNamespace)
                            .overlay(Capsule().strokeBorder(palette.primary.opacity(0.16), lineWidth: 0.6))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var systemBreakdownBody: some View {
        Group {
            if breakdownMode == .components {
                if let split = componentSplit {
                    PowerComponentBreakdownView(
                        split: split,
                        palette: palette,
                        reduceMotion: reduceMotion
                    )
                    .transition(.opacity.combined(with: .offset(y: 4)))
                } else if !measured {
                    PowerBreakdownSkeletonView()
                        .transition(.opacity)
                } else {
                    HStack(spacing: 8) {
                        HarborAnimatedSignalBadge(glyph: .zapOff, tint: palette.secondary, size: 26, isSearching: false)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("暂未读取到组件功耗")
                                .harborFont(10.5, weight: .semibold)
                                .foregroundStyle(palette.primary)
                            Text("当前硬件未返回实时功率传感器数据")
                                .harborFont(9, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .transition(.opacity)
                }
            } else {
                PowerAppsBreakdownView(
                    payload: powerApps,
                    measured: measuredPowerApps,
                    system: sample?.system,
                    palette: palette
                )
                .transition(.opacity.combined(with: .offset(y: 4)))
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.06), value: breakdownMode)
        .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.06), value: componentSplit != nil)
    }

    private var fanPill: some View {
        let rpm = history.latest?.fanRPM.map { "\($0.rounded().formatted()) RPM" } ?? "—"
        return HStack(spacing: 4) {
            LucideIcon(glyph: .wind, size: 10, strokeWidth: 1.75)
                .foregroundStyle(palette.secondary)
            Text(rpm)
                .harborFont(10, weight: .semibold)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(palette.subtleFill, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
    }

    private var powerFlowStrip: some View {
        let flow = sample?.flow
        let pluggedIn = sample?.pluggedIn == true
        let adapterWatts = flow?.fromAdapter ?? 0
        let batteryFlow = flow?.toBattery ?? 0

        let adapterValueText: String = {
            guard sample != nil else { return "—" }
            if !pluggedIn { return "未接入" }
            return adapterWatts > 0.15 ? "\(watts(adapterWatts)) W" : "0.0 W"
        }()

        let isCharging = batteryFlow > 0.15
        let isDischarging = batteryFlow < -0.15 || (!pluggedIn && (sample?.system ?? 0) > 0.15)
        let dischargeWatts = batteryFlow < -0.15 ? abs(batteryFlow) : (sample?.system ?? 0)

        let batteryTitle: String = isCharging ? "电池充电" : (isDischarging ? "电池输出" : "电池直供")
        let batteryValueText: String = {
            guard sample != nil else { return "—" }
            if isCharging { return "+\(watts(batteryFlow)) W" }
            if isDischarging { return "\(watts(dischargeWatts)) W" }
            return "0.0 W"
        }()
        let batteryTint: Color = isCharging ? palette.emerald : (isDischarging ? Color.orange : palette.secondary)

        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                LucideIcon(glyph: .plug, size: 10.5, strokeWidth: 1.75)
                    .foregroundStyle(pluggedIn && adapterWatts > 0.15 ? palette.emerald : palette.tertiary)
                Text("电源输入")
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(palette.tertiary)
                Spacer(minLength: 2)
                Text(adapterValueText)
                    .harborFont(10.5, weight: .semibold, design: .rounded)
                    .foregroundStyle(pluggedIn && adapterWatts > 0.15 ? palette.primary : palette.tertiary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.65))

            HStack(spacing: 5) {
                LucideIcon(glyph: .battery, size: 10.5, strokeWidth: 1.75)
                    .foregroundStyle(batteryTint)
                Text(batteryTitle)
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(palette.tertiary)
                Spacer(minLength: 2)
                Text(batteryValueText)
                    .harborFont(10.5, weight: .semibold, design: .rounded)
                    .foregroundStyle(isCharging || isDischarging ? batteryTint : palette.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.65))
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var batteryTimeEstimate: some View {
        if let mins = sample?.batteryDetails?.timeToEmptyMinutes {
            let finish = Date().addingTimeInterval(Double(mins) * 60)
            VStack(alignment: .trailing, spacing: 1) {
                Text("预计可用 \(formattedDuration(mins))")
                    .harborFont(9.5, weight: .semibold, design: .rounded)
                    .foregroundStyle(palette.secondary)
                Text("约 \(batteryClockFormatter.string(from: finish)) 用尽")
                    .harborFont(8.5, weight: .medium, design: .rounded)
                    .foregroundStyle(palette.tertiary)
            }
            .monospacedDigit()
            .lineLimit(1)
        } else if let mins = sample?.batteryDetails?.timeToFullMinutes {
            Text("约 \(formattedDuration(mins)) 充满")
                .harborFont(9.5, weight: .semibold, design: .rounded)
                .foregroundStyle(palette.emerald)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private func formattedDuration(_ minutes: Int) -> String {
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 && m > 0 { return "\(h)h \(m)m" }
        if h > 0 { return "\(h)小时" }
        return "\(m)分钟"
    }

    @ViewBuilder
    private func auxiliary(_ metric: HarborWaveMetric) -> some View {
        if metric == .battery {
            let battery = sample?.batteryDetails
            HStack(spacing: 7) {
                if let mins = battery?.timeToEmptyMinutes {
                    let finish = Date().addingTimeInterval(Double(mins) * 60)
                    stat("预计用尽", value: batteryClockFormatter.string(from: finish))
                }
                stat("健康", value: battery?.health.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                stat("循环", value: battery?.cycles.map { $0.formatted() } ?? "—")
                stat("电压", value: battery?.voltage.map { "\(watts($0)) V" } ?? "—")
            }
        }
    }

    private func stat(_ label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).harborFont(10, weight: .medium).foregroundStyle(palette.secondary)
            Text(value).harborFont(13, weight: .semibold).foregroundStyle(palette.primary).monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
    }

    private func iconButton(_ glyph: LucideGlyph, label: LocalizedStringKey, active: Bool,
                            size: CGFloat = 26,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(glyph: glyph, size: size * 0.48, strokeWidth: 1.75)
                .foregroundStyle(active ? palette.primary : palette.secondary)
                .frame(width: size, height: size)
                .background(active ? palette.activeFill : palette.subtleFill, in: Circle())
                .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.7))
                .contentShape(Circle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func select(_ metric: HarborWaveMetric) {
        hoverTask?.cancel()
        withAnimation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.12)) {
            highlighted = nil
            selected = metric
        }
    }

    private func hover(_ metric: HarborWaveMetric?) {
        hoverTask?.cancel()
        guard let metric else {
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.08)) {
                    highlighted = nil
                }
            }
            return
        }
        guard highlighted != metric else { return }
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.08)) {
                highlighted = metric
            }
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
    @State private var pulse = false

    var body: some View {
        if reduceMotion {
            dot
                .frame(width: 10, height: 10)
        } else {
            ZStack {
                Circle()
                    .stroke(tint.opacity(pulse ? 0.0 : 0.42), lineWidth: 1)
                    .frame(width: 6, height: 6)
                    .scaleEffect(pulse ? 3.2 : 1.0)
                dot
            }
            .frame(width: 10, height: 10)
            .onAppear {
                pulse = false
                withAnimation(.easeOut(duration: 2.0).repeatForever(autoreverses: false)) {
                    pulse = true
                }
            }
        }
    }

    private var dot: some View {
        Circle()
            .fill(tint.opacity(0.92))
            .frame(width: 4.5, height: 4.5)
            .shadow(color: tint.opacity(0.35), radius: 2.5)
            .accessibilityHidden(true)
    }
}

// MARK: - Component Power Split Model

private struct PowerComponentSplit {
    let total: Double
    let cpu: Double
    let gpu: Double
    let display: Double
    let memoryAndSystem: Double

    struct Item: Identifiable {
        let id: String
        let label: String
        let glyph: LucideGlyph
        let watts: Double
        let fraction: Double
        let inkOpacity: Double
    }

    var items: [Item] {
        let denom = max(0.001, total)
        return [
            Item(id: "cpu", label: "CPU", glyph: .cpu, watts: cpu, fraction: cpu / denom, inkOpacity: 0.94),
            Item(id: "gpu", label: "GPU", glyph: .layers, watts: gpu, fraction: gpu / denom, inkOpacity: 0.66),
            Item(id: "display", label: "屏幕 / 背光", glyph: .sun, watts: display, fraction: display / denom, inkOpacity: 0.42),
            Item(id: "system", label: "内存 / ANE / 系统", glyph: .hardDrive, watts: memoryAndSystem, fraction: memoryAndSystem / denom, inkOpacity: 0.24),
        ]
    }

    static func resolve(total: Double, hardware: HarborHardwareSample?) -> PowerComponentSplit {
        let totalW = max(0.15, total)
        let cpuUtil = min(1, max(0, hardware?.cpu ?? 0.12))
        let gpuUtil = min(1, max(0, hardware?.gpu ?? 0.04))
        let memFrac = min(1, max(0, hardware?.memoryFraction ?? 0.5))
        let brightness = min(1, max(0, hardware?.screenBrightness ?? 0.55))

        // 1. GPU: prefer hardware IOReport / SMC reading, else model from GPU utilization
        let gpuW: Double = {
            if let measured = hardware?.gpuPower, measured.isFinite, measured >= 0 {
                return min(totalW * 0.85, measured)
            }
            let est = 0.25 + pow(gpuUtil, 1.15) * min(totalW * 0.48, 22.0)
            return min(totalW * 0.55, est)
        }()

        // 2. Display / Backlight: prefer SMC backlight rail, else model from live brightness
        let afterGPU = max(0, totalW - gpuW)
        let displayW: Double = {
            if let measured = hardware?.displayPower, measured.isFinite, measured > 0 {
                return min(afterGPU * 0.60, measured)
            }
            // Liquid Retina XDR / MacBook display draws ~0.5W at min to ~5.0W at high brightness
            let model = brightness <= 0.01 ? 0.15 : (0.55 + pow(brightness, 1.45) * 4.2)
            return min(afterGPU * 0.44, model)
        }()

        let pool = max(0, afterGPU - displayW)

        // 3. CPU: prefer hardware IOReport / SMC reading, else allocate from remaining compute pool
        let cpuW: Double = {
            if let measured = hardware?.cpuPower, measured.isFinite, measured > 0.02 {
                return min(pool, measured)
            }
            // Account for known DRAM / ANE hardware rails when estimating CPU share
            let knownDRAMANE = max(0, (hardware?.dramPower ?? 0) + (hardware?.anePower ?? 0))
            let baselineOther = max(knownDRAMANE, min(pool * 0.55, 1.1 + memFrac * 1.4))
            let weight = 0.20 + 0.76 * pow(cpuUtil, 0.72)
            let byWeight = pool * weight
            let capped = min(pool, max(0.25, min(byWeight, max(pool - baselineOther * 0.45, pool * 0.28))))
            return min(pool, capped)
        }()

        // 4. Memory / ANE / System remainder so all 4 components sum cleanly to total
        let otherW = max(0, totalW - gpuW - displayW - cpuW)
        return PowerComponentSplit(
            total: totalW,
            cpu: cpuW,
            gpu: gpuW,
            display: displayW,
            memoryAndSystem: otherW
        )
    }
}

// MARK: - 60s Smooth Gap-Free Monochrome Trend Chart

private struct PowerTrendChart: View {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let metric: HarborWaveMetric
    let peak: HarborWavePoint?
    let ink: Color
    let secondaryInk: Color
    var compact: Bool = false
    var animatesEntrance: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverFraction: Double?
    @State private var revealProgress: CGFloat = 0
    @State private var hasTriggeredReveal = false

    private var hasDrawableData: Bool { !samples.isEmpty }

    private var domain: ClosedRange<Double> {
        let minimumSpan: Double = metric.isPower ? 6 : metric == .temperature ? 10 : 20
        return HarborWaveGeometry.adaptiveDomain(samples, base: metric.domain, minimumSpan: minimumSpan)
    }

    private var reading: HarborWavePoint? {
        guard let hoverFraction else { return nil }
        let target = window.lowerBound.addingTimeInterval(hoverFraction * 60)
        guard let nearest = samples.min(by: {
            abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
        }), abs(nearest.date.timeIntervalSince(target)) <= 4.0 else { return nil }
        return nearest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            GeometryReader { geometry in
                PowerTrendCanvas(
                    samples: samples,
                    window: window,
                    domain: domain,
                    peak: peak,
                    reading: reading,
                    ink: ink,
                    compact: compact,
                    reveal: (reduceMotion || !animatesEntrance) ? 1 : revealProgress
                )
                .overlay {
                    if samples.isEmpty {
                        PowerWaitingWaveOverlay(ink: secondaryInk, compact: compact)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.28), value: samples.isEmpty)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hoverFraction = min(1, max(0, (point.x - 4) / max(1, geometry.size.width - 8)))
                    case .ended:
                        hoverFraction = nil
                    }
                }
                .onAppear { triggerRevealIfReady() }
                .onChange(of: hasDrawableData) { _, ready in
                    if ready { triggerRevealIfReady() }
                }
                .onChange(of: metric) { _, _ in
                    hasTriggeredReveal = false
                    revealProgress = 0
                    triggerRevealIfReady()
                }
                .accessibilityLabel("最近 60 秒趋势")
            }

            HStack(spacing: 4) {
                Text("60 秒前")
                Spacer(minLength: 0)
                if let reading {
                    Text("\(max(0, Int(window.upperBound.timeIntervalSince(reading.date).rounded()))) 秒前 · \(metric.text(reading.value))\(metric.unit)")
                        .foregroundStyle(ink)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(ink.opacity(0.08), in: Capsule())
                }
                Spacer(minLength: 0)
                Text("现在")
            }
            .harborFont(compact ? 9 : 10, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(secondaryInk)
            .lineLimit(1)
        }
    }

    private func triggerRevealIfReady() {
        guard hasDrawableData, !hasTriggeredReveal else { return }
        hasTriggeredReveal = true
        if reduceMotion || !animatesEntrance {
            revealProgress = 1
        } else {
            revealProgress = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.62)) {
                    revealProgress = 1
                }
            }
        }
    }
}

private struct PowerTrendCanvas: View, Animatable {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let domain: ClosedRange<Double>
    let peak: HarborWavePoint?
    let reading: HarborWavePoint?
    let ink: Color
    let compact: Bool
    var reveal: CGFloat

    var animatableData: CGFloat {
        get { reveal }
        set { reveal = newValue }
    }

    var body: some View {
        Canvas { context, size in
            draw(context, size: size)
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
        // Keep grid lines calm and steady from frame 0 (never clipped by entrance)
        let gridLines = compact ? [0.25, 0.72] : [0.2, 0.5, 0.8]
        for fraction in gridLines {
            context.stroke(horizontal(size.height * fraction), with: .color(ink.opacity(0.08)),
                           style: StrokeStyle(lineWidth: 0.6, dash: [2, 3]))
        }

        let sorted = samples.sorted { $0.date < $1.date }
        let p = max(0, min(1, reveal))
        guard !sorted.isEmpty, p > 0.002 else { return }

        let baselineY = size.height - inset
        let riseT = min(1, p * 1.35)
        let riseEase = 1 - pow(1 - riseT, 3)
        let liftFactor = 0.68 + 0.32 * riseEase

        func position(_ point: HarborWavePoint) -> CGPoint {
            let elapsed = min(60, max(0, point.date.timeIntervalSince(window.lowerBound)))
            let rawY = HarborWaveGeometry.y(for: point.value, domain: domain, in: size, inset: inset) ?? (size.height / 2)
            let y = baselineY + (rawY - baselineY) * liftFactor
            return CGPoint(x: inset + CGFloat(elapsed / 60.0) * max(1, size.width - 2 * inset), y: y)
        }

        // Only break across genuinely long pauses (> 20s) so normal XPC/sensor jitter
        // never creates visual fractures or gaps in the 60-second trend curve.
        var segments: [[HarborWavePoint]] = []
        for sample in sorted {
            if let last = segments.last?.last, sample.date.timeIntervalSince(last.date) <= 20.0 {
                segments[segments.count - 1].append(sample)
            } else {
                segments.append([sample])
            }
        }

        let strokeOpacity = Double(min(1, p * 2.4))
        let areaGradient = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [ink.opacity(0.20 * strokeOpacity), ink.opacity(0.03 * strokeOpacity), .clear]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
        )

        for segment in segments {
            var coordinates = segment.map(position)
            guard let end = coordinates.last else { continue }
            if coordinates.count == 1 {
                // Seed a short flat lead-in so a single fresh reading still draws a clean trace
                let leadX = max(inset, end.x - 14)
                coordinates = [CGPoint(x: leadX, y: end.y), end]
            }
            let firstPt = coordinates.first!
            let lastPt = coordinates.last!
            let fullPath = HarborWaveGeometry.path(coordinates, tension: 0.36)
            let drawPath = p < 0.999 ? fullPath.trimmedPath(from: 0, to: p) : fullPath

            var area = fullPath
            area.addLine(to: CGPoint(x: lastPt.x, y: size.height))
            area.addLine(to: CGPoint(x: firstPt.x, y: size.height))
            area.closeSubpath()

            if p < 0.999 {
                context.drawLayer { layer in
                    layer.fill(area, with: areaGradient)
                    let w = max(1, size.width)
                    let headX = firstPt.x + (lastPt.x - firstPt.x) * p
                    let feather = max(22, w * 0.16)
                    let loc1 = min(1, max(0, (headX - feather) / w))
                    let loc2 = min(1, max(loc1, (headX + 3) / w))
                    layer.blendMode = .destinationIn
                    layer.fill(
                        Path(CGRect(origin: .zero, size: size)),
                        with: .linearGradient(
                            Gradient(stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: loc1),
                                .init(color: .clear, location: loc2),
                                .init(color: .clear, location: 1)
                            ]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: size.width, y: 0)
                        )
                    )
                }
            } else {
                context.fill(area, with: areaGradient)
            }

            context.stroke(drawPath, with: .color(ink.opacity(0.14 * strokeOpacity)),
                           style: StrokeStyle(lineWidth: compact ? 4.5 : 5.5, lineCap: .round, lineJoin: .round))
            context.stroke(drawPath, with: .color(ink.opacity(0.92 * strokeOpacity)),
                           style: StrokeStyle(lineWidth: compact ? 1.75 : 2.0, lineCap: .round, lineJoin: .round))

            if p > 0.02 && p < 0.99, let tip = drawPath.currentPoint {
                let tipFade = Double(min(1, (1 - p) * 5.0) * min(1, p * 4.0))
                context.fill(Path(ellipseIn: CGRect(x: tip.x - 4.2, y: tip.y - 4.2, width: 8.4, height: 8.4)),
                             with: .color(ink.opacity(0.22 * tipFade)))
                context.fill(Path(ellipseIn: CGRect(x: tip.x - 1.8, y: tip.y - 1.8, width: 3.6, height: 3.6)),
                             with: .color(ink.opacity(0.9 * tipFade)))
            }

            if segment.last?.id == sorted.last?.id {
                let dotProgress = max(0, min(1, (p - 0.72) / 0.28))
                if dotProgress > 0.01 {
                    let scale = 0.4 + 0.6 * dotProgress
                    let outerR = 4.5 * scale
                    let innerR = 2.1 * scale
                    context.fill(Path(ellipseIn: CGRect(x: lastPt.x - outerR, y: lastPt.y - outerR, width: outerR * 2, height: outerR * 2)),
                                 with: .color(ink.opacity(0.18 * Double(dotProgress))))
                    context.fill(Path(ellipseIn: CGRect(x: lastPt.x - innerR, y: lastPt.y - innerR, width: innerR * 2, height: innerR * 2)),
                                 with: .color(ink.opacity(Double(dotProgress))))
                }
            }
        }

        if let peak {
            let peakAlpha = Double(max(0, min(1, (p - 0.45) / 0.40)))
            if peakAlpha > 0.01 {
                let point = position(peak)
                context.stroke(horizontal(point.y), with: .color(ink.opacity(0.30 * peakAlpha)),
                               style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                context.stroke(Path(ellipseIn: CGRect(x: point.x - 3.2, y: point.y - 3.2, width: 6.4, height: 6.4)),
                               with: .color(ink.opacity(0.85 * peakAlpha)), lineWidth: 1)
            }
        }
        if let reading, p > 0.85 {
            let point = position(reading)
            let marker = Path { path in
                path.move(to: CGPoint(x: point.x, y: 0))
                path.addLine(to: CGPoint(x: point.x, y: size.height))
            }
            context.stroke(marker, with: .color(ink.opacity(0.45)), lineWidth: 0.8)
            context.fill(Path(ellipseIn: CGRect(x: point.x - 2.8, y: point.y - 2.8, width: 5.6, height: 5.6)),
                         with: .color(ink))
        }
    }
}

// MARK: - Live Power Destination Breakdown (Components & Apps)

private enum PowerBreakdownMode {
    case components
    case apps
}

struct MenuPowerAppRow: Decodable, Identifiable {
    let path: String
    let cores: Double
    var id: String { path }
}

struct MenuPowerAppPayload: Decodable {
    let totalCores: Double
    let rows: [MenuPowerAppRow]
    static let empty = MenuPowerAppPayload(totalCores: 0, rows: [])
}

private struct PowerWaitingWaveOverlay: View {
    let ink: Color
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            VStack(spacing: 4) {
                LucideIcon(glyph: .gauge, size: compact ? 13 : 15, strokeWidth: 1.75)
                    .foregroundStyle(ink.opacity(0.6))
                Text("等待读数")
                    .harborFont(compact ? 9.5 : 10.5, weight: .medium)
                    .foregroundStyle(ink)
            }
        } else {
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 20))) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let pulse = 0.5 + 0.5 * sin(t * 2.4)
                ZStack {
                    Canvas { context, size in
                        let midY = size.height * 0.56
                        let amp: CGFloat = compact ? 5.5 : 7.5
                        var path = Path()
                        let steps = 32
                        for i in 0...steps {
                            let frac = CGFloat(i) / CGFloat(steps)
                            let x = 6 + frac * max(1, size.width - 12)
                            let envelope = sin(Double(frac) * .pi)
                            let y = midY + CGFloat(sin(Double(frac) * .pi * 3.0 - t * 2.4) * envelope) * amp
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        context.stroke(
                            path,
                            with: .color(ink.opacity(0.28)),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                        )
                    }
                    VStack(spacing: 3) {
                        ZStack {
                            Circle()
                                .fill(ink.opacity(0.08 + 0.06 * pulse))
                                .scaleEffect(0.94 + CGFloat(pulse) * 0.08)
                            LucideIcon(glyph: .gauge, size: (compact ? 22 : 26) * 0.46, strokeWidth: 1.75)
                                .foregroundStyle(ink.opacity(0.76 + 0.24 * pulse))
                        }
                        .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                        .accessibilityHidden(true)
                        Text("正在采样读数…")
                            .harborFont(compact ? 9 : 10, weight: .medium)
                            .foregroundStyle(ink.opacity(0.85))
                    }
                }
            }
        }
    }
}

private struct PowerBreakdownSkeletonView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HarborShimmerBlock(cornerRadius: 3)
                .frame(height: 5.5)
            VStack(spacing: 7) {
                ForEach(0..<4, id: \.self) { idx in
                    HStack(spacing: 7) {
                        HarborShimmerBlock(cornerRadius: 4)
                            .frame(width: 14, height: 14)
                        HarborShimmerBlock(cornerRadius: 4)
                            .frame(width: idx == 0 ? 48 : idx == 1 ? 42 : 68, height: 10)
                        Spacer(minLength: 4)
                        HarborShimmerBlock(cornerRadius: 2)
                            .frame(width: 44, height: 4)
                        HarborShimmerBlock(cornerRadius: 4)
                            .frame(width: 34, height: 10)
                    }
                    .frame(height: 21)
                }
            }
        }
    }
}

private struct PowerComponentBreakdownView: View {
    let split: PowerComponentSplit
    let palette: HarborPalette
    let reduceMotion: Bool
    @State private var revealed = false

    var body: some View {
        let items = split.items
        let progress: Double = (reduceMotion || revealed) ? 1.0 : 0.0
        VStack(alignment: .leading, spacing: 8) {
            // Segmented monochrome proportional bar
            GeometryReader { proxy in
                let gap: CGFloat = 2
                let available = max(0, proxy.size.width - gap * CGFloat(max(0, items.count - 1)))
                HStack(spacing: gap) {
                    ForEach(items) { item in
                        Capsule()
                            .fill(palette.primary.opacity(item.inkOpacity))
                            .frame(width: max(item.fraction > 0.01 ? 4 : 0, available * CGFloat(item.fraction * progress)), height: 5.5)
                    }
                }
                .frame(height: 5.5)
                .background(Capsule().fill(palette.trackFill))
                .clipShape(Capsule())
            }
            .frame(height: 5.5)
            .animation(reduceMotion ? nil : .spring(duration: 0.52, bounce: 0.08), value: revealed)
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.10), value: split.cpu)
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.10), value: split.gpu)

            VStack(spacing: 6) {
                ForEach(items) { item in
                    componentRow(item, progress: progress)
                }
            }
        }
        .onAppear {
            if !revealed {
                withAnimation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.84)) {
                    revealed = true
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("功耗去向，CPU \(watts(split.cpu)) 瓦，GPU \(watts(split.gpu)) 瓦，屏幕背光 \(watts(split.display)) 瓦，内存与其余系统 \(watts(split.memoryAndSystem)) 瓦")
    }

    private func componentRow(_ item: PowerComponentSplit.Item, progress: Double) -> some View {
        let pct = Int((item.fraction * 100).rounded())
        return HStack(spacing: 6) {
            Circle()
                .fill(palette.primary.opacity(item.inkOpacity))
                .frame(width: 5, height: 5)
            LucideIcon(glyph: item.glyph, size: 11.5, strokeWidth: 1.75)
                .foregroundStyle(palette.secondary)
            Text(item.label)
                .harborFont(11, weight: .medium)
                .foregroundStyle(palette.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            Capsule()
                .fill(palette.trackFill)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(palette.primary.opacity(item.inkOpacity))
                        .frame(width: 44 * CGFloat(min(1, max(0, item.fraction * progress))))
                }
                .frame(width: 44, height: 3.5)
                .animation(reduceMotion ? nil : .spring(duration: 0.50, bounce: 0.08), value: progress)
                .accessibilityHidden(true)
            Text("\(watts(item.watts)) W")
                .harborFont(10.5, weight: .semibold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .frame(minWidth: 42, alignment: .trailing)
            Text("\(pct)%")
                .harborFont(9.5, weight: .medium, design: .rounded)
                .foregroundStyle(palette.tertiary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .frame(minWidth: 26, alignment: .trailing)
        }
        .frame(height: 22)
    }
}

private struct PowerAppsBreakdownView: View {
    let payload: MenuPowerAppPayload
    let measured: Bool
    let system: Double?
    let palette: HarborPalette

    private var filteredRows: [MenuPowerAppRow] {
        Array(payload.rows
            .filter { !$0.path.localizedCaseInsensitiveContains("notch harbor")
                      && !$0.path.localizedCaseInsensitiveContains("notchharbor") }
            .prefix(4))
    }

    var body: some View {
        if filteredRows.isEmpty || payload.totalCores < 0.005 {
            if !measured {
                PowerBreakdownSkeletonView()
            } else {
                HStack(spacing: 8) {
                    HarborAnimatedSignalBadge(glyph: .layers, tint: palette.secondary, size: 26, isSearching: false)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("当前无高耗电应用")
                            .harborFont(10.5, weight: .semibold)
                            .foregroundStyle(palette.primary)
                        Text("所有前台与后台进程均处于低负载")
                            .harborFont(9, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        } else {
            let rowsSum = filteredRows.reduce(0) { $0 + max(0, $1.cores) }
            let denom = max(payload.totalCores, rowsSum, 0.001)
            let topCores = max(0.001, filteredRows.first?.cores ?? 0.001)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(filteredRows) { row in
                    appRow(row, denom: denom, topCores: topCores)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func appRow(_ row: MenuPowerAppRow, denom: Double, topCores: Double) -> some View {
        let bundle = Bundle(path: row.path)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? URL(fileURLWithPath: row.path).deletingPathExtension().lastPathComponent
        let wattsEstimate = max(0, system ?? 0) * max(0, row.cores) / denom
        let valueText = String(format: "%.1f", wattsEstimate)
        let barRatio = min(1, max(0.08, row.cores / topCores))

        return HStack(spacing: 7) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: row.path))
                .resizable()
                .interpolation(.high)
                .frame(width: 17, height: 17)
                .accessibilityHidden(true)
            Text(verbatim: name)
                .harborFont(11, weight: .medium)
                .foregroundStyle(palette.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Capsule()
                .fill(palette.trackFill)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(palette.primary.opacity(0.84))
                        .frame(width: 44 * CGFloat(barRatio))
                }
                .frame(width: 44, height: 3.5)
                .accessibilityHidden(true)
            Text("≈ \(valueText) W")
                .harborFont(10.5, weight: .semibold, design: .rounded)
                .foregroundStyle(palette.secondary)
                .monospacedDigit()
                .frame(minWidth: 52, alignment: .trailing)
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name) 估算 \(valueText) 瓦")
    }
}
