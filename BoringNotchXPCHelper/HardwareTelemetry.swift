import Foundation
import IOKit

final class HelperSMCReader {
    private var connection: io_connect_t = 0

    init?() {
        guard Self.open(&connection) else { return nil }
    }

    private static func open(_ conn: inout io_connect_t) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        var handle: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &handle) == kIOReturnSuccess else { return false }
        conn = handle
        return true
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    /// Read a four-character key as a Double, or nil if the key is absent or
    /// carries a type this reader does not decode.
    func double(_ key: String) -> Double? {
        guard let info = keyInfo(key) else { return nil }
        var input = ParamStruct()
        input.key = Self.code(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = Self.readBytes
        guard var output = call(input) else { return nil }
        return Self.decode(&output, type: info.dataType, size: Int(info.dataSize))
    }

    private static let readBytes: UInt8 = 5
    private static let readKeyInfo: UInt8 = 9

    private func keyInfo(_ key: String) -> KeyInfo? {
        var input = ParamStruct()
        input.key = Self.code(key)
        input.data8 = Self.readKeyInfo
        guard let out = call(input), out.result == 0 else { return nil }
        return out.keyInfo
    }

    private func call(_ input: ParamStruct) -> ParamStruct? {
        var input = input
        // A fresh, zeroed output every time: reusing a buffer here is how a
        // failed read silently returns the previous key's payload.
        var output = ParamStruct()
        var outSize = MemoryLayout<ParamStruct>.stride
        let result = IOConnectCallStructMethod(
            connection, 2, &input, MemoryLayout<ParamStruct>.stride, &output, &outSize
        )
        // The SMC zeroes the key field in its reply, so there is nothing to
        // echo-check; a non-zero `result` is the only failure signal.
        guard result == kIOReturnSuccess,
              output.result == 0,
              outSize == MemoryLayout<ParamStruct>.stride
        else { return nil }
        return output
    }

    /// Four-character codes are packed big-endian into a UInt32.
    private static func code(_ key: String) -> UInt32 {
        var v: UInt32 = 0
        for ch in key.utf8.prefix(4) { v = (v << 8) | UInt32(ch) }
        return v
    }

    private static func typeName(_ type: UInt32) -> String {
        String(bytes: [
            UInt8((type >> 24) & 0xFF), UInt8((type >> 16) & 0xFF),
            UInt8((type >> 8) & 0xFF), UInt8(type & 0xFF),
        ], encoding: .ascii) ?? ""
    }

    private static func decode(_ out: inout ParamStruct, type: UInt32, size: Int) -> Double? {
        let bytes: [UInt8] = withUnsafeBytes(of: &out.bytes) { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return (0..<min(size, 32)).map { b[$0] }
        }
        return decode(bytes: bytes, type: typeName(type))
    }

    /// Decodes one SMC payload.
    ///
    /// Split out as a pure function partly so it can be tested, and partly
    /// because the chained shift-and-or expressions it replaces took the
    /// type checker past its limit on some toolchains. Each step is now
    /// explicitly typed.
    ///
    /// Integer types are **little-endian** on Apple silicon, established by
    /// cross-checking two keys against IORegistry: `B0AV` reads 13227 mV that
    /// way against a pack voltage of 13228, and `B0CT` reads 23 against a cycle
    /// count of 23. Big-endian gives nonsense for both.
    static func decode(bytes b: [UInt8], type: String) -> Double? {
        switch type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            var bits = UInt32(b[3])
            bits = (bits << 8) | UInt32(b[2])
            bits = (bits << 8) | UInt32(b[1])
            bits = (bits << 8) | UInt32(b[0])
            return Double(Float(bitPattern: bits))

        case "ui8 ":
            guard let first = b.first else { return nil }
            return Double(first)

        case "ui16":
            guard b.count >= 2 else { return nil }
            let low = UInt16(b[0])
            let high = UInt16(b[1]) << 8
            return Double(low | high)

        case "si16":
            guard b.count >= 2 else { return nil }
            let low = UInt16(b[0])
            let high = UInt16(b[1]) << 8
            return Double(Int16(bitPattern: low | high))

        case "ui32":
            guard b.count >= 4 else { return nil }
            var value = UInt32(b[3])
            value = (value << 8) | UInt32(b[2])
            value = (value << 8) | UInt32(b[1])
            value = (value << 8) | UInt32(b[0])
            return Double(value)

        case "sp78":
            // Signed fixed point, big-endian: 7 integer bits and 8 fractional.
            guard b.count >= 2 else { return nil }
            let high = UInt16(b[0]) << 8
            let raw = Int16(bitPattern: high | UInt16(b[1]))
            return Double(raw) / 256

        default:
            return nil
        }
    }

    // MARK: - the AppleSMC user-client structures

    private struct Version {
        var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    private struct PLimitData {
        var version: UInt16 = 0, length: UInt16 = 0
        var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
    }

    fileprivate struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    private struct ParamStruct {
        var key: UInt32 = 0
        var vers = Version()
        var pLimitData = PLimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
             0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }
}

struct HelperComponentPower: Equatable, Sendable {
    var cpu: Double?
    var gpu: Double?
    var dram: Double?
    var ane: Double?
}

/// Delta of the macOS energy counters, sampled only while the power page is visible.
final class HelperEnergyReader {
    private typealias CopyChannels = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64)
        -> Unmanaged<CFDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary,
        UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?)
        -> Unmanaged<CFTypeRef>?
    private typealias Sample = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?)
        -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?)
        -> Unmanaged<CFDictionary>?
    private typealias ChannelString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias ChannelValue = @convention(c) (CFDictionary, Int32) -> Int64

    private let channels: CFMutableDictionary
    private let subscription: CFTypeRef
    private let createSample: Sample
    private let createDelta: Delta
    private let channelName: ChannelString
    private let channelUnit: ChannelString
    private let channelValue: ChannelValue
    private var previous: (CFDictionary, ContinuousClock.Instant)?

    private static let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL)

    init?() {
        guard let library = Self.library else { return nil }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }

        guard let copy = symbol("IOReportCopyChannelsInGroup", as: CopyChannels.self),
              let subscribe = symbol("IOReportCreateSubscription", as: Subscribe.self),
              let createSample = symbol("IOReportCreateSamples", as: Sample.self),
              let createDelta = symbol("IOReportCreateSamplesDelta", as: Delta.self),
              let channelName = symbol("IOReportChannelGetChannelName", as: ChannelString.self),
              let channelUnit = symbol("IOReportChannelGetUnitLabel", as: ChannelString.self),
              let channelValue = symbol("IOReportSimpleGetIntegerValue", as: ChannelValue.self),
              let group = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let mutable = CFDictionaryCreateMutableCopy(nil, 0, group) else { return nil }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, mutable, &subscribed, 0, nil)?.takeRetainedValue(),
              let channels = subscribed?.takeRetainedValue() else { return nil }

        self.channels = channels
        self.subscription = subscription
        self.createSample = createSample
        self.createDelta = createDelta
        self.channelName = channelName
        self.channelUnit = channelUnit
        self.channelValue = channelValue
    }

    func sample() -> HelperComponentPower {
        guard let next = createSample(subscription, channels, nil)?.takeRetainedValue() else {
            previous = nil
            return HelperComponentPower()
        }

        let now = ContinuousClock.now
        let last = previous
        previous = (next, now)
        guard let (sample, date) = last,
              let delta = createDelta(sample, next, nil)?.takeRetainedValue(),
              let entries = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary] else {
            return HelperComponentPower()
        }

        let elapsed = date.duration(to: now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard (0.2...8).contains(seconds) else { return HelperComponentPower() }

        var power = HelperComponentPower()
        var clusterCPU = 0.0
        var hasClusterCPU = false
        for entry in entries {
            let channel = entry as CFDictionary
            guard let name = channelName(channel)?.takeUnretainedValue() as String?,
                  let unit = channelUnit(channel)?.takeUnretainedValue() as String? else { continue }
            let scale: Double
            switch unit {
            case "nJ": scale = 1e-9
            case "uJ", "µJ": scale = 1e-6
            case "mJ": scale = 1e-3
            case "J": scale = 1
            default: continue
            }
            let value = Double(channelValue(channel, 0)) * scale / seconds
            guard value > 0, value <= 300 else { continue }
            if name == "CPU Energy" {
                power.cpu = value
            } else if name == "GPU Energy" {
                power.gpu = value
            } else if name == "DRAM" || name == "DRAM Energy" {
                power.dram = (power.dram ?? 0) + value
            } else if name == "ANE" || name == "ANE Energy" || name.hasPrefix("ANE") {
                power.ane = (power.ane ?? 0) + value
            } else if (name.hasPrefix("ECPU") || name.hasPrefix("PCPU")) && !name.contains("SRAM") {
                clusterCPU += value
                hasClusterCPU = true
            }
        }
        if power.cpu == nil && hasClusterCPU && clusterCPU > 0 {
            power.cpu = clusterCPU
        }
        return power
    }
}

/// Reads the sensors the sandboxed app cannot touch: SMC temperatures/fan/rails
/// and IOReport energy counters. Runs inside the unsandboxed helper.
final class HelperHardwareTelemetry {
    private let smc = HelperSMCReader()
    private let energy = HelperEnergyReader()

    private var cachedSensors: (cpu: Double?, gpu: Double?, fan: Double?)?
    private var cachedAt = Date.distantPast

    private let cpuKeys = ["Tp09", "Tp01", "Tp05", "Tp0T", "Tp0P", "Tc0P"]
    private let gpuKeys = ["Tg0D", "Tg05", "Tg0P", "TG0P"]
    private let fanKeys = ["F0Ac", "F1Ac"]
    private let cpuPowerKeys = ["PC0R", "PCPR", "PCPC"]
    private let gpuPowerKeys = ["PG0R", "PGPR"]
    private let displayPowerKeys = ["PBLC", "PBLR"]
    private let dramPowerKeys = ["PM0R", "PMVR"]

    func read(screenBrightness: Double? = nil) -> HardwareSensorPayload {
        let now = Date()
        if cachedSensors == nil || now.timeIntervalSince(cachedAt) >= 3 {
            let cpu = cpuKeys.compactMap(temperature).max()
            let gpu = gpuKeys.compactMap(temperature).max()
            var fan: Double?
            for key in fanKeys {
                if let value = smc?.double(key), value.isFinite, (200...12_000).contains(value) {
                    fan = value
                    break
                }
            }
            cachedSensors = (cpu, gpu, fan)
            cachedAt = now
        }
        let power = energy?.sample() ?? HelperComponentPower()
        let cpuW = power.cpu ?? firstPower(cpuPowerKeys)
        let gpuW = power.gpu ?? firstPower(gpuPowerKeys)
        let dramW = power.dram ?? firstPower(dramPowerKeys)
        let displayW = firstPower(displayPowerKeys)
        return HardwareSensorPayload(
            cpuPower: cpuW,
            gpuPower: gpuW,
            dramPower: dramW,
            anePower: power.ane,
            displayPower: displayW,
            screenBrightness: screenBrightness,
            cpuTemperature: cachedSensors?.cpu,
            gpuTemperature: cachedSensors?.gpu,
            fanRPM: cachedSensors?.fan
        )
    }

    private func firstPower(_ keys: [String]) -> Double? {
        for key in keys {
            if let value = smc?.double(key), value.isFinite, (0.02...180).contains(value) {
                return value
            }
        }
        return nil
    }

    private func temperature(_ key: String) -> Double? {
        guard let value = smc?.double(key), value.isFinite, (10...125).contains(value) else { return nil }
        return value
    }
}
