import AppKit
import IOKit
import SwiftUI

// MARK: - Sampling

/// One reading of the four hardware rings plus the auxiliary info bar.
struct HarborHardwareSample: Equatable {
    var cpu: Double?
    var gpu: Double?
    var memoryUsed: Double
    var memoryTotal: Double
    var pressure: MenuMemorySnapshot.Pressure
    var pressurePercent: Int?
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

    private let smc = MenuSMCReader()
    private var previousTicks: host_cpu_load_info_data_t?
    private var gpuService: io_object_t = IO_OBJECT_NULL
    private var diskFree: Int64?
    private var diskReadAt: Date?

    // Ordered by how reliably each key exists: P-core cluster, then E-core,
    // then the package proximity sensor.
    private let cpuTemperatureKeys = ["Tp09", "Tp01", "Tp05", "Tp0T", "Tp0P", "Tc0P"]
    private let gpuTemperatureKeys = ["Tg0D", "Tg05", "Tg0P", "TG0P"]
    private let fanKeys = ["F0Ac", "F1Ac"]

    /// Not every metric deserves the panel's cadence. CPU and memory are Mach
    /// counters and cost nothing, but temperatures and fan speed are SMC round
    /// trips — six keys plus four, per tick — and a die sensor cannot move
    /// meaningfully inside a couple of seconds anyway. They are refreshed on a
    /// slower beat and reused in between, the way a panel should sample per
    /// metric rather than as one block.
    private static let thermalInterval: TimeInterval = 4
    private var thermal: (at: Date, cpu: Double?, gpu: Double?, fan: Double?)?

    deinit {
        if gpuService != IO_OBJECT_NULL { IOObjectRelease(gpuService) }
    }

    func sample() -> HarborHardwareSample? {
        let memory = MenuMemorySnapshot.read()
        let thermal = thermalReadings()
        return HarborHardwareSample(
            cpu: cpuLoad(),
            gpu: gpuUtilization(),
            memoryUsed: memory?.used ?? 0,
            memoryTotal: memory?.total ?? Double(ProcessInfo.processInfo.physicalMemory),
            pressure: memory?.pressure ?? .unknown,
            pressurePercent: memory?.pressurePercent,
            cpuTemperature: thermal.cpu,
            gpuTemperature: thermal.gpu,
            fanRPM: thermal.fan,
            diskFree: freeDiskBytes(),
            swapUsed: swapUsedBytes())
    }

    private func thermalReadings() -> (cpu: Double?, gpu: Double?, fan: Double?) {
        if let thermal,
           Date().timeIntervalSince(thermal.at) < Self.thermalInterval {
            return (thermal.cpu, thermal.gpu, thermal.fan)
        }
        let reading = (cpu: cpuTemperature(), gpu: gpuTemperature(), fan: fanSpeed())
        thermal = (Date(), reading.cpu, reading.gpu, reading.fan)
        return reading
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

    // MARK: Temperatures and fan

    private func cpuTemperature() -> Double? {
        let readings = cpuTemperatureKeys.compactMap { validTemperature(smc?.double($0)) }
        return readings.max()
    }

    private func gpuTemperature() -> Double? {
        gpuTemperatureKeys.compactMap { validTemperature(smc?.double($0)) }.max()
    }

    private func fanSpeed() -> Double? {
        for key in fanKeys {
            if let value = smc?.double(key), value.isFinite, (200...12_000).contains(value) {
                return value
            }
        }
        return nil
    }

    private func validTemperature(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (15...125).contains(value) else { return nil }
        return value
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

// MARK: - Metric rows

/// Tints shared by the rings, the wave charts and the rows below.
enum HarborMetricTint {
    // Dark and light variants of the same hue: the pastel values that read
    // well on the black panel wash out on the light one.
    static let cpu = dynamic(dark: (0.36, 0.62, 1.00), light: (0.09, 0.44, 0.95))
    static let gpu = dynamic(dark: (0.68, 0.47, 1.00), light: (0.47, 0.21, 0.90))
    static let memory = dynamic(dark: (0.28, 0.83, 0.62), light: (0.05, 0.60, 0.44))

    static func dynamic(dark: (Double, Double, Double),
                        light: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
}

/// CPU / GPU / memory as three aligned rows in one card.
///
/// Replaced the three ring cards: at a 272 pt popover three rings spent half the
/// width on empty circle, so the numbers were the smallest thing on screen. The
/// row layout follows Tremor's ProgressBar rows (tremorlabs/tremor, Apache-2.0)
/// — label, thin pill track, tabular value — with the two-minute range kept from
/// Status Trio's summary.
struct HarborMetricRows: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.colorScheme) private var colorScheme
    // Read, not observed: the rows already repaint on the monitor's 1 s tick,
    // and a second publisher at the same cadence doubled the layout passes.
    private var history: HarborWaveHistory { HarborWaveHistory.shared }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sample = monitor.sample
        VStack(spacing: 10) {
            row("CPU", text: percentText(sample?.cpu), unit: "%",
                fraction: sample?.cpu ?? 0, tint: HarborMetricTint.cpu,
                band: band(.cpu), range: spread(.cpu), spoken: "CPU 负载")
            row("GPU", text: percentText(sample?.gpu), unit: "%",
                fraction: sample?.gpu ?? 0, tint: HarborMetricTint.gpu,
                band: band(.gpu), range: spread(.gpu), spoken: "GPU 占用")
            row("内存", text: memoryText(sample), unit: "G",
                fraction: sample?.memoryFraction ?? 0, tint: HarborMetricTint.memory,
                band: nil, range: pressureLine, spoken: "内存已用")
        }
        .padding(11)
        .harborMenuCard()
        .onAppear {
            monitor.start()
            history.activate()
        }
        .onDisappear {
            monitor.stop()
            history.deactivate()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("处理器与内存")
    }

    private func row(_ title: LocalizedStringKey, text: String, unit: String?,
                     fraction: Double, tint: Color, band: ClosedRange<Double>?,
                     range: String, spoken: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .harborFont(10.5, weight: .medium)
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
            track(fraction: fraction, band: band, tint: tint)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(text)
                    .harborFont(14, weight: .semibold, relativeTo: .subheadline, design: .rounded)
                    .monospacedDigit()
                if let unit {
                    Text(unit)
                        .harborFont(8, weight: .semibold, relativeTo: .caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 42, alignment: .trailing)
            Text(verbatim: range)
                .harborFont(8.5, weight: .medium, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 48, alignment: .trailing)
        }
        .frame(height: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityValue(text + (unit ?? ""))
    }

    /// Bullet chart: a low-opacity band for the two-minute envelope, a solid
    /// capsule for the current reading. The band is what tells a 46 % that
    /// spiked from 12 % apart from a steady 46 %, which a plain progress bar
    /// cannot (and it needs no second line chart to do it).
    private func track(fraction: Double, band: ClosedRange<Double>?, tint: Color) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let filled = min(1, max(0, fraction))
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.07))
                if let band, band.upperBound - band.lowerBound > 0.008 {
                    let low = min(1, max(0, band.lowerBound))
                    let high = min(1, max(0, band.upperBound))
                    Capsule()
                        .fill(tint.opacity(0.22))
                        .frame(width: max(2, width * (high - low)))
                        .offset(x: width * low)
                }
                if filled > 0.004 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(3, width * filled))
                }
            }
            .animation(reduceMotion ? nil : HarborMotion.smooth, value: filled)
        }
        .frame(height: 6)
    }

    private func band(_ metric: HarborWaveMetric) -> ClosedRange<Double>? {
        let values = (history.series[metric] ?? []).map(\.value).filter(\.isFinite)
        guard let low = values.min(), let high = values.max(), values.count > 3 else { return nil }
        return low...high
    }

    /// Two-minute range. A bare 31% cannot say whether it is a spike or the
    /// norm; the spread answers that in 8 pt.
    private func spread(_ metric: HarborWaveMetric) -> String {
        let values = (history.series[metric] ?? []).map(\.value).filter(\.isFinite)
        guard let low = values.min(), let high = values.max(), values.count > 1 else { return "" }
        let lower = Int(low.rounded())
        let upper = Int(high.rounded())
        return lower == upper ? "" : "\(lower)–\(upper)"
    }

    private var pressureLine: String {
        guard let percent = history.latest?.pressurePercent else { return "" }
        return "压力 \(percent)%"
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
}

// MARK: - Info bar

/// One line carrying the readings that do not deserve a ring: fan, free disk
/// and swap. Memory pressure moved under the memory ring, where the number it
/// qualifies lives. Fixed cell widths keep a unit change from shifting the
/// neighbouring cells.
struct HarborHardwareInfoBar: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared

    var body: some View {
        let sample = monitor.sample
        // A cell with no sensor behind it used to render "≋ —", which reads as
        // a broken gauge; cells appear only when they have a number.
        let cells: [(String, String, String?, String, String)] = [
            ("wind", fanValue(sample?.fanRPM), sample?.fanRPM == nil ? nil : "RPM", "风扇", fanValue(sample?.fanRPM)),
            ("internaldrive", diskValue(sample?.diskFree), sample?.diskFree == nil ? nil : "GB", "磁盘可用", diskValue(sample?.diskFree)),
            ("arrow.left.arrow.right", swapValue(sample?.swapUsed), sample?.swapUsed == nil ? nil : "MB", "交换空间已用", swapValue(sample?.swapUsed))
        ].filter { $0.2 != nil || $0.1 != "—" }
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, item in
                if index > 0 { divider }
                cell(item.0, value: item.1, unit: item.2, spoken: item.3, spokenValue: item.4)
            }
        }
        .frame(height: 26)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: HarborIOS.Radius.tile, style: .continuous))
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private var divider: some View {
        Rectangle().fill(.primary.opacity(0.06)).frame(width: 1, height: 13)
    }

    private func cell(_ icon: String, value: String, unit: String?,
                      spoken: String, spokenValue: String) -> some View {
        HStack(spacing: 2) {
            HarborIcon(systemName: icon)
                .harborFont(9, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(value)
                .harborFont(10.5, weight: .medium, relativeTo: .caption, design: .rounded)
                .monospacedDigit()
                // numericText rolls force the whole glass layer to
                // repaint at 60 Hz; a 1 s value can just snap.
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let unit {
                Text(unit)
                    .harborFont(8, weight: .medium, relativeTo: .caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
