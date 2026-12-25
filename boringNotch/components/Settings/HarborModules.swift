import Foundation

public struct HarborModuleInfo: Equatable, Sendable {
    public let id: String
    public let title: String
    public let capabilities: Set<String>
    public init(id: String, title: String, capabilities: Set<String>) {
        self.id = id; self.title = title; self.capabilities = capabilities
    }
}

@MainActor public protocol HarborModule: AnyObject {
    func start()
    func stop()
    func setVisible(_ visible: Bool)
}

/// Register task.cancel / observer removal closures at creation time.
@MainActor public final class HarborModuleLifetime {
    private var handlers: [() -> Void] = []
    private var ended = false
    public func onStop(_ cleanup: @escaping () -> Void) {
        if ended { cleanup() } else { handlers.append(cleanup) }
    }
    fileprivate func end() {
        guard !ended else { return }
        ended = true
        let pending = handlers; handlers.removeAll()
        for handler in pending.reversed() { handler() }
    }
}

@MainActor public struct HarborModuleDescriptor {
    public let info: HarborModuleInfo
    public let make: (HarborModuleLifetime, @escaping @MainActor () -> Void) -> any HarborModule
    public init(info: HarborModuleInfo, make: @escaping (HarborModuleLifetime, @escaping @MainActor () -> Void) -> any HarborModule) {
        self.info = info; self.make = make
    }
}

@MainActor public final class HarborModuleRegistry {
    private enum Phase { case creating, starting, live, stopping }
    @MainActor private final class Slot {
        let lifetime = HarborModuleLifetime()
        var phase = Phase.creating
        var cancelled = false
        var service: (any HarborModule)?
        var displays = Set<String>()
    }
    private let entries: [String: HarborModuleDescriptor]
    public let catalog: [HarborModuleInfo]
    public let duplicateIDs: Set<String>
    private var slots: [String: Slot] = [:]
    private var terminated = false
    public var onChange: ((String) -> Void)?
    public init(_ descriptors: [HarborModuleDescriptor]) {
        var map = [String: HarborModuleDescriptor](), info = [HarborModuleInfo](), duplicates = Set<String>()
        for d in descriptors {
            if map[d.info.id] != nil { duplicates.insert(d.info.id); continue }
            map[d.info.id] = d; info.append(d.info)
        }
        entries = map; catalog = info; duplicateIDs = duplicates
    }
    public var enabled: Set<String> { Set(slots.compactMap { $0.value.phase == .live && !$0.value.cancelled ? $0.key : nil }) }
    public func service(_ id: String) -> (any HarborModule)? {
        guard let s = slots[id], s.phase == .live, !s.cancelled else { return nil }; return s.service
    }
    // Synchronous transitions: disable wins within a transition. A new enable is
    // accepted only after teardown has returned. Shutdown permanently closes the host.
    public func enable(_ id: String) {
        guard !terminated, slots[id] == nil, let d = entries[id] else { return }
        let s = Slot()
        slots[id] = s
        s.service = d.make(s.lifetime) { [weak self, weak s] in
            guard let self, let s, !self.terminated, !s.cancelled,
                  self.slots[id] === s, s.phase == .live else { return }
            self.onChange?(id)
        }
        if !s.cancelled { s.phase = .starting; s.service?.start() }
        if s.cancelled { teardown(id, s) } else { s.phase = .live }
    }
    private func teardown(_ id: String, _ s: Slot) {
        s.phase = .stopping; s.cancelled = true
        s.lifetime.end(); s.service?.stop()
        slots.removeValue(forKey: id)
    }
    public func disable(_ id: String) {
        guard let s = slots[id], !s.cancelled else { return }
        s.cancelled = true
        if s.phase == .live { teardown(id,s) }
    }
    public func shutdown() {
        terminated = true
        for id in Array(slots.keys) { disable(id) }
    }
    public func show(_ id: String, display: String, visible: Bool) {
        guard let s = slots[id], s.phase == .live, !s.cancelled else { return }
        let was = !s.displays.isEmpty
        if visible { s.displays.insert(display) } else { s.displays.remove(display) }
        if was != !s.displays.isEmpty { s.service?.setVisible(!s.displays.isEmpty) }
    }
}

@MainActor public final class HarborStopwatch: HarborModule {
    public static let id = "local.stopwatch"
    public static func descriptor() -> HarborModuleDescriptor {
        HarborModuleDescriptor(info: .init(id: id, title: "秒表", capabilities: [])) { _, publish in
            let clock = ContinuousClock(), origin = clock.now
            return HarborStopwatch(now: { origin.duration(to: clock.now) }, publish: publish)
        }
    }
    private let now: () -> Duration
    private let publish: () -> Void
    private var active = false
    public private(set) var visible = false
    private var accumulated = Duration.zero
    private var began: Duration?
    public init(now: @escaping () -> Duration, publish: @escaping () -> Void) {
        self.now = now; self.publish = publish
    }
    public func start() { active = true }
    public func stop() { active = false; visible = false; began = nil; accumulated = .zero }
    public func setVisible(_ v: Bool) { visible = active && v }
    public var needsVisibleTicks: Bool { visible && began != nil }
    private static let ceiling = Duration.seconds(Int64.max)
    private var last = Duration.zero
    private func sample() -> Duration {
        last = max(last, min(now(), Self.ceiling)); return last
    }
    public var elapsed: Duration {
        guard let began else { return accumulated }
        return accumulated + min(Self.ceiling - accumulated, sample() - began)
    }
    public func resume() { guard active, began == nil else { return }; began = sample(); publish() }
    public func pause() { guard active, began != nil else { return }; accumulated = elapsed; began = nil; publish() }
    public func reset() { guard active else { return }; accumulated = .zero; began = nil; publish() }
}
