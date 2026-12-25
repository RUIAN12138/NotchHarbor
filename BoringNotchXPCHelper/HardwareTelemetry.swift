import Foundation
import IOKit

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
        guard let (sample, date) = last else { return HelperComponentPower() }
        let elapsed = date.duration(to: now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard (0.2...8).contains(seconds) else { return HelperComponentPower() }

        guard let delta = createDelta(sample, next, nil)?.takeRetainedValue(),
              let entries = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary] else {
            return HelperComponentPower()
        }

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
    private let smc = SMCReader()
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
