import SwiftUI

/// Four readings, one line each: current value, a two-minute band, and
/// min / avg / max — the shape Status Trio's hardware panel uses, because a
/// single instantaneous number cannot say whether 42% is a spike or the norm.
///
/// Deliberately no charts here: the popover already carries four Canvas waves
/// and re-rasterising them every time a digit changed was costing more CPU than
/// the rest of the menu combined. A 1 pt band and three numbers say the same
/// thing for a fraction of the cost.
struct HarborMonitorRows: View {
    @ObservedObject private var history = HarborWaveHistory.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Temperature is dropped when the machine exposes no die sensor, so the
    /// card never shows a permanent dash where a number should be.
    private var metrics: [HarborWaveMetric] {
        HarborWaveMetric.allCases.filter { metric in
            guard metric == .temperature else { return true }
            return history.latest?.hottestTemperature != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text("系统监测").harborFont(9.5, weight: .semibold)
                Spacer()
                Text("最小 · 平均 · 最大")
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.tertiary)
            }
            .padding(.bottom, 4)

            ForEach(Array(metrics.enumerated()), id: \.element) { index, metric in
                if index > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.05))
                        .frame(height: 1)
                        .padding(.leading, 15)
                }
                row(metric)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(.primary.opacity(0.055), lineWidth: 1))
        .onAppear { history.activate() }
        .onDisappear { history.deactivate() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统监测")
    }

    private func row(_ metric: HarborWaveMetric) -> some View {
        let values = (history.series[metric] ?? []).map(\.value).filter(\.isFinite)
        let total = history.latest?.memoryTotal ?? 0
        let current = values.last
        let stats = Self.stats(values)
        let domain = metric.domain
        let fraction = current.map { value in
            let span = domain.upperBound - domain.lowerBound
            guard span > 0 else { return 0 }
            return min(1, max(0, (value - domain.lowerBound) / span))
        } ?? 0

        return HStack(spacing: 6) {
            HarborIcon(systemName: metric.symbol)
                .harborFont(9.5, weight: .medium)
                .foregroundStyle(metric.tint)
                .frame(width: 11)
                .accessibilityHidden(true)
            Text(metric.title)
                .harborFont(9.5, weight: .medium)
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)

            Text(metric.text(current, totalMemory: total) + metric.unit)
                .harborFont(11, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .frame(width: 44, alignment: .trailing)
                .contentTransition(reduceMotion ? .identity : .numericText())

            band(fraction: fraction, tint: metric.tint)
                .frame(height: 3)

            Text(statLine(stats, metric: metric, total: total))
                .harborFont(8, weight: .medium)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .frame(width: 78, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue(metric.text(current, totalMemory: total))
    }

    /// Track plus fill: the fill length is the current reading, the dim tick is
    /// the average, so a dip against habit is visible without reading numbers.
    private func band(fraction: Double, tint: Color) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.07))
                Capsule()
                    .fill(tint.opacity(0.55))
                    .frame(width: max(1, width * fraction))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : HarborMotion.quick, value: fraction)
        .accessibilityHidden(true)
    }

    private func statLine(_ stats: (min: Double, avg: Double, max: Double)?,
                          metric: HarborWaveMetric, total: Double) -> String {
        guard let stats else { return "—" }
        if metric == .memory, let percent = history.latest?.pressurePercent {
            return "压力 \(percent)%"
        }
        let unit = metric.unit
        func value(_ raw: Double) -> String { metric.text(raw, totalMemory: total) + unit }
        return "\(value(stats.min)) · \(value(stats.avg)) · \(value(stats.max))"
    }

    private static func stats(_ values: [Double]) -> (min: Double, avg: Double, max: Double)? {
        guard let first = values.first else { return nil }
        var low = first
        var high = first
        var sum = 0.0
        for value in values {
            low = Swift.min(low, value)
            high = Swift.max(high, value)
            sum += value
        }
        return (low, sum / Double(values.count), high)
    }
}
