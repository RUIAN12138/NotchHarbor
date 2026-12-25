import Foundation
import IOKit

struct MenuPowerSample: Equatable, Sendable {
    let adapter: Double?
    let battery: Double?
    let system: Double?
    let pluggedIn: Bool
    let isLive: Bool
    let batteryDetails: BatteryDetails?

    struct BatteryDetails: Equatable, Sendable {
        var level: Double?
        var health: Double?
        var cycles: Int?
        var voltage: Double?
        var isFastCharging: Bool
        var timeToEmptyMinutes: Int?
        var timeToFullMinutes: Int?
    }

    struct Flow: Equatable {
        let fromAdapter: Double
        let toSystem: Double
        let toBattery: Double

        var hasFlow: Bool { fromAdapter > 0 || toSystem > 0 || toBattery != 0 }
    }

    var flow: Flow {
        func activeWatts(_ value: Double?) -> Double {
            guard let value, value.isFinite, abs(value) >= 0.15 else { return 0 }
            return value
        }
        let batteryFlow = activeWatts(battery)
        return Flow(fromAdapter: pluggedIn ? max(0, activeWatts(adapter)) : 0,
                    toSystem: max(0, activeWatts(system)),
                    toBattery: pluggedIn ? batteryFlow : min(0, batteryFlow))
    }
}

actor MenuPowerTelemetry {
    static let shared = MenuPowerTelemetry()
    private let smc = SMCReader()

    private var cached: MenuPowerSample?
    private var sampledAt: ContinuousClock.Instant?

    func read() -> MenuPowerSample? {
        let now = ContinuousClock.now
        if let sampledAt, sampledAt.duration(to: now) < .milliseconds(1300) { return cached }
        sampledAt = now
        cached = readBattery()
        return cached
    }

    private func readBattery() -> MenuPowerSample? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }

        guard let pluggedIn = property("ExternalConnected") as? Bool else { return nil }
        func number(_ key: String) -> Double? {
            (property(key) as? NSNumber)?.doubleValue
        }
        func ratio(_ current: String, _ maximum: String) -> Double? {
            guard let numerator = number(current), let denominator = number(maximum),
                  numerator >= 0, denominator > 0 else { return nil }
            return min(1, numerator / denominator)
        }
        func validMinutes(_ key: String) -> Int? {
            guard let raw = (property(key) as? NSNumber)?.intValue,
                  (1...(48 * 60)).contains(raw) else { return nil }
            return raw
        }
        // AppleSmartBattery nests the real capacity figures inside BatteryData;
        // the top-level keys only carry the coarse 0–100 charge percentage.
        let batteryData = property("BatteryData") as? [String: NSNumber] ?? [:]
        func batteryNumber(_ key: String) -> Double? {
            (batteryData[key] ?? property(key) as? NSNumber)?.doubleValue
        }
        let designCapacity = batteryNumber("DesignCapacity")
        let rawMaxCapacity = batteryNumber("AppleRawMaxCapacity") ?? batteryNumber("NominalChargeCapacity")
        let rawCurrentCapacity = batteryNumber("AppleRawCurrentCapacity")
        let health: Double? = {
            guard let designCapacity, designCapacity > 0, let rawMaxCapacity else { return nil }
            return min(1, max(0, rawMaxCapacity / designCapacity))
        }()
        let level: Double? = {
            if let direct = ratio("CurrentCapacity", "MaxCapacity") {
                return direct
            }
            guard let rawCurrent = rawCurrentCapacity,
                  let rawMax = rawMaxCapacity,
                  rawCurrent >= 0, rawMax > 0 else { return nil }
            return min(1, max(0, rawCurrent / rawMax))
        }()
        let voltageV = number("Voltage").flatMap { (5_000...25_000).contains($0) ? $0 / 1_000 : nil }
        let reportedEmptyMinutes = validMinutes("AvgTimeToEmpty") ?? validMinutes("TimeRemaining")
        let reportedFullMinutes = validMinutes("AvgTimeToFull")

        func makeDetails(batteryWatts: Double?, systemWatts: Double?) -> MenuPowerSample.BatteryDetails {
            let discharging = !pluggedIn || (batteryWatts ?? 0) < -0.5
            let charging = pluggedIn && (batteryWatts ?? 0) > 0.5
            let timeToEmpty: Int? = {
                guard discharging else { return nil }
                if let reportedEmptyMinutes { return reportedEmptyMinutes }
                let draw = abs(batteryWatts ?? 0) > 0.5 ? abs(batteryWatts ?? 0) : (systemWatts ?? 0)
                guard draw > 0.5, let voltageV else { return nil }
                let remainingMAh: Double? = rawCurrentCapacity ?? {
                    guard let level, let rawMaxCapacity else { return nil }
                    return level * rawMaxCapacity
                }()
                guard let remainingMAh, remainingMAh > 0 else { return nil }
                let remainingWh = remainingMAh * voltageV / 1_000.0
                // Reject an unrepresentable estimate before the existing
                // validity range check, instead of trapping on conversion.
                guard let mins = Int(exactly: (remainingWh / draw * 60.0).rounded()) else { return nil }
                return (1...(48 * 60)).contains(mins) ? mins : nil
            }()
            let timeToFull: Int? = {
                guard charging else { return nil }
                if let reportedFullMinutes { return reportedFullMinutes }
                guard let chargeW = batteryWatts, chargeW > 0.5,
                      let rawCurrentCapacity, let rawMaxCapacity, let voltageV,
                      rawMaxCapacity > rawCurrentCapacity else { return nil }
                let missingWh = (rawMaxCapacity - rawCurrentCapacity) * voltageV / 1_000.0
                guard let mins = Int(exactly: (missingWh / chargeW * 60.0).rounded()) else { return nil }
                return (1...(24 * 60)).contains(mins) ? mins : nil
            }()
            return MenuPowerSample.BatteryDetails(
                level: level,
                health: health,
                cycles: (property("CycleCount") as? NSNumber)?.intValue,
                voltage: voltageV,
                isFastCharging: property("IsFastCharging") as? Bool ?? false,
                timeToEmptyMinutes: timeToEmpty,
                timeToFullMinutes: timeToFull
            )
        }

        if let smc,
           let current = smc.double("B0AC"), current.isFinite, abs(current) < 30_000,
           let voltage = smc.double("B0AV"), (5_000...25_000).contains(voltage) {
            let battery = abs(current) < 10 ? 0 : current * voltage / 1_000_000
            let input = pluggedIn ? smc.double("PDTR") : 0
            if let input, (0...300).contains(input), input - battery >= -0.5 {
                let sys = max(0, input - battery)
                return MenuPowerSample(adapter: input, battery: battery,
                                       system: sys, pluggedIn: pluggedIn, isLive: true,
                                       batteryDetails: makeDetails(batteryWatts: battery, systemWatts: sys))
            }
        }

        let telemetry = property("PowerTelemetryData") as? [String: NSNumber] ?? [:]
        func watts(_ key: String) -> Double? {
            guard let raw = telemetry[key] else { return nil }
            // IOKit can expose signed milliwatts as an unsigned 64-bit CFNumber.
            let value = Double(raw.int64Value) / 1_000
            return (-300...300).contains(value) ? value : nil
        }
        func batteryWatts() -> Double? {
            guard let current = (property("InstantAmperage") as? NSNumber)?.int64Value,
                  (-30_000...30_000).contains(current),
                  let voltage = (property("Voltage") as? NSNumber)?.int64Value,
                  (5_000...25_000).contains(voltage) else { return nil }
            return Double(current) * Double(voltage) / 1_000_000
        }
        let instantBattery = batteryWatts()
        let battery = instantBattery ?? watts("BatteryPower")
        let adapter = pluggedIn ? watts("SystemPowerIn").flatMap { $0 >= 0 ? $0 : nil } : 0
        let estimatedLoad = battery.flatMap { battery in
            adapter.map { $0 - battery }.flatMap { $0 >= -0.5 ? max(0, $0) : nil }
        }
        let reportedLoad = watts("SystemLoad").flatMap { $0 >= 0 ? $0 : nil }
        // On battery, the instantaneous pack draw is fresher than the system's cached load.
        let system = pluggedIn ? reportedLoad ?? estimatedLoad : estimatedLoad ?? reportedLoad
        return MenuPowerSample(adapter: adapter, battery: battery, system: system,
                               pluggedIn: pluggedIn, isLive: !pluggedIn && instantBattery != nil,
                               batteryDetails: makeDetails(batteryWatts: battery, systemWatts: system))
    }
}

struct MenuMemorySnapshot: Identifiable, Sendable {
    enum Pressure: Int32, Sendable {
        case normal = 1, warning = 2, critical = 4, unknown = 0

        var label: String {
            switch self {
            case .normal: "压力正常"
            case .warning: "压力偏高"
            case .critical: "压力过高"
            case .unknown: "压力未知"
            }
        }
    }

    var id: Date { date }
    let date: Date
    let used: Double
    let total: Double
    let pressure: Pressure

    static func read() -> Self? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { buffer in
            buffer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard status == KERN_SUCCESS, total > 0 else { return nil }

        // Anonymous resident pages, wired memory and physical compressor pages.
        // Purgeable pages can be reclaimed, so exclude them from used memory.
        let anonymous = max(0, Double(info.internal_page_count) - Double(info.purgeable_count))
        let pages = anonymous + Double(info.wire_count) + Double(info.compressor_page_count)
        let used = min(total, pages * Double(vm_kernel_page_size))

        var pressure: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let pressureStatus = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0)
        return Self(date: Date(), used: used, total: total,
                    pressure: pressureStatus == 0 ? Pressure(rawValue: pressure) ?? .unknown : .unknown)
    }
}


actor MenuMemoryTelemetry {
    static let shared = MenuMemoryTelemetry()

    func read() -> MenuMemorySnapshot? {
        MenuMemorySnapshot.read()
    }
}
