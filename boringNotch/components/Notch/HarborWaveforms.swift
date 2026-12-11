import AppKit
import SwiftUI

// MARK: - Metric model

/// The four readings that get their own wave. Kept separate from the ring view
/// so the menu bar, the popover and the settings preview all draw the same
/// series with the same domain.
enum HarborWaveMetric: String, CaseIterable, Identifiable, Sendable {
    case cpu, gpu, memory, temperature, system, battery

    static let key = "harborMenuWaveMetric"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "内存"
        case .temperature: "温度"
        case .system: "整机"
        case .battery: "电池"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "square.stack.3d.up"
        case .memory: "memorychip"
        case .temperature: "thermometer.medium"
        case .system: "laptopcomputer"
        case .battery: "battery.100"
        }
    }

    var unit: String {
        switch self {
        case .cpu, .gpu: "%"
        case .memory: "G"
        case .temperature: "°C"
        case .system, .battery: " W"
        }
    }

    /// Fixed vertical domain per metric: a wave that rescaled itself to its own
    /// min/max would look identical at idle and at load.
    var domain: ClosedRange<Double> {
        switch self {
        case .cpu, .gpu: 0...100
        case .memory: 0...1
        case .temperature: 20...110
        case .system: 0...300
        case .battery: -300...300
        }
    }

    func value(in sample: HarborHardwareSample) -> Double? {
        switch self {
        case .cpu: sample.cpu.map { $0 * 100 }
        case .gpu: sample.gpu.map { $0 * 100 }
        case .memory: sample.memoryTotal > 0 ? sample.memoryFraction : nil
        case .temperature: sample.hottestTemperature
        case .system, .battery: nil
        }
    }

    func text(_ value: Double?, totalMemory: Double = 0) -> String {
        guard let value else { return "—" }
        switch self {
        case .cpu, .gpu: return value.rounded().formatted()
        case .memory: return (value * totalMemory / 1_073_741_824)
                .formatted(.number.precision(.fractionLength(value * totalMemory < 10_737_418_240 ? 1 : 0)))
        case .temperature: return value.rounded().formatted()
        case .system: return value.formatted(.number.precision(.fractionLength(1)))
        case .battery: return value.formatted(.number.sign(strategy: .always(includingZero: false))
            .precision(.fractionLength(1)))
        }
    }

    var isPower: Bool { self == .system || self == .battery }

    private static let temperatureTint = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbRed: isDark ? 0.98 : 0.84, green: isDark ? 0.66 : 0.45,
                       blue: isDark ? 0.30 : 0.06, alpha: 1)
    })

    var tint: Color {
        switch self {
        case .cpu: HarborHardwareRings.cpuTint
        case .gpu: HarborHardwareRings.gpuTint
        case .memory: HarborHardwareRings.memoryTint
        case .system, .battery: .primary
        case .temperature: Self.temperatureTint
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
    private var lowPowerBackground = false

    private init() {}

    func activate() {
        consumers += 1
        lowPowerBackground = false
        idleTimer?.cancel()
        idleTimer = nil
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let isBg = self.lowPowerBackground
                let tickStart = ContinuousClock.now
                if isBg {
                    // 后台极低功耗模式：仅读取轻量 SMC/电池功率，每 3 秒一次，曲线连续不断层且几乎零 CPU 占用
                    let power = await MenuPowerTelemetry.shared.read()
                    guard !Task.isCancelled else { return }
                    self.append(nil, power: power)
                } else {
                    async let readingTask = HarborHardwareTelemetry.shared.sample()
                    async let powerTask = MenuPowerTelemetry.shared.read()
                    let (reading, power) = await (readingTask, powerTask)
                    guard !Task.isCancelled else { return }
                    self.append(reading, power: power)
                }
                let cadenceMs = isBg ? 3000 : 1500
                let elapsed = tickStart.duration(to: ContinuousClock.now)
                let remaining = Duration.milliseconds(cadenceMs) - elapsed
                let sleepFor = remaining > .milliseconds(120) ? remaining : .milliseconds(120)
                do { try await Task.sleep(for: sleepFor, tolerance: .milliseconds(isBg ? 400 : 150)) }
                catch { return }
            }
        }
    }

    func deactivate() {
        consumers = max(0, consumers - 1)
        guard consumers == 0 else { return }
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, self.consumers == 0 else { return }
            self.lowPowerBackground = true
        }
    }

    private func append(_ sample: HarborHardwareSample?, power: MenuPowerSample?) {
        latest = sample
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.window)
        for metric in HarborWaveMetric.allCases {
            let value = switch metric {
            case .system: power?.system
            case .battery: power?.battery
            default: sample.flatMap { metric.value(in: $0) }
            }
            var points = series[metric] ?? []
            if let value, value.isFinite {
                points.append(HarborWavePoint(date: now, value: value))
            }
            if let firstOutdated = points.firstIndex(where: { $0.date >= cutoff }) {
                if firstOutdated > 0 { points.removeFirst(firstOutdated) }
            } else {
                points.removeAll()
            }
            if !points.isEmpty || series[metric]?.isEmpty == false {
                series[metric] = points
            }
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
    var animatesEntrance = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var shown: [HarborWavePoint] = []
    @State private var tweenFromLookup: [Date: Double] = [:]
    @State private var tweenWindow: ClosedRange<Date>?
    @State private var progress: Double = 1
    @State private var revealProgress: CGFloat = 0
    @State private var hasTriggeredReveal = false
    @State private var ticker: Task<Void, Never>?

    private var hasDrawableData: Bool { points.count > 1 }

    var body: some View {
        let frame = currentFrame()
        HarborWaveCanvas(
            samples: frame.samples,
            window: frame.window,
            domain: domain,
            tint: tint,
            lineWidth: lineWidth,
            showsGrid: showsGrid,
            showsEndDot: showsEndDot,
            showsPeak: showsPeak,
            reduceTransparency: reduceTransparency,
            reveal: (reduceMotion || !animatesEntrance) ? 1 : revealProgress
        )
        .mask(
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: showsEdgeFade ? 0.12 : 0),
                .init(color: .black, location: 1)
            ], startPoint: .leading, endPoint: .trailing)
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            shown = points
            triggerRevealIfReady()
        }
        .onChange(of: hasDrawableData) { _, ready in
            if ready { triggerRevealIfReady() }
        }
        .onChange(of: points.last?.date) { _, _ in
            let from = shown.isEmpty ? points : shown
            shown = points
            tween(from: from)
        }
        .onDisappear {
            ticker?.cancel()
            ticker = nil
            tweenFromLookup.removeAll()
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

    /// The series actually drawn this frame: the target values, pulled back
    /// toward the previous ones by `progress`, over a window that slides in the
    /// same ratio so the whole curve travels left smoothly.
    private func currentFrame() -> (samples: [HarborWavePoint], window: ClosedRange<Date>) {
        let natural = HarborWaveGeometry.window(of: points)
        guard progress < 1, let oldWindow = tweenWindow else { return (points, natural) }
        let p = progress
        let samples = points.map { sample -> HarborWavePoint in
            let from = tweenFromLookup[sample.date] ?? sample.value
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
            tweenFromLookup.removeAll()
            return
        }
        // A first appearance has nothing to travel from.
        guard previous.count > 1, points.count > 1 else {
            progress = 1
            tweenWindow = nil
            tweenFromLookup.removeAll()
            return
        }
        var lookup = Dictionary<Date, Double>(minimumCapacity: previous.count)
        for sample in previous { lookup[sample.date] = sample.value }
        tweenFromLookup = lookup
        tweenWindow = HarborWaveGeometry.window(of: previous)
        progress = 0
        // 6 frames over 300ms keeps the scroll silky while cutting Canvas redraws in half.
        let steps = 6
        let frameMs = 300 / steps
        ticker = Task { @MainActor in
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(frameMs))
                if Task.isCancelled { return }
                let t = Double(step) / Double(steps)
                progress = 1 - pow(1 - t, 3)
            }
            tweenWindow = nil
            tweenFromLookup.removeAll()
            progress = 1
        }
    }
}

private struct HarborWaveCanvas: View, Animatable {
    let samples: [HarborWavePoint]
    let window: ClosedRange<Date>
    let domain: ClosedRange<Double>
    let tint: Color
    let lineWidth: CGFloat
    let showsGrid: Bool
    let showsEndDot: Bool
    let showsPeak: Bool
    let reduceTransparency: Bool
    var reveal: CGFloat

    var animatableData: CGFloat {
        get { reveal }
        set { reveal = newValue }
    }

    var body: some View {
        Canvas { context, size in
            guard size.width > 2, size.height > 2 else { return }
            drawGrid(in: &context, size: size)

            let p = max(0, min(1, reveal))
            guard p > 0.002 else { return }

            let rawCoordinates = HarborWaveGeometry.points(
                samples, domain: domain, in: size, window: window)
            guard rawCoordinates.count > 1 else { return }

            let coordinates: [CGPoint]
            if p < 0.999 {
                let baselineY = size.height - 2
                let riseT = min(1, p * 1.35)
                let riseEase = 1 - pow(1 - riseT, 3)
                let liftFactor = 0.68 + 0.32 * riseEase
                coordinates = rawCoordinates.map { pt in
                    CGPoint(x: pt.x, y: baselineY + (pt.y - baselineY) * liftFactor)
                }
            } else {
                coordinates = rawCoordinates
            }

            let fullCurve = HarborWaveGeometry.path(coordinates)
            let drawCurve = p < 0.999 ? fullCurve.trimmedPath(from: 0, to: p) : fullCurve

            // Peak marker: fades in smoothly once the stroke approaches the peak.
            if showsPeak,
               let peakIndex = samples.indices.max(by: {
                   samples[$0].value < samples[$1].value
               }),
               peakIndex < coordinates.count {
                let peakAlpha = Double(max(0, min(1, (p - 0.42) / 0.42)))
                if peakAlpha > 0.01 {
                    let marker = coordinates[peakIndex]

                    var level = Path()
                    level.move(to: CGPoint(x: 0, y: marker.y))
                    level.addLine(to: CGPoint(x: size.width, y: marker.y))
                    context.stroke(level, with: .color(tint.opacity(0.16 * peakAlpha)),
                                   style: StrokeStyle(lineWidth: 0.6, dash: [1.5, 3]))

                    var riser = Path()
                    riser.move(to: CGPoint(x: marker.x, y: 0))
                    riser.addLine(to: CGPoint(x: marker.x, y: size.height))
                    context.stroke(riser, with: .color(tint.opacity(0.12 * peakAlpha)),
                                   style: StrokeStyle(lineWidth: 0.6, dash: [1.5, 3]))

                    context.fill(Path(ellipseIn: CGRect(x: marker.x - 2.7, y: marker.y - 2.7,
                                                       width: 5.4, height: 5.4)),
                                 with: .color(tint.opacity(0.18 * peakAlpha)))
                    context.fill(Path(ellipseIn: CGRect(x: marker.x - 1.3, y: marker.y - 1.3,
                                                       width: 2.6, height: 2.6)),
                                 with: .color(tint.opacity(0.92 * peakAlpha)))
                }
            }

            let top = coordinates.map(\.y).min() ?? 0
            let firstPt = coordinates.first!
            let lastPt = coordinates.last!
            var area = fullCurve
            area.addLine(to: CGPoint(x: lastPt.x, y: size.height))
            area.addLine(to: CGPoint(x: firstPt.x, y: size.height))
            area.closeSubpath()

            let strokeOpacity = Double(min(1, p * 2.4))
            let areaShading = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [
                    .init(color: tint.opacity(0.30 * strokeOpacity), location: 0),
                    .init(color: tint.opacity(0.10 * strokeOpacity), location: 0.55),
                    .init(color: tint.opacity(0), location: 1)
                ]),
                startPoint: CGPoint(x: 0, y: top),
                endPoint: CGPoint(x: 0, y: size.height))

            if p < 0.999 {
                context.drawLayer { layer in
                    layer.fill(area, with: areaShading)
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
                context.fill(area, with: areaShading)
            }

            if !reduceTransparency {
                context.stroke(drawCurve, with: .color(tint.opacity(0.16 * strokeOpacity)),
                               style: StrokeStyle(lineWidth: lineWidth + 2.2,
                                                  lineCap: .round, lineJoin: .round))
            }
            context.stroke(drawCurve, with: .color(tint.opacity(strokeOpacity)),
                           style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

            if p > 0.02 && p < 0.99, let tip = drawCurve.currentPoint {
                let tipFade = Double(min(1, (1 - p) * 5.0) * min(1, p * 4.0))
                context.fill(Path(ellipseIn: CGRect(x: tip.x - 3.6, y: tip.y - 3.6, width: 7.2, height: 7.2)),
                             with: .color(tint.opacity(0.22 * tipFade)))
                context.fill(Path(ellipseIn: CGRect(x: tip.x - 1.6, y: tip.y - 1.6, width: 3.2, height: 3.2)),
                             with: .color(tint.opacity(0.92 * tipFade)))
            }

            if showsEndDot {
                let dotProgress = max(0, min(1, (p - 0.72) / 0.28))
                if dotProgress > 0.01 {
                    let scale = 0.4 + 0.6 * dotProgress
                    let outerR = 3.2 * scale
                    let innerR = 1.5 * scale
                    context.fill(Path(ellipseIn: CGRect(x: lastPt.x - outerR, y: lastPt.y - outerR, width: outerR * 2, height: outerR * 2)),
                                 with: .color(tint.opacity(0.16 * Double(dotProgress))))
                    context.fill(Path(ellipseIn: CGRect(x: lastPt.x - innerR, y: lastPt.y - innerR, width: innerR * 2, height: innerR * 2)),
                                 with: .color(tint.opacity(Double(dotProgress))))
                }
            }
        }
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
        case .system, .battery: 5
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
