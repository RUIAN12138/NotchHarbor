import AppKit
import SwiftUI

// MARK: - Trace

/// One minute of whole-machine wattage, kept for the headline sparkline.
///
/// The page used to describe power with a hand-drawn curve between three
/// badges. A dashboard answers the same question better with a number and its
/// recent shape (Stats, exelban/stats, MIT): how many watts right now, and is it
/// climbing. Fed from the same 1 s SMC reading the headline already uses, so it
/// costs no extra sampling.
@MainActor
final class HarborPowerTrace: ObservableObject {
    struct Point: Identifiable {
        let id = UUID()
        let date: Date
        let watts: Double
        /// Measured GPU watts at the same tick, when the rail has reported.
        let gpu: Double?
    }

    static let shared = HarborPowerTrace()
    static let window: TimeInterval = 60

    @Published private(set) var points: [Point] = []

    private init() {}

    func append(_ watts: Double?, gpu: Double? = nil) {
        guard let watts, watts.isFinite, watts >= 0 else { return }
        let now = Date()
        let measured = gpu.flatMap { $0.isFinite ? max(0, $0) : nil }
        points.append(Point(date: now, watts: watts, gpu: measured))
        let cutoff = now.addingTimeInterval(-Self.window)
        if let firstLive = points.firstIndex(where: { $0.date >= cutoff }), firstLive > 0 {
            points.removeFirst(firstLive)
        }
    }

    func clear() {
        points.removeAll()
    }
}

// MARK: - Hero

/// The power tab's headline: what the machine draws, where it comes from, and
/// what the last minute looked like.
///
/// Layout follows the KPI card pattern shared by Tremor (tremorlabs/tremor,
/// Apache-2.0) and Stats' module headers: one oversized tabular number, a range
/// hint, a sparkline underneath, and the breakdown as legend dots rather than
/// as its own diagram.
struct MenuPowerFlowDetail: View {
    let sample: MenuPowerSample?
    let measured: Bool
    let animates: Bool

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var trace = HarborPowerTrace.shared

    private var tint: Color {
        colorScheme == .dark ? Color(red: 0.39, green: 0.88, blue: 0.82)
            : Color(red: 0.05, green: 0.46, blue: 0.43)
    }

    private var supplementTint: Color {
        colorScheme == .dark ? Color(red: 1.0, green: 0.71, blue: 0.31)
            : Color(red: 0.80, green: 0.45, blue: 0.02)
    }

    private var carried: Bool {
        sample?.pluggedIn == false || (sample?.flow.fromBattery ?? 0) > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            if sample == nil && measured {
                Label("暂无功率读数", systemImage: "bolt.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            } else {
                headline
                sparkline
                sources
            }
        }
        .padding(11)
        .harborMenuCard()
        .accessibilityIdentifier("menu-power-detail")
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("整机功耗")
                .harborFont(10, weight: .semibold)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer(minLength: 0)
            Text(verbatim: stateText)
                .harborFont(8.5, weight: .medium)
                .foregroundStyle(carried ? supplementTint : Color.secondary.opacity(0.7))
                .lineLimit(1)
        }
    }

    private var stateText: String {
        guard let sample else { return "读取中" }
        if sample.pluggedIn == false { return "电池供电" }
        if sample.flow.isSupplementing { return "充电器 + 电池补电" }
        if sample.flow.toBattery > 0 { return "充电中" }
        return sample.isLive ? "适配器供电" : "系统采样"
    }

    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(verbatim: sample?.system?.formatted(.number.precision(.fractionLength(1))) ?? "—")
                .harborFont(27, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(animates ? HarborMotion.snappy : nil, value: sample?.system)
            Text("W")
                .harborFont(11, weight: .semibold, design: .rounded)
                .foregroundStyle(.secondary)
                .padding(.bottom, 1)
            Spacer(minLength: 0)
            if let range = recentRange {
                Text(verbatim: range)
                    .harborFont(9, weight: .medium, design: .rounded)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help("最近一分钟的最低与最高读数")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("整机功耗")
        .accessibilityValue((sample?.system.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "未知") + " 瓦")
    }

    private var recentRange: String? {
        let values = trace.points.map(\.watts)
        guard let low = values.min(), let high = values.max(), values.count > 1 else { return nil }
        return "\(low.rounded().formatted())–\(high.rounded().formatted()) W"
    }

    /// 0 W to a padded ceiling: absolute height reads as magnitude, which a
    /// min-max normalised curve cannot show for power.
    private var sparkline: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let values = trace.points
            let ceiling = max(5, (values.map(\.watts).max() ?? 0) * 1.18)
            let stroke = carried && sample?.pluggedIn == false ? supplementTint : tint

            ZStack(alignment: .bottomLeading) {
                if values.count > 1 {
                    let span = max(8, min(HarborPowerTrace.window,
                                          values.last!.date.timeIntervalSince(values.first!.date)))
                    let path = Self.path(values: values, width: width, height: height,
                                        ceiling: ceiling, window: span)
                    path
                        .fill(
                            LinearGradient(
                                colors: [stroke.opacity(colorScheme == .dark ? 0.22 : 0.16),
                                         stroke.opacity(0.02)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                    path
                        .stroke(stroke.opacity(0.85), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    if let last = values.last {
                        Circle()
                            .fill(stroke)
                            .frame(width: 4, height: 4)
                            .offset(x: width - 2,
                                    y: -max(0, CGFloat(last.watts / ceiling) * height) - 2)
                    }
                } else {
                    Capsule()
                        .fill(.primary.opacity(0.06))
                        .frame(height: 1)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
            }
        }
        .frame(height: 34)
        .accessibilityHidden(true)
    }

    private static func path(values: [HarborPowerTrace.Point], width: CGFloat, height: CGFloat,
                             ceiling: Double, window: TimeInterval) -> Path {
        var path = Path()
        guard let last = values.last else { return path }
        for (index, point) in values.enumerated() {
            let age = last.date.timeIntervalSince(point.date)
            let x = width * (1 - CGFloat(min(window, max(0, age)) / window))
            let y = height - CGFloat(min(1, max(0, point.watts / ceiling))) * height
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }

    /// Where the watts come from, as legend dots. The old diagram encoded the
    /// same two numbers as a curve between badges and needed 101 pt to do it.
    private var sources: some View {
        HStack(spacing: 12) {
            source(.charger, tint: tint,
                   title: sample?.pluggedIn == false ? "未接电" : "充电器",
                   watts: sample?.adapter, active: (sample?.flow.fromAdapter ?? 0) > 0)
            source(.battery, tint: carried ? supplementTint : tint,
                   title: batteryTitle,
                   watts: sample?.battery.map(abs),
                   active: (sample?.flow.toBattery ?? 0) > 0 || (sample?.flow.fromBattery ?? 0) > 0)
            Spacer(minLength: 0)
        }
    }

    private enum SourceKind { case charger, battery }

    private var batteryTitle: String {
        guard let sample else { return "电池" }
        if sample.flow.toBattery > 0 { return "电池充电" }
        if sample.pluggedIn == false { return "电池供电" }
        if sample.flow.fromBattery > 0 { return "电池补电" }
        return "电池待机"
    }

    private func source(_ kind: SourceKind, tint: Color, title: String,
                        watts: Double?, active: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? tint : Color.primary.opacity(0.18))
                .frame(width: 5, height: 5)
            Text(verbatim: title)
                .harborFont(9, weight: .medium)
                .foregroundStyle(.secondary)
            Text(verbatim: (watts?.formatted(.number.precision(.fractionLength(1))) ?? "—") + " W")
                .harborFont(9, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(active ? .primary : .tertiary)
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Composition

/// Where the watts go: a ring for the current split, then the same split drawn
/// as one stacked column per second over the last minute.
///
/// Only `GPU Energy` still counts on macOS 27 (see `HarborGPURail`); the CPU,
/// DRAM and ANE channels now need a private entitlement, so four named segments
/// would be four invented numbers. Geometry borrows Tremor's DonutChart
/// (inner radius 75 % of outer, label centred, no animation) and its stacked
/// column rhythm, and Stats' legend dots.
struct HarborPowerBreakdown: View {
    let total: Double?

    @ObservedObject private var rail = HarborGPURail.shared
    @ObservedObject private var trace = HarborPowerTrace.shared
    @Environment(\.colorScheme) private var colorScheme

    private var gpuTint: Color {
        HarborMetricTint.gpu
    }

    private var restTint: Color {
        colorScheme == .dark ? Color(red: 0.42, green: 0.86, blue: 0.80).opacity(0.62)
            : Color(red: 0.10, green: 0.48, blue: 0.45).opacity(0.45)
    }

    private var split: (gpu: Double, rest: Double, share: Double)? {
        guard let total, total > 0.3 else { return nil }
        let gpu = min(total, max(0, rail.watts ?? 0))
        let rest = max(0, total - gpu)
        guard gpu + rest > 0 else { return nil }
        return (gpu, rest, gpu / (gpu + rest))
    }

    var body: some View {
        if let split {
            VStack(alignment: .leading, spacing: 9) {
                header
                HStack(alignment: .center, spacing: 13) {
                    ring(split)
                    VStack(alignment: .leading, spacing: 8) {
                        legendRow(gpuTint, "GPU", split.gpu, share: split.share,
                                  help: "GPU 驱动上报的能量计数")
                        legendRow(restTint, "其余部件", split.rest, share: 1 - split.share,
                                  help: "CPU、屏幕、内存与 IO 的合计，等于整机功耗减去 GPU 实测")
                    }
                }
                columns
            }
            .padding(11)
            .harborMenuCard()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("功率构成，GPU \(split.gpu.formatted(.number.precision(.fractionLength(1)))) 瓦，其余 \(split.rest.formatted(.number.precision(.fractionLength(1)))) 瓦")
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("功率分布")
                .harborFont(10, weight: .semibold)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer(minLength: 0)
            Text("GPU 实测")
                .harborFont(8.5, weight: .medium)
                .foregroundStyle(.tertiary)
                .help("CPU、内存等部件的能量计数自 macOS 27 起需要私有授权，只能作为总功耗的余量给出")
        }
    }

    /// Tremor's donut proportions: ring thickness at a quarter of the radius,
    /// start at twelve o'clock, value formatter in the hole.
    private func ring(_ split: (gpu: Double, rest: Double, share: Double)) -> some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.09), lineWidth: 9)
            Group {
                Circle()
                    .trim(from: 0, to: CGFloat(split.share) - 0.004)
                    .stroke(gpuTint, lineWidth: 9)
                Circle()
                    .trim(from: CGFloat(split.share) + 0.004, to: 1)
                    .stroke(restTint, lineWidth: 9)
            }
            .rotationEffect(.degrees(-90))

            VStack(spacing: 0) {
                Text(verbatim: (split.gpu + split.rest)
                    .formatted(.number.precision(.fractionLength(1))))
                    .harborFont(13, weight: .semibold, design: .rounded)
                    .monospacedDigit()
                Text("W")
                    .harborFont(7.5, weight: .semibold, design: .rounded)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 74, height: 74)
        .animation(HarborMotion.smooth, value: split.gpu)
        .accessibilityHidden(true)
    }

    private func legendRow(_ tint: Color, _ title: String, _ watts: Double,
                           share: Double, help: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(verbatim: title)
                .harborFont(9.5, weight: .medium)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(verbatim: watts.formatted(.number.precision(.fractionLength(1))))
                .harborFont(13, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(.primary.opacity(0.82))
            Text(verbatim: "W")
                .harborFont(8.5, weight: .semibold, design: .rounded)
                .foregroundStyle(.secondary)
            Text(verbatim: Int((share * 100).rounded()).formatted() + "%")
                .harborFont(8.5, weight: .medium, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 26, alignment: .trailing)
        }
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .help(help)
    }

    /// One stacked column per second: GPU at the base, the remainder above, on a
    /// 0 W baseline so height stays proportional to watts.
    private var columns: some View {
        let points = Array(trace.points.suffix(60))
        return VStack(alignment: .leading, spacing: 4) {
            Text(points.isEmpty ? "采样中" : "近一分钟")
                .harborFont(8, weight: .medium)
                .foregroundStyle(.tertiary)
            GeometryReader { geometry in
                let ceiling = max(5, (points.map(\.watts).max() ?? 0) * 1.12)
                let gap: CGFloat = 1.4
                let count = max(1, points.count)
                let width = max(1, (geometry.size.width - gap * CGFloat(count - 1)) / CGFloat(count))
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(points) { point in
                        let height = CGFloat(min(1, point.watts / ceiling)) * geometry.size.height
                        let gpuShare = point.watts > 0 ? min(1, max(0, (point.gpu ?? 0) / point.watts)) : 0
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(restTint.opacity(0.55))
                                .frame(height: max(1, height))
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(gpuTint)
                                .frame(height: max(0.6, height * CGFloat(gpuShare)))
                        }
                        .frame(width: width, height: geometry.size.height, alignment: .bottom)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 26)
        }
    }
}
