import AppKit
import IOKit
import SwiftUI

// MARK: - Sampling

/// One reading of the four hardware rings plus the auxiliary info bar.
struct HarborHardwareSample: Equatable, Sendable {
    var cpu: Double?
    var gpu: Double?
    var cpuPower: Double?
    var gpuPower: Double?
    var dramPower: Double?
    var anePower: Double?
    var displayPower: Double?
    var screenBrightness: Double?
    var memoryUsed: Double
    var memoryTotal: Double
    var pressure: MenuMemorySnapshot.Pressure
    var cpuTemperature: Double?
    var gpuTemperature: Double?
    var fanRPM: Double?
    var diskFree: Int64?
    var swapUsed: UInt64?

    var memoryFraction: Double {
        guard memoryTotal > 0 else { return 0 }
        return min(1, max(0, memoryUsed / memoryTotal))
    }

    var hottestTemperature: Double? {
        [cpuTemperature, gpuTemperature].compactMap { $0 }.max()
    }
}

/// Reads CPU load, GPU utilisation, memory, SMC temperatures and fan speed.
/// Every call is cheap (Mach counters, one IORegistry property, a few SMC
/// keys), but the sampler only runs while a view asks for it — see
/// `HarborHardwareMonitor`.
actor HarborHardwareTelemetry {
    static let shared = HarborHardwareTelemetry()

    private var previousTicks: host_cpu_load_info_data_t?
    private var gpuService: io_object_t = IO_OBJECT_NULL
    private var diskFree: Int64?
    private var diskReadAt: Date?

    deinit {
        if gpuService != IO_OBJECT_NULL { IOObjectRelease(gpuService) }
    }

    private var cachedSample: HarborHardwareSample?
    private var cachedSecond = -1
    private enum SampleWaitResult: Sendable {
        case reading(HarborHardwareSample?)
        case retry
        case cancelled
    }
    private struct SampleFlight {
        let id: UUID
        let second: Int
        var waiters: [UUID: CheckedContinuation<SampleWaitResult, Never>] = [:]
    }
    private var sampleFlight: SampleFlight?
    private var sensorsCachedAt: Date?
    private var sensorsCached: HardwareSensorPayload?

    /// Two independent consumers poll at 1 s and 1.2 s. Both land in the same
    /// wall-clock second most of the time, and serving them one reading per
    /// second means the second caller gets an identical sample — which the
    /// monitor's equality check turns into no publish at all, so the page is
    /// re-rendered once a second instead of twice.
    func sample() async -> HarborHardwareSample? {
        while !Task.isCancelled {
            let second = Int(Date().timeIntervalSince1970)
            if second == cachedSecond, let cachedSample { return cachedSample }
            if let flightID = sampleFlight?.id, let flightSecond = sampleFlight?.second {
                switch await waitForFlight(flightID) {
                case .reading(let reading):
                    guard !Task.isCancelled else { return nil }
                    if flightSecond == second { return reading }
                    // Later seconds re-check the clock/cache after the flight.
                case .retry:
                    break
                case .cancelled:
                    return nil
                }
                continue
            }

            // Establish the flight and do the first synchronous read on this
            // actor turn. Do not queue a Task using an earlier wall second.
            sampleFlight = SampleFlight(id: UUID(), second: second)
            let memory = MenuMemorySnapshot.read()
            let reading = await readSample(memory: memory)
            // The remaining sampler is nonthrowing and does not abort on
            // caller cancellation; every waiter receives the same reading.
            cachedSample = reading
            cachedSecond = second
            let waiters = sampleFlight?.waiters ?? [:]
            sampleFlight = nil
            for waiter in waiters.values {
                waiter.resume(returning: .reading(reading))
            }
            return reading
        }
        return nil
    }

    private func waitForFlight(_ flightID: UUID) async -> SampleWaitResult {
        let waiterID = UUID()
        let cancel = cancellationHandler(waiterID, flightID: flightID)
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                guard sampleFlight?.id == flightID else {
                    continuation.resume(returning: .retry)
                    return
                }
                sampleFlight?.waiters[waiterID] = continuation
            }
        }, onCancel: cancel, isolation: self)
    }

    // Cancellation handlers can run on a different executor. Create this
    // closure outside actor isolation and hop to remove only its own waiter.
    private nonisolated func cancellationHandler(_ waiterID: UUID, flightID: UUID) -> @Sendable () -> Void {
        { [weak self] in
            Task { await self?.cancelWaiter(waiterID, flightID: flightID) }
        }
    }

    private func cancelWaiter(_ waiterID: UUID, flightID: UUID) {
        guard sampleFlight?.id == flightID else { return }
        sampleFlight?.waiters.removeValue(forKey: waiterID)?.resume(returning: .cancelled)
    }

    private func readSample(memory: MenuMemorySnapshot?) async -> HarborHardwareSample? {
        let sensors = await sensorReading()
        return HarborHardwareSample(
            cpu: cpuLoad(),
            gpu: gpuUtilization(),
            cpuPower: sensors?.cpuPower,
            gpuPower: sensors?.gpuPower,
            dramPower: sensors?.dramPower,
            anePower: sensors?.anePower,
            displayPower: sensors?.displayPower,
            screenBrightness: sensors?.screenBrightness,
            memoryUsed: memory?.used ?? 0,
            memoryTotal: memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory),
            pressure: memory?.pressure ?? .unknown,
            cpuTemperature: sensors?.cpuTemperature,
            gpuTemperature: sensors?.gpuTemperature,
            fanRPM: sensors?.fanRPM,
            diskFree: freeDiskBytes(),
            swapUsed: swapUsedBytes())
    }

    // MARK: CPU

    /// Busy/total tick delta since the previous call, so the reading is
    /// independent of how often the sampler runs.
    private func cpuLoad() -> Double? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let last = previousTicks
        previousTicks = info
        guard let last else { return nil }
        let user = Double(info.cpu_ticks.0 &- last.cpu_ticks.0)
        let system = Double(info.cpu_ticks.1 &- last.cpu_ticks.1)
        let nice = Double(info.cpu_ticks.3 &- last.cpu_ticks.3)
        let idle = Double(info.cpu_ticks.2 &- last.cpu_ticks.2)
        let total = user + system + nice + idle
        guard total > 0 else { return nil }
        return min(1, max(0, (user + system + nice) / total))
    }

    // MARK: GPU

    /// `Device Utilization %` from the accelerator's performance statistics.
    /// The service is opened once and only its property is re-read, so a 1 s
    /// cadence does not walk the IORegistry each tick.
    private func gpuUtilization() -> Double? {
        if gpuService == IO_OBJECT_NULL {
            gpuService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        }
        guard gpuService != IO_OBJECT_NULL else { return nil }
        guard let statistics = IORegistryEntryCreateCFProperty(
            gpuService, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [String: Any] else { return nil }
        let raw = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue
            ?? (statistics["Renderer Utilization %"] as? NSNumber)?.doubleValue
        guard let raw, raw.isFinite else { return nil }
        return min(1, max(0, raw / 100))
    }

    // MARK: Temperatures, fan and component power

    /// The helper is unsandboxed and owns the AppleSMC/IOReport access; the app
    /// only sees the decoded payload. Temperatures move on a thermal timescale,
    /// so a short cache keeps the XPC traffic at roughly one call per 2.5 s.
    private var sensorFlight: Task<HardwareSensorPayload?, Never>?

    private func sensorReading() async -> HardwareSensorPayload? {
        if let sensorsCached, let sensorsCachedAt,
           Date().timeIntervalSince(sensorsCachedAt) < 2.5 {
            return sensorsCached
        }
        if let sensorFlight { return await sensorFlight.value }
        let flight = Task { await XPCHelperClient.shared.hardwareSensors() }
        sensorFlight = flight
        let payload = await flight.value
        sensorFlight = nil
        sensorsCached = payload
        sensorsCachedAt = Date()
        return payload
    }

    // MARK: Disk and swap

    /// The volume query is a real filesystem lookup, so it is cached for a
    /// minute instead of running on every tick.
    private func freeDiskBytes() -> Int64? {
        if let diskFree, let diskReadAt, Date().timeIntervalSince(diskReadAt) < 60 {
            return diskFree
        }
        let values = try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        diskFree = values?.volumeAvailableCapacityForImportantUsage
        diskReadAt = Date()
        return diskFree
    }

    private func swapUsedBytes() -> UInt64? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return usage.xsu_used
    }
}

/// Publishes samples only while at least one view is on screen: the popover is
/// transient, and a background 1 Hz sampler kept the whole panel redrawing.
@MainActor
final class HarborHardwareMonitor: ObservableObject {
    static let shared = HarborHardwareMonitor()

    @Published private(set) var sample: HarborHardwareSample?
    private var task: Task<Void, Never>?
    private var idleTimer: Task<Void, Never>?

    private init() {}

    func start() {
        idleTimer?.cancel()
        idleTimer = nil
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let reading = await HarborHardwareTelemetry.shared.sample()
                guard !Task.isCancelled else { return }
                if let reading, reading != self?.sample { self?.sample = reading }
                do { try await Task.sleep(for: .milliseconds(1200)) }
                catch { return }
            }
        }
    }

    /// Stops after a short grace period so flipping between pages or opening
    /// the popover again does not restart the sampler from scratch.
    func stop(after grace: Duration = .seconds(6)) {
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.task?.cancel()
            self?.task = nil
        }
    }
}

// MARK: - Rings

/// Four ring cards (CPU / GPU / memory / temperature) plus a compact info bar.
/// Layout and information hierarchy follow Status Trio's hardware summary
/// (lingyired/status-trio, Apache-2.0): one glass card per metric, ring in the
/// card, value in the middle, label underneath, and the leftover readings in a
/// single low-weight bar so the block never grows taller.
struct HarborHardwareRings: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sample = monitor.sample
        HStack(spacing: 6) {
            ring("CPU", text: percentText(sample?.cpu), unit: "%",
                 fraction: sample?.cpu ?? 0, tint: Self.cpuTint, spoken: "CPU 负载")
            ring("GPU", text: percentText(sample?.gpu), unit: "%",
                 fraction: sample?.gpu ?? 0, tint: Self.gpuTint, spoken: "GPU 占用")
            ring("内存", text: memoryText(sample), unit: "G",
                 fraction: sample?.memoryFraction ?? 0, tint: Self.memoryTint, spoken: "内存已用")
            ring("温度", text: temperatureText(sample?.cpuTemperature), unit: "°",
                 fraction: temperatureFraction(sample?.cpuTemperature),
                 tint: Self.heat(sample?.cpuTemperature), spoken: "CPU 温度")
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("硬件监控")
    }

    // Dark and light variants of the same hue: the pastel values that read
    // well on the black panel wash out on the light one.
    static let cpuTint = Self.dynamic(dark: (0.36, 0.62, 1.00), light: (0.09, 0.44, 0.95))
    static let gpuTint = Self.dynamic(dark: (0.68, 0.47, 1.00), light: (0.47, 0.21, 0.90))
    static let memoryTint = Self.dynamic(dark: (0.28, 0.83, 0.62), light: (0.05, 0.60, 0.44))

    private static func dynamic(dark: (Double, Double, Double),
                                light: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }

    private func ring(_ title: LocalizedStringKey, text: String, unit: String?,
                      fraction: Double, tint: Color, spoken: String) -> some View {
        HarborMetricRing(title: title, text: text, unit: unit,
                         fraction: fraction, tint: tint,
                         animates: !reduceMotion,
                         spoken: spoken, spokenValue: text + (unit ?? ""))
    }

    private func percentText(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\((value * 100).rounded().formatted())"
    }

    private func memoryText(_ sample: HarborHardwareSample?) -> String {
        guard let sample, sample.memoryTotal > 0 else { return "—" }
        let gigabytes = sample.memoryUsed / 1_073_741_824
        return gigabytes.formatted(.number.precision(.fractionLength(gigabytes < 10 ? 1 : 0)))
    }

    private func temperatureText(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\(value.rounded().formatted())"
    }

    /// Readable range for a laptop die: 30 °C is cold, 100 °C is throttling.
    private func temperatureFraction(_ value: Double?) -> Double {
        guard let value else { return 0 }
        return min(1, max(0, (value - 30) / 70))
    }

    /// Cool teal → amber → red, darkened for the light panel.
    static func heat(_ value: Double?) -> Color {
        guard let value else { return .secondary }
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let stops: [(Double, (Double, Double, Double))] = isDark
                ? [(40, (0.30, 0.82, 0.72)), (60, (0.94, 0.73, 0.30)), (80, (1.00, 0.48, 0.36))]
                : [(40, (0.04, 0.58, 0.52)), (60, (0.80, 0.52, 0.02)), (80, (0.86, 0.20, 0.12))]
            func color(_ rgb: (Double, Double, Double)) -> NSColor {
                NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            }
            guard let upperIndex = stops.firstIndex(where: { value <= $0.0 }) else {
                return color(stops[2].1)
            }
            guard upperIndex > 0 else { return color(stops[0].1) }
            let lower = stops[upperIndex - 1]
            let upper = stops[upperIndex]
            let t = min(1, max(0, (value - lower.0) / (upper.0 - lower.0)))
            return color(lower.1).blended(withFraction: t, of: color(upper.1)) ?? color(upper.1)
        })
    }
}

/// One ring: full-circle track, clockwise progress with a round cap, value in
/// the middle and the metric name underneath. Four of these have to fit a
/// 276 pt popover, so the diameter and type sizes are fixed rather than derived
/// from the container.
struct HarborMetricRing: View {
    let title: LocalizedStringKey
    let text: String
    let unit: String?
    let fraction: Double
    let tint: Color
    var animates: Bool = true
    var spoken: String = ""
    var spokenValue: String = ""

    private let diameter: CGFloat = 46
    private let lineWidth: CGFloat = 4.5

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                // Both strokes share the same inset circle: `strokeBorder`
                // insets by half the line width while `stroke` centres on the
                // path, and mixing them left the progress arc 4.5 pt outside
                // its own track.
                Circle()
                    .inset(by: lineWidth / 2)
                    .stroke(.primary.opacity(0.085), lineWidth: lineWidth)
                // A round-capped zero-length trim still paints one dot, which
                // read as a stray purple pixel at 0 % GPU. Draw the arc only
                // once there is a visible amount of it.
                if fraction > 0.006 {
                    Circle()
                        .inset(by: lineWidth / 2)
                        .trim(from: 0, to: min(1, fraction))
                        .stroke(
                            LinearGradient(
                                colors: [tint.opacity(0.82), tint],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .shadow(color: tint.opacity(0.28), radius: 3, y: 0)
                        .animation(animates ? HarborMotion.smooth : nil, value: fraction)
                }
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(text)
                        .harborFont(13, weight: .semibold, relativeTo: .subheadline, design: .rounded)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(animates ? .smooth(duration: 0.24) : nil, value: text)
                    if let unit {
                        Text(unit)
                            .harborFont(8, weight: .semibold, relativeTo: .caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 3)
            }
            .frame(width: diameter, height: diameter)
            Text(title)
                .harborFont(8.5, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: HarborIOS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HarborIOS.Radius.card, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.14), .primary.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityValue(spokenValue)
    }
}

// MARK: - Info bar

/// One line carrying the readings that do not deserve a ring: fan, memory
/// pressure, free disk and swap. Fixed cell widths keep a unit change from
/// shifting the neighbouring cells.
struct HarborHardwareInfoBar: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.colorScheme) private var colorScheme

    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    var body: some View {
        let sample = monitor.sample
        HStack(spacing: 0) {
            cell(.wind, label: "风扇", value: fanValue(sample?.fanRPM),
                 unit: sample?.fanRPM == nil ? nil : "RPM",
                 dotColor: (sample?.fanRPM ?? 0) > 3500 ? palette.amber : nil,
                 spoken: "风扇", spokenValue: fanValue(sample?.fanRPM))
            divider
            cell(.gauge, label: "压力", value: pressureText(sample?.pressure),
                 unit: nil,
                 dotColor: pressureColor(sample?.pressure),
                 spoken: "内存压力", spokenValue: pressureText(sample?.pressure))
            divider
            cell(.hardDrive, label: "可用", value: diskValue(sample?.diskFree),
                 unit: sample?.diskFree == nil ? nil : "G",
                 dotColor: nil,
                 spoken: "磁盘可用", spokenValue: diskValue(sample?.diskFree))
            divider
            cell(.arrowLeftRight, label: "交换", value: swapValue(sample?.swapUsed),
                 unit: sample?.swapUsed == nil ? nil : "M",
                 dotColor: nil,
                 spoken: "交换空间已用", spokenValue: swapValue(sample?.swapUsed))
        }
        .padding(.vertical, 6.5)
        .harborLiquidGlassCard(radius: 12)
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private var divider: some View {
        Rectangle().fill(palette.hairline).frame(width: 1, height: 18)
    }

    private func pressureColor(_ pressure: MenuMemorySnapshot.Pressure?) -> Color? {
        switch pressure {
        case .normal: palette.emerald
        case .warning: palette.amber
        case .critical: palette.crimson
        default: nil
        }
    }

    private func cell(_ glyph: LucideGlyph, label: String, value: String, unit: String?,
                      dotColor: Color?,
                      spoken: String, spokenValue: String) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 3) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5, height: 5)
                } else {
                    LucideIcon(glyph: glyph, size: 10, strokeWidth: 1.75)
                        .foregroundStyle(palette.tertiary)
                }
                Text(label)
                    .harborFont(9, weight: .medium, relativeTo: .caption2)
                    .foregroundStyle(palette.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                Text(value)
                    .harborFont(12, weight: .bold, relativeTo: .caption, design: .rounded)
                    .foregroundStyle(palette.primary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.smooth(duration: 0.24), value: value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                if let unit {
                    Text(unit)
                        .harborFont(8, weight: .semibold, relativeTo: .caption2)
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityValue(spokenValue)
        .help(Text(spoken) + Text(verbatim: " ") + Text(spokenValue))
    }

    private func fanValue(_ rpm: Double?) -> String {
        guard let rpm else { return "—" }
        return rpm.rounded().formatted()
    }

    private func pressureText(_ pressure: MenuMemorySnapshot.Pressure?) -> String {
        switch pressure {
        case .normal: "正常"
        case .warning: "偏高"
        case .critical: "过高"
        default: "—"
        }
    }

    private func diskValue(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return (Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(0)))
    }

    private func swapValue(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        return (Double(bytes) / 1_048_576).formatted(.number.precision(.fractionLength(0)))
    }
}
