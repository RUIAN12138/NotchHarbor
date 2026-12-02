//
//  BoringNotchXPCHelper.swift
//  BoringNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation
import Darwin
import ApplicationServices
import IOKit
import CoreGraphics

/// IOReport's `Energy Model` group is nearly useless on macOS 27 — the kernel
/// only refreshes the CPU/DRAM/ANE counters for a sampler holding the private
/// entitlement `com.apple.private.pmgr.nrg.reporting`. `GPU Energy` comes from
/// the GPU driver and still counts, so this helper serves that one rail. It has
/// to live here: the app itself is sandboxed and gets nothing back.
private enum GPUEnergyRail {
    private typealias CopyChannelsFn = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> CFMutableDictionary?
    private typealias SubscribeFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<CFMutableDictionary?>?, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias SamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> CFDictionary?
    private typealias DeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> CFDictionary?
    private typealias NameFn = @convention(c) (CFDictionary) -> CFString?
    private typealias IntFn = @convention(c) (CFDictionary, Int32) -> Int64

    private static let link: (subscription: UnsafeMutableRawPointer, channels: CFMutableDictionary)? = {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(library, name) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard let copy = symbol("IOReportCopyChannelsInGroup", as: CopyChannelsFn.self),
              let subscribe = symbol("IOReportCreateSubscription", as: SubscribeFn.self),
              let channels = copy("Energy Model" as CFString, nil, 0, 0, 0)
        else { return nil }
        // The subscribed dictionary is the one samples must be taken against;
        // re-copying the group each tick yields channels the subscription does
        // not know about.
        var subscribed: CFMutableDictionary?
        guard let subscription = subscribe(nil, channels, &subscribed, 0, nil),
              let subscribed
        else { return nil }
        return (subscription, subscribed)
    }()

    private static var functions: (samples: SamplesFn, delta: DeltaFn, name: NameFn, value: IntFn)? = {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(library, name) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard let samples = symbol("IOReportCreateSamples", as: SamplesFn.self),
              let delta = symbol("IOReportCreateSamplesDelta", as: DeltaFn.self),
              let name = symbol("IOReportChannelGetChannelName", as: NameFn.self),
              let value = symbol("IOReportSimpleGetIntegerValue", as: IntFn.self)
        else { return nil }
        return (samples, delta, name, value)
    }()

    private static var previous: CFDictionary?
    private static var previousAt: Date?
    private static let lock = NSLock()

    /// Watts since the previous call. The first call only primes the baseline,
    /// which keeps a long idle gap from being divided by a two second interval.
    static func watts() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let link, let functions,
              let current = functions.samples(link.subscription, link.channels, nil)
        else { return nil }
        defer { previous = current }
        guard let previous, let since = previousAt else {
            previousAt = Date()
            return nil
        }
        let interval = Date().timeIntervalSince(since)
        guard interval > 0.5,
              let difference = functions.delta(previous, current, nil),
              let array = (difference as NSDictionary)["IOReportChannels"] as? NSArray
        else { return nil }
        previousAt = Date()
        for case let channel as NSDictionary in array {
            guard (functions.name(channel) as String?) == "GPU Energy" else { continue }
            return Double(functions.value(channel, 0)) / 1_000_000_000 / interval
        }
        return nil
    }

}

class BoringNotchXPCHelper: NSObject, BoringNotchXPCHelperProtocol {
    @objc func agentInteraction(_ request: Data, with reply: @escaping (Data) -> Void) {
        AgentMessagingService.shared.perform(request, reply: reply)
    }
    
    @objc func pendingCodexApprovals(with reply: @escaping (Data) -> Void) {
        let folder = CodexApprovalPacket.directory
        let pending = CodexApprovalPacket.pending(in: folder)
        for request in pending { request.acknowledge(in: folder) }
        let desktop = CodexDesktopApprovals.shared.pending(home: FileManager.default.homeDirectoryForCurrentUser)
        let online = CodexServerApprovals.shared.pending()
        let panel = CodexDesktopApprovalPanel.shared.pending()
        // Show the actionable panel first while retaining log-only approvals for other sessions.
        reply((try? JSONEncoder().encode(pending + online + panel + desktop)) ?? Data())
    }

    @objc func submitCodexApproval(_ requestID: String, sessionID: String, choice: String,
                                   with reply: @escaping (String) -> Void) {
        let folder = CodexApprovalPacket.directory
        func finish(_ status: CodexApprovalSubmission) { reply(status.rawValue) }
        guard let id = UUID(uuidString: requestID), let session = UUID(uuidString: sessionID),
              let decision = CodexApprovalPacket.Choice(rawValue: choice) else { finish(.notSent); return }
        let live = CodexServerApprovals.shared
        if live.choose(decision, id: id, sessionID: session, onReceipt: { finish($0 ? .confirmed : .unconfirmed) }) {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(5)) {
                live.expireReceipt(id)
            }
            return
        }
        guard let request = CodexApprovalPacket.pending(in: folder).first(where: { $0.id == id && $0.sessionID == session })
        else {
            DispatchQueue.global(qos: .userInitiated).async {
                finish(CodexDesktopApprovalPanel.shared.submit(decision, id: id, session: session,
                    home: FileManager.default.homeDirectoryForCurrentUser))
            }
            return
        }
        do {
            try request.submit(decision, in: folder)
            DispatchQueue.global(qos: .utility).async {
                let deadline = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < deadline {
                    if request.consumeReceipt(decision, in: folder) { finish(.confirmed); return }
                    Thread.sleep(forTimeInterval: 0.08)
                }
                finish(.unconfirmed)
            }
        } catch {
            finish(.notSent)
        }
    }

    /// Last pass's CPU times per bundle, so the next pass can report a delta.
    /// Kept on the service because an XPC call is stateless while a sample is
    /// not: "which app is using the processor" can only be answered relative to
    /// a previous reading.
    private var cpuPass: (at: Date, times: [String: UInt64])?
    private var gpuPass: (at: Date, times: [String: UInt64])?
    private let rankingQueue = DispatchQueue(label: "com.notchharbor.app-ranking")

    /// Cumulative GPU time per process, read from every IOAccelerator client.
    /// `AppUsage` carries the accumulated microsecond-free clock per queue and
    /// `IOUserClientCreator` names the owning process, which is the only public
    /// path to per-app graphics cost. Adapted from Status Trio's
    /// ApplicationGPUClientReader (Apache-2.0).
    static func gpuTimeByProcess() -> [pid_t: UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &iterator) == kIOReturnSuccess else { return [:] }
        defer { IOObjectRelease(iterator) }
        var totals: [pid_t: UInt64] = [:]
        while true {
            let accelerator = IOIteratorNext(iterator)
            guard accelerator != IO_OBJECT_NULL else { break }
            var children: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == kIOReturnSuccess {
                while true {
                    let child = IOIteratorNext(children)
                    guard child != IO_OBJECT_NULL else { break }
                    if let time = gpuTime(ofClient: child), time > 0,
                       let raw = creatorString(ofClient: child),
                       let pid = processID(fromCreator: raw) {
                        totals[pid, default: 0] &+= time
                    }
                    IOObjectRelease(child)
                }
                IOObjectRelease(children)
            }
            IOObjectRelease(accelerator)
        }
        return totals
    }

    private static func gpuTime(ofClient client: io_object_t) -> UInt64? {
        guard let usage = IORegistryEntryCreateCFProperty(
            client, "AppUsage" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [Any] else { return nil }
        var total: UInt64 = 0
        for element in usage {
            guard let entry = element as? [String: Any],
                  let value = (entry["accumulatedGPUTime"] as? NSNumber)?.uint64Value else { continue }
            total &+= value
        }
        return total
    }

    private static func creatorString(ofClient client: io_object_t) -> String? {
        IORegistryEntryCreateCFProperty(
            client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
    }

    /// `IOUserClientCreator` reads as "pid 1234, process Name"; the name can
    /// contain commas, so only the leading pid is parsed.
    static func processID(fromCreator raw: String) -> pid_t? {
        guard raw.hasPrefix("pid ") else { return nil }
        let digits = raw.dropFirst(4).prefix { $0.isNumber }
        return pid_t(digits)
    }

    @objc func appMemoryRanking(with reply: @escaping (Data) -> Void) {
        rankingQueue.async { [self] in
            struct Usage: Encodable {
                let path: String
                let bytes: UInt64
                /// Share of one core over the interval between two passes.
                let cpu: Double
                /// Share of the GPU's time, same interval. CPU time alone is a
                /// poor cost proxy once a bundle leans on Metal.
                let gpu: Double
            }
            let limit = proc_listallpids(nil, 0)
            guard limit > 0 else { reply(Data()); return }
            var pids = [pid_t](repeating: 0, count: Int(limit) + 128)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            var totals: [String: UInt64] = [:]
            var cpuTimes: [String: UInt64] = [:]
            var gpuTimes: [String: UInt64] = [:]
            let gpuByPid = Self.gpuTimeByProcess()
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
                guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0,
                      let path = String(validatingCString: pathBuffer),
                      let bundleEnd = path.range(of: ".app/")?.upperBound else { continue }
                var usage = rusage_info_v4()
                let status = withUnsafeMutablePointer(to: &usage) { pointer in
                    pointer.withMemoryRebound(to: Optional<UnsafeMutableRawPointer>.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                    }
                }
                guard status == 0 else { continue }
                let key = String(path[..<path.index(before: bundleEnd)])
                if usage.ri_phys_footprint > 0 {
                    totals[key, default: 0] += usage.ri_phys_footprint
                }
                // Helper- and daemon-less bundles report 0; user and system time
                // are the only cost figures an unprivileged process can read.
                let cpu = usage.ri_user_time + usage.ri_system_time
                if cpu > 0 { cpuTimes[key, default: 0] += cpu }
                if let gpu = gpuByPid[pid], gpu > 0 { gpuTimes[key, default: 0] += gpu }
            }

            let now = Date()
            let elapsed = cpuPass.map { now.timeIntervalSince($0.at) } ?? 0
            let previous = cpuPass?.times ?? [:]
            let previousGPU = gpuPass?.times ?? [:]
            cpuPass = (now, cpuTimes)
            gpuPass = (now, gpuTimes)

            func share(_ now: [String: UInt64], _ before: [String: UInt64], _ key: String) -> Double {
                guard elapsed > 0.25, let current = now[key], let prior = before[key],
                      current >= prior else { return 0 }
                // Nanoseconds of device time over seconds of wall time, as a
                // fraction of one device; clamped because a burst can exceed 1.
                return min(4, Double(current - prior) / 1e9 / elapsed)
            }

            let rows = totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .prefix(10)
                .map { Usage(path: $0.key, bytes: $0.value,
                             cpu: share(cpuTimes, previous, $0.key),
                             gpu: share(gpuTimes, previousGPU, $0.key)) }
            reply((try? JSONEncoder().encode(rows)) ?? Data())
        }
    }

    @objc func gpuPowerWatts(with reply: @escaping (NSNumber?) -> Void) {
        guard let watts = GPUEnergyRail.watts() else { return reply(nil) }
        reply(NSNumber(value: watts))
    }

    @objc func isAccessibilityAuthorized(with reply: @escaping (Bool) -> Void) {
        reply(AXIsProcessTrusted())
    }

    @objc func requestAccessibilityAuthorization() {
        let options: CFDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @objc func ensureAccessibilityAuthorization(_ promptIfNeeded: Bool, with reply: @escaping (Bool) -> Void) {
        if AXIsProcessTrusted() {
            reply(true)
            return
        }

        if promptIfNeeded {
            let options: CFDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            reply(AXIsProcessTrusted())
        }
    }
    
    private class KeyboardBrightnessClient {
        private static let keyboardID: UInt64 = 1
        private var clientInstance: NSObject?
        private let getSelector = NSSelectorFromString("brightnessForKeyboard:")
        private let setSelector = NSSelectorFromString("setBrightness:forKeyboard:")

        init() {
            var loaded = false
            let bundlePaths = [
                "/System/Library/PrivateFrameworks/CoreBrightness.framework",
                "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
            ]
            for path in bundlePaths where !loaded {
                if let bundle = Bundle(path: path) {
                    loaded = bundle.load()
                }
            }
            if loaded, let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type {
                clientInstance = cls.init()
            }
        }

        var isAvailable: Bool { clientInstance != nil }

        func currentBrightness() -> Float? {
            guard let clientInstance,
                  let fn: BrightnessGetter = methodIMP(on: clientInstance, selector: getSelector, as: BrightnessGetter.self)
            else { return nil }
            return fn(clientInstance, getSelector, Self.keyboardID)
        }

        func setBrightness(_ value: Float) -> Bool {
            guard let clientInstance,
                  let fn: BrightnessSetter = methodIMP(on: clientInstance, selector: setSelector, as: BrightnessSetter.self)
            else { return false }
            return fn(clientInstance, setSelector, value, Self.keyboardID).boolValue
        }

        private typealias BrightnessGetter = @convention(c) (NSObject, Selector, UInt64) -> Float
        private typealias BrightnessSetter = @convention(c) (NSObject, Selector, Float, UInt64) -> ObjCBool

        private func methodIMP<T>(on object: NSObject, selector: Selector, as type: T.Type) -> T? {
            guard let cls = object_getClass(object),
                  let method = class_getInstanceMethod(cls, selector)
            else { return nil }
            let imp = method_getImplementation(method)
            return unsafeBitCast(imp, to: type)
        }
    }

    private static let keyboardClient = KeyboardBrightnessClient()

    @objc func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.isAvailable)
    }

    @objc func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void) {
        reply(Self.keyboardClient.currentBrightness().map { NSNumber(value: $0) })
    }

    @objc func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.setBrightness(value))
    }
    // MARK: - Screen Brightness (moved from client app into helper)

    @objc func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        var b: Float = 0
        reply(displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) || ioServiceFor(displayID: CGMainDisplayID()) != nil)
    }

    @objc func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void) {
        var b: Float = 0
        if displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) {
            reply(NSNumber(value: b))
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            var level: Float = 0
            if IODisplayGetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, &level) == kIOReturnSuccess {
                IOObjectRelease(io)
                reply(NSNumber(value: level))
                return
            }
            IOObjectRelease(io)
        }
        reply(nil)
    }

    @objc func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        let clamped = max(0, min(1, value))
        if displayServicesSetBrightness(displayID: CGMainDisplayID(), value: clamped) {
            reply(true)
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            let ok = IODisplaySetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, clamped) == kIOReturnSuccess
            IOObjectRelease(io)
            reply(ok)
            return
        }
        reply(false)
    }

    // MARK: - Private helpers for DisplayServices / IOKit access
    private func displayServicesGetBrightness(displayID: CGDirectDisplayID, out: inout Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesGetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        var tmp: Float = 0
        let r = fn(displayID, &tmp)
        if r == 0 { out = tmp; return true }
        return false
    }

    private func displayServicesSetBrightness(displayID: CGDirectDisplayID, value: Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesSetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(displayID, value) == 0
    }

    private func ioServiceFor(displayID: CGDirectDisplayID) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == kIOReturnSuccess else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            let info = IODisplayCreateInfoDictionary(service, 0).takeRetainedValue() as NSDictionary
            if let vendorID = info[kDisplayVendorID] as? UInt32,
               let productID = info[kDisplayProductID] as? UInt32,
               vendorID == CGDisplayVendorNumber(displayID),
               productID == CGDisplayModelNumber(displayID) {
                return service
            }
            IOObjectRelease(service)
        }
        return nil
    }

    // MARK: - Helper handle for private framework
    private enum DisplayServicesHandle {
        static let handle: UnsafeMutableRawPointer? = {
            let paths = [
                "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                "/System/Library/PrivateFrameworks/DisplayServices.framework/Versions/Current/DisplayServices"
            ]
            for p in paths {
                if let h = dlopen(p, RTLD_LAZY) { return h }
            }
            return nil
        }()
    }
}
