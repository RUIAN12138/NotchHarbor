import AppKit
import SwiftUI

// MARK: - Metric model

/// The four readings that get their own wave. Kept separate from the ring view
/// so the menu bar, the popover and the settings preview all draw the same
/// series with the same domain.
enum HarborWaveMetric: String, CaseIterable, Identifiable, Sendable {
    case cpu, gpu, memory, temperature

    static let key = "harborMenuWaveMetric"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "内存"
        case .temperature: "温度"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "square.stack.3d.up"
        case .memory: "memorychip"
        case .temperature: "thermometer.medium"
        }
    }

    var unit: String {
        switch self {
        case .cpu, .gpu: "%"
        case .memory: "G"
        case .temperature: "°"
        }
    }

    /// Fixed vertical domain per metric: a wave that rescaled itself to its own
    /// min/max would look identical at idle and at load.
    var domain: ClosedRange<Double> {
        switch self {
        case .cpu, .gpu: 0...100
        case .memory: 0...1
        case .temperature: 30...95
        }
    }

    func value(in sample: HarborHardwareSample) -> Double? {
        switch self {
        case .cpu: sample.cpu.map { $0 * 100 }
        case .gpu: sample.gpu.map { $0 * 100 }
        case .memory: sample.memoryTotal > 0 ? sample.memoryFraction : nil
        case .temperature: sample.cpuTemperature
        }
    }

    func text(_ value: Double?, totalMemory: Double = 0) -> String {
        guard let value else { return "—" }
        switch self {
        case .cpu, .gpu: return value.rounded().formatted()
        case .memory: return (value * totalMemory / 1_073_741_824)
                .formatted(.number.precision(.fractionLength(value * totalMemory < 10_737_418_240 ? 1 : 0)))
        case .temperature: return value.rounded().formatted()
        }
    }

    var tint: Color {
        switch self {
        case .cpu: HarborHardwareRings.cpuTint
        case .gpu: HarborHardwareRings.gpuTint
        case .memory: HarborHardwareRings.memoryTint
        case .temperature: Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(srgbRed: isDark ? 0.98 : 0.84, green: isDark ? 0.66 : 0.45,
                           blue: isDark ? 0.30 : 0.06, alpha: 1)
        })
        }
    }
}

struct HarborWavePoint: Identifiable, Sendable {
    let date: Date
    let value: Double
    var id: Date { date }
}

// MARK: - History

/// Samples all four metrics on one cadence and keeps a sliding window. Nothing
/// runs unless a wave is on screen (popover) or on the menu bar.
@MainActor
final class HarborWaveHistory: ObservableObject {
    static let shared = HarborWaveHistory()
    static let window: TimeInterval = 120

    @Published private(set) var series: [HarborWaveMetric: [HarborWavePoint]] = [:]
    @Published private(set) var latest: HarborHardwareSample?

    private var task: Task<Void, Never>?
    private var idleTimer: Task<Void, Never>?
    private var consumers = 0

    private init() {}

    func activate() {
        consumers += 1
        idleTimer?.cancel()
        idleTimer = nil
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let reading = await HarborHardwareTelemetry.shared.sample()
                guard !Task.isCancelled, let self else { return }
                if let reading { self.append(reading) }
                do { try await Task.sleep(for: .milliseconds(1000)) }
                catch { return }
            }
        }
    }

    func deactivate() {
        consumers = max(0, consumers - 1)
        guard consumers == 0 else { return }
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.task?.cancel()
            self?.task = nil
        }
    }

    private func append(_ sample: HarborHardwareSample) {
        latest = sample
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.window)
        for metric in HarborWaveMetric.allCases {
            guard let value = metric.value(in: sample), value.isFinite else { continue }
            var points = series[metric] ?? []
            points.append(HarborWavePoint(date: now, value: value))
            if let firstOutdated = points.firstIndex(where: { $0.date >= cutoff }) {
                if firstOutdated > 0 { points.removeFirst(firstOutdated) }
            } else {
                points.removeAll()
            }
            series[metric] = points
        }
    }
}

// MARK: - Geometry

/// Shared path maths so the SwiftUI canvas and the menu bar image agree pixel
/// for pixel: one point per sample, Catmull-Rom smoothed, flat at the edges.
enum HarborWaveGeometry {
    /// The time span a series covers, widened to at least one second so a
    /// single sample still has somewhere to sit.
    static func window(of samples: [HarborWavePoint]) -> ClosedRange<Date> {
        guard let first = samples.first?.date, let last = samples.last?.date else {
            let now = Date()
            return now.addingTimeInterval(-1)...now
        }
        return first...max(last, first.addingTimeInterval(1))
    }

    static func points(_ samples: [HarborWavePoint], domain: ClosedRange<Double>,
                       in size: CGSize, window: ClosedRange<Date>? = nil,
                       inset: CGFloat = 1.5) -> [CGPoint] {
        guard samples.count > 1, size.width > 1, size.height > 2 else { return [] }
        let lower = domain.lowerBound
        let span = max(0.0001, domain.upperBound - lower)
        let drawable = max(1, size.height - inset * 2)
        let span_ = window ?? self.window(of: samples)
        let duration = max(1, span_.upperBound.timeIntervalSince(span_.lowerBound))
        // Leave room for the live dot at the right edge.
        let usable = max(1, size.width - inset * 2)
        return samples.map { sample in
            let x = inset + CGFloat(sample.date.timeIntervalSince(span_.lowerBound) / duration) * usable
            let level = min(1, max(0, (sample.value - lower) / span))
            return CGPoint(x: x, y: inset + (1 - level) * drawable)
        }
    }

    /// Catmull-Rom through every sample. Sampling is 1 s, so at 34 pt wide the
    /// points are sub-pixel apart and the curve stays soft without looking
    /// artificial.
    static func path(_ points: [CGPoint], tension: CGFloat = 0.42) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            for point in points.dropFirst() { path.addLine(to: point) }
            return path
        }
        for index in 0..<(points.count - 1) {
            let p0 = points[max(0, index - 1)]
            let p1 = points[index]
            let p2 = points[index + 1]
            let p3 = points[min(points.count - 1, index + 2)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) * tension / 3,
                             y: p1.y + (p2.y - p0.y) * tension / 3)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) * tension / 3,
                             y: p2.y - (p3.y - p1.y) * tension / 3)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        return path
    }

    /// A 16 pt tall icon cannot show 0–100 % honestly: 30 % of load would be a
    /// 3 pt ripple. The menu bar therefore ranges over the visible window, with
    /// a floor so an idle machine still shows a readable baseline.
    static func adaptiveDomain(_ samples: [HarborWavePoint], base: ClosedRange<Double>,
                               minimumSpan: Double) -> ClosedRange<Double> {
        guard let low = samples.map(\.value).min(), let high = samples.map(\.value).max() else {
            let middle = base.lowerBound + (base.upperBound - base.lowerBound) * 0.3
            return max(base.lowerBound, middle - minimumSpan / 2)...min(base.upperBound, middle + minimumSpan / 2)
        }
        let span = max(minimumSpan, high - low)
        let middle = (low + high) / 2
        var lower = middle - span * 0.65
        var upper = middle + span * 0.65
        if upper - lower < minimumSpan {
            lower = middle - minimumSpan / 2
            upper = middle + minimumSpan / 2
        }
        lower = max(base.lowerBound, lower)
        upper = min(base.upperBound, upper)
        return lower...max(lower + 0.5, upper)
    }

    /// Peak and mean of the visible window. The peak is what makes a wave
    /// readable at 22 pt tall: a line alone says "up and down", not "how high".
    static func stats(_ samples: [HarborWavePoint]) -> (peak: Double?, average: Double?) {
        let values = samples.map(\.value).filter { $0.isFinite }
        guard !values.isEmpty else { return (nil, nil) }
        return (values.max(), values.reduce(0, +) / Double(values.count))
    }

    /// Where a value sits vertically, using the same inset maths as `points`,
    /// so an overlaid marker lands exactly on the curve.
    static func y(for value: Double, domain: ClosedRange<Double>, in size: CGSize,
                  inset: CGFloat = 1.5) -> CGFloat? {
        guard size.height > 2 else { return nil }
        let span = max(0.0001, domain.upperBound - domain.lowerBound)
        let drawable = max(1, size.height - inset * 2)
        let level = min(1, max(0, (value - domain.lowerBound) / span))
        return inset + (1 - CGFloat(level)) * drawable
    }

    static func bezierPath(_ points: [CGPoint], tension: CGFloat = 0.42) -> NSBezierPath {
        let bezier = NSBezierPath()
        guard let first = points.first else { return bezier }
        bezier.move(to: first)
        guard points.count > 2 else {
            for point in points.dropFirst() { bezier.line(to: point) }
            return bezier
        }
        for index in 0..<(points.count - 1) {
            let p0 = points[max(0, index - 1)]
            let p1 = points[index]
            let p2 = points[index + 1]
            let p3 = points[min(points.count - 1, index + 2)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) * tension / 3,
                             y: p1.y + (p2.y - p0.y) * tension / 3)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) * tension / 3,
                             y: p2.y - (p3.y - p1.y) * tension / 3)
            bezier.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
        }
        return bezier
    }
}

// MARK: - Chart

/// A dense area wave drawn the way iOS charts read: quarter grid for scale, a
/// gradient that dies out at the baseline, a crisp line, the window peak
/// marked, and the oldest end fading instead of being cut by a hard edge.
///
/// New samples do not pop in. Each tick the whole curve is re-tweened from the
/// previous series — values interpolate, and the window's start edge slides —
/// so the wave reads as one continuous scroll. That single detail is what
/// separates a live chart from a screenshot that changes once a second.
struct HarborWaveChart: View {

    let points: [HarborWavePoint]
    let domain: ClosedRange<Double>
    let tint: Color
    var lineWidth: CGFloat = 1.4
    var showsGrid = true
    var showsEndDot = true
    var showsPeak = false
    var showsEdgeFade = true
    var animates = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var shown: [HarborWavePoint] = []
    @State private var tweenFrom: [HarborWavePoint] = []
    @State private var tweenWindow: ClosedRange<Date>?
    @State private var progress: Double = 1
    @State private var ticker: Task<Void, Never>?

    var body: some View {
        Canvas { context, size in
            guard size.width > 2, size.height > 2 else { return }
            drawGrid(in: &context, size: size)
            let frame = currentFrame()
            let coordinates = HarborWaveGeometry.points(
                frame.samples, domain: domain, in: size, window: frame.window)
            guard coordinates.count > 1 else { return }
            let curve = HarborWaveGeometry.path(coordinates)

            // Peak marker: the highest sample of the window, its time written
            // next to the dot so a spike can be matched to what happened then.
            if showsPeak,
               let peakIndex = frame.samples.indices.max(by: {
                   frame.samples[$0].value < frame.samples[$1].value
               }),
               peakIndex < coordinates.count {
                let marker = coordinates[peakIndex]

                var level = Path()
                level.move(to: CGPoint(x: 0, y: marker.y))
                level.addLine(to: CGPoint(x: size.width, y: marker.y))
                context.stroke(level, with: .color(tint.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 0.6, dash: [1.5, 3]))

                var riser = Path()
                riser.move(to: CGPoint(x: marker.x, y: 0))
                riser.addLine(to: CGPoint(x: marker.x, y: size.height))
                context.stroke(riser, with: .color(tint.opacity(0.12)),
                               style: StrokeStyle(lineWidth: 0.6, dash: [1.5, 3]))

                context.fill(Path(ellipseIn: CGRect(x: marker.x - 2.7, y: marker.y - 2.7,
                                                   width: 5.4, height: 5.4)),
                             with: .color(tint.opacity(0.18)))
                context.fill(Path(ellipseIn: CGRect(x: marker.x - 1.3, y: marker.y - 1.3,
                                                   width: 2.6, height: 2.6)),
                             with: .color(tint.opacity(0.92)))

            }

            let top = coordinates.map(\.y).min() ?? 0
            var area = curve
            if let last = coordinates.last, let first = coordinates.first {
                area.addLine(to: CGPoint(x: last.x, y: size.height))
                area.addLine(to: CGPoint(x: first.x, y: size.height))
                area.closeSubpath()
            }
            // Anchored to the curve's own top rather than the frame's: a low
            // reading then has a short fill instead of a room-tall colour block.
            context.fill(area, with: .linearGradient(
                Gradient(stops: [
                    .init(color: tint.opacity(0.30), location: 0),
                    .init(color: tint.opacity(0.10), location: 0.55),
                    .init(color: tint.opacity(0), location: 1)
                ]),
                startPoint: CGPoint(x: 0, y: top),
                endPoint: CGPoint(x: 0, y: size.height)))
            if !reduceTransparency {
                // A wide, faint pass under the crisp stroke: the line sits on
                // the glass instead of floating above it.
                context.stroke(curve, with: .color(tint.opacity(0.16)),
                               style: StrokeStyle(lineWidth: lineWidth + 2.2,
                                                  lineCap: .round, lineJoin: .round))
            }
            context.stroke(curve, with: .color(tint),
                           style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

            if showsEndDot, let last = coordinates.last {
                context.fill(Path(ellipseIn: CGRect(x: last.x - 3.2, y: last.y - 3.2, width: 6.4, height: 6.4)),
                             with: .color(tint.opacity(0.16)))
                context.fill(Path(ellipseIn: CGRect(x: last.x - 1.5, y: last.y - 1.5, width: 3, height: 3)),
                             with: .color(tint))
            }
        }
        .mask(
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: showsEdgeFade ? 0.12 : 0),
                .init(color: .black, location: 1)
            ], startPoint: .leading, endPoint: .trailing)
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { shown = points }
        .onChange(of: points.last?.date) { _, _ in
            let from = shown.isEmpty ? points : shown
            shown = points
            tween(from: from)
        }
        .onDisappear { ticker?.cancel() }
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        guard showsGrid else { return }
        for step in 1...3 {
            let y = size.height * CGFloat(step) / 4
            var line = Path()
            line.move(to: CGPoint(x: 0, y: y))
            line.addLine(to: CGPoint(x: size.width, y: y))
            let middle = step == 2
            context.stroke(line,
                           with: .color(.primary.opacity(middle ? 0.07 : 0.042)),
                           style: StrokeStyle(lineWidth: 0.6, dash: middle ? [2, 3] : []))
        }
    }

    /// The series actually drawn this frame: the target values, pulled back
    /// toward the previous ones by `progress`, over a window that slides in the
    /// same ratio so the whole curve travels left smoothly.
    private func currentFrame() -> (samples: [HarborWavePoint], window: ClosedRange<Date>) {
        let natural = HarborWaveGeometry.window(of: points)
        guard progress < 1, let oldWindow = tweenWindow else { return (points, natural) }
        let p = progress
        var lookup: [Date: Double] = [:]
        for sample in tweenFrom { lookup[sample.date] = sample.value }
        let samples = points.map { sample -> HarborWavePoint in
            let from = lookup[sample.date] ?? sample.value
            return HarborWavePoint(date: sample.date, value: from + (sample.value - from) * p)
        }
        let start = oldWindow.lowerBound.addingTimeInterval(
            natural.lowerBound.timeIntervalSince(oldWindow.lowerBound) * p)
        let end = natural.upperBound
        return (samples, start...max(start.addingTimeInterval(1), end))
    }

    private func tween(from previous: [HarborWavePoint]) {
        ticker?.cancel()
        guard animates, !reduceMotion,
              previous.last?.date != points.last?.date || progress < 1 else {
            progress = 1
            tweenWindow = nil
            return
        }
        // A first appearance has nothing to travel from.
        guard previous.count > 1, points.count > 1 else {
            progress = 1
            tweenWindow = nil
            return
        }
        tweenFrom = previous
        tweenWindow = HarborWaveGeometry.window(of: previous)
        progress = 0
        // Twelve frames over a third of a second reads as a smooth scroll; the
        // step count itself is cheap, the panel redraw per frame is what costs.
        let steps = 12
        let frameMs = 320 / steps
        ticker = Task { @MainActor in
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(frameMs))
                if Task.isCancelled { return }
                let t = Double(step) / Double(steps)
                progress = 1 - pow(1 - t, 3)
            }
            tweenWindow = nil
            progress = 1
        }
    }
}

// MARK: - Popover block

/// Four rows: label, live value, wave. Lives under the ring row on the power
/// page and drives the same history the menu bar reads.
struct HarborWaveBlock: View {
    @ObservedObject private var history = HarborWaveHistory.shared
    @AppStorage(HarborMenuMetric.key) private var menuMetricRaw = HarborMenuMetric.quota.rawValue
    @AppStorage(HarborWaveMetric.key) private var pinnedRaw = HarborWaveMetric.cpu.rawValue
    @State private var hovered: HarborWaveMetric?

    /// Memory has its own card at the bottom of the page, so the block keeps
    /// the three waves that have nowhere else to live.
    private static let metrics: [HarborWaveMetric] = HarborWaveMetric.allCases.filter { $0 != .memory }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text("硬件波形").harborFont(9.5, weight: .semibold)
                Spacer()
                Text("近 2 分钟 · 点按上菜单栏")
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.bottom, 3)
            ForEach(Array(Self.metrics.enumerated()), id: \.element) { index, metric in
                if index > 0 {
                    Rectangle().fill(.primary.opacity(0.05))
                        .frame(height: 1)
                        .padding(.leading, 17)
                }
                row(metric)
            }
            HStack(spacing: 0) {
                Text("2 分钟前")
                Spacer()
                Text("现在")
            }
            .harborFont(7.5, weight: .medium)
            .foregroundStyle(.quaternary)
            .padding(.top, 2)
            .padding(.horizontal, 2)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(.primary.opacity(0.055), lineWidth: 1))
        .onAppear { history.activate() }
        .onDisappear { history.deactivate() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("硬件波形")
    }

    private func row(_ metric: HarborWaveMetric) -> some View {
        let raw = history.series[metric] ?? []
        let samples = smoothed(raw)
        let total = history.latest?.memoryTotal ?? 0
        let latest = raw.last?.value
        let isPinned = menuMetricRaw == HarborMenuMetric.wave.rawValue && pinnedRaw == metric.rawValue
        let domain = HarborWaveGeometry.adaptiveDomain(
            samples, base: metric.domain, minimumSpan: Self.previewSpan(metric))
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                HarborIcon(systemName: metric.symbol)
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(metric.tint)
                    .frame(width: 12)
                    .accessibilityHidden(true)
                Text(metric.title)
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(.secondary)
                if isPinned {
                    HarborIcon(systemName: "menubar.arrow.up.rectangle")
                        .harborFont(7.5, weight: .semibold)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                if let peak = HarborWaveGeometry.stats(samples).peak, !raw.isEmpty {
                    Text("峰 " + metric.text(peak, totalMemory: total) + metric.unit)
                        .harborFont(8, weight: .medium)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                Text(metric.text(latest, totalMemory: total))
                    .harborFont(10.5, weight: .semibold, design: .rounded)
                    .monospacedDigit()
                    .foregroundStyle(ink(metric, latest))
                Text(metric.unit)
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.secondary)
                    .frame(width: 7, alignment: .leading)
            }
            if raw.count > 1 {
                // Only the row under the pointer interpolates. A tween is a
                // panel-wide redraw per frame, so three idle rows doing it
                // cost ~9 points of CPU to animate a two-pixel step.
                HarborWaveChart(points: samples, domain: domain, tint: metric.tint,
                                showsPeak: true, animates: hovered == metric)
                    .frame(height: 26)
            } else {
                Text("等待传感器")
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.quaternary)
                    .frame(height: 26, alignment: .center)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 2)
        .background(.primary.opacity(hovered == metric ? 0.05 : 0),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside ? metric : (hovered == metric ? nil : hovered)
        }
        .onTapGesture { pin(metric) }
        .help("点按：把这条波形放到菜单栏")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(metric.title))
        .accessibilityValue(Text(metric.text(latest, totalMemory: total) + metric.unit))
        .accessibilityAddTraits(.isButton)
    }

    /// Tight floors for the popover: a 26 pt wave has to show the shape of a
    /// quiet window, not a flat line pinned to the top of a 0–100 % axis.
    private static func previewSpan(_ metric: HarborWaveMetric) -> Double {
        switch metric {
        case .cpu, .gpu: 6            // percentage points
        case .memory: 0.025           // 2.5 % of physical memory
        case .temperature: 2.5        // °C
        }
    }

    /// 点一下就把这条波形钉到菜单栏：这是这张卡片唯一有意义的操作，比再开
    /// 一层设置窗口快得多。
    private func pin(_ metric: HarborWaveMetric) {
        menuMetricRaw = HarborMenuMetric.wave.rawValue
        pinnedRaw = metric.rawValue
    }

    /// Three-sample moving average. GPU load flips between idle and a burst
    /// inside a single second, which drew a 1-second-wide comb; averaging
    /// neighbours keeps the shape but stops the line from reading as noise.
    private func smoothed(_ samples: [HarborWavePoint]) -> [HarborWavePoint] {
        guard samples.count > 2 else { return samples }
        var out = samples
        for index in 1..<(samples.count - 1) {
            let value = (samples[index - 1].value + samples[index].value + samples[index + 1].value) / 3
            out[index] = HarborWavePoint(date: samples[index].date, value: value)
        }
        return out
    }

    /// Above the comfort zone the number itself changes colour, the way iOS
    /// marks a reading that needs attention — the wave stays the metric's own
    /// tint so the four rows remain distinguishable at a glance.
    private func ink(_ metric: HarborWaveMetric, _ value: Double?) -> Color {
        guard let value else { return .secondary }
        switch metric {
        case .cpu, .gpu:
            if value >= 90 { return .red }
            if value >= 75 { return .orange }
        case .memory:
            if value >= 92 { return .orange }
        case .temperature:
            if value >= 85 { return .red }
            if value >= 72 { return .orange }
        }
        return .primary
    }
}

// MARK: - Menu bar image

/// Status-item form of the same wave: template image so it inherits the menu
/// bar's own colour, plus the end dot so the newest sample is readable.
enum HarborWaveMenuIcon {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        return cache
    }()

    static let size = NSSize(width: 38, height: 16)

    static func image(for metric: HarborWaveMetric, points: [HarborWavePoint]) -> NSImage {
        let key = cacheKey(metric: metric, points: points)
        if let cached = cache.object(forKey: key) { return cached }
        let domain = HarborWaveGeometry.adaptiveDomain(
            points, base: metric.domain, minimumSpan: minimumSpan(for: metric))
        let image = NSImage(size: size, flipped: false) { rect in
            let coordinates = HarborWaveGeometry.points(
                points, domain: domain,
                in: CGSize(width: rect.width - 3, height: rect.height - 4), inset: 2)
            guard coordinates.count > 1 else { return true }
            let path = HarborWaveGeometry.bezierPath(coordinates)
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.withAlphaComponent(0.85).setStroke()
            path.stroke()
            NSColor.black.withAlphaComponent(0.16).setFill()
            let area = path.copy() as! NSBezierPath
            area.line(to: NSPoint(x: coordinates[coordinates.count - 1].x, y: 0))
            area.line(to: NSPoint(x: coordinates[0].x, y: 0))
            area.close()
            area.fill()
            if let last = coordinates.last {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: last.x - 1.6, y: last.y - 1.6, width: 3.2, height: 3.2)).fill()
            }
            return true
        }
        image.isTemplate = true
        cache.setObject(image, forKey: key)
        return image
    }

    private static func minimumSpan(for metric: HarborWaveMetric) -> Double {
        switch metric {
        case .cpu, .gpu: 12          // percentage points
        case .memory: 0.04           // 4 % of physical memory
        case .temperature: 4         // °C
        }
    }

    /// Quantised so a 1 s tick that does not move the curve does not allocate a
    /// new image.
    private static func cacheKey(metric: HarborWaveMetric, points: [HarborWavePoint]) -> NSString {
        var key = "\(metric.rawValue):\(points.count)"
        for point in points.suffix(80) {
            key += String(format: ":%.1f", point.value)
        }
        return key as NSString
    }
}

// MARK: - Settings preview

/// Live preview of all four waves with the selected one highlighted, used by the
/// menu bar picker so the choice is made on the real thing.
struct HarborWavePreviewRow: View {
    @ObservedObject private var history = HarborWaveHistory.shared
    var selection: HarborWaveMetric

    var body: some View {
        HStack(spacing: 8) {
            ForEach(HarborWaveMetric.allCases) { metric in
                VStack(spacing: 4) {
                    HarborWaveChart(points: history.series[metric] ?? [],
                                    domain: metric.domain, tint: metric.tint,
                                    lineWidth: metric == selection ? 1.5 : 1.0,
                                    showsGrid: false, showsEndDot: metric == selection)
                        .frame(height: 26)
                    Text(metric.title)
                        .harborFont(9, weight: metric == selection ? .semibold : .regular)
                        .foregroundStyle(metric == selection ? .primary : .secondary)
                }
                .padding(5)
                .frame(maxWidth: .infinity)
                .background(.primary.opacity(metric == selection ? 0.055 : 0.02),
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.primary.opacity(metric == selection ? 0.09 : 0), lineWidth: 1))
            }
        }
        .onAppear { history.activate() }
        .onDisappear { history.deactivate() }
    }
}
