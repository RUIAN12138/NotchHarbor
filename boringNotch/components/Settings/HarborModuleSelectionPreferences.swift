import Foundation

/// Pure policy for the five audited, built-in, permission-free modules.
/// The host must supply its own storage adapter. Only canonical sorted IDs
/// are written; no module data, timestamps, configuration, or input values.
@MainActor public final class HarborModuleSelectionPreferences {
    public enum RestoreResult: Equatable, Sendable {
        case restored(Set<String>)
        /// A valid saved selection could not all be activated. No automatic
        /// storage write occurs. The previous IDs remain stored and may be
        /// retried next launch unless a later explicit toggle saves a new set.
        case restoreFailed(restored: Set<String>, failed: Set<String>)
        case alreadyRestored, storageUnavailable, closed
    }
    public enum RecordResult: Equatable, Sendable {
        case saved, unchanged, notApplicable, storageUnavailable
    }
    /// Adapter returns nil for absent or malformed value; throws if the value
    /// cannot safely be read. Read/write must be synchronous and non-reentrant.
    public struct Storage {
        fileprivate let load: @MainActor () throws -> [String]?
        fileprivate let save: @MainActor ([String]) throws -> Void
        public init(load: @escaping @MainActor () throws -> [String]?,
                    save: @escaping @MainActor ([String]) throws -> Void) {
            self.load = load; self.save = save
        }
    }
    private let storage: Storage
    private let allowed: Set<String> = [HarborStopwatch.id, HarborUnitConverter.id, HarborColorConverter.id, HarborRadixConverter.id, HarborTimestampConverter.id]
    private weak var registry: HarborModuleRegistry?
    private var restored = false
    private var closed = false
    private var busy = false
    private var canPersist = false
    private var selected = Set<String>()
    private var lastSaved = Set<String>()
    // An adapter may commit before throwing. After any save error the durable
    // state is unknown, even if the next selection equals the last success.
    private var hasUnconfirmedWrite = false
    /// Shared outcome for another window receiving .alreadyRestored; nil
    /// until the first attempt finishes (including synchronous reentry).
    public private(set) var lastRestoreResult: RestoreResult?

    public init(storage: Storage) { self.storage = storage }

    /// Strict property-list adapter boundary. A mixed array, scalar, dictionary,
    /// Data or any other type is malformed in its entirety (no partial import).
    public static func decodeStoredValue(_ raw: Any?) -> [String]? { raw as? [String] }

    /// Terminates preference policy without reading or writing storage. The
    /// host calls this before its normal registry shutdown, even if never restored.
    public func shutdown() { closed = true; registry = nil; selected.removeAll() }

    /// Run once before the first catalog presentation/explicit toggle, not on
    /// app termination. Host's activation closure should forward to its usual
    /// enable method (including visibility/revision), without recording a user
    /// toggle. Unknown, duplicate-descriptor, or permissioned IDs never activate.
    @discardableResult public func restore(into registry: HarborModuleRegistry,
                                          activate: (String) -> Void) -> RestoreResult {
        guard !closed else { return .closed }
        guard !restored else { return .alreadyRestored }
        restored = true; busy = true; self.registry = registry
        defer { busy = false }
        let loaded: [String]
        do { loaded = try storage.load() ?? [] }
        catch { return finishRestore(.storageUnavailable) }
        guard !closed else { return finishRestore(.closed) }
        let requested = Set(loaded).intersection(eligible(in: registry))
        lastSaved = requested
        canPersist = true
        for id in requested.sorted() {
            guard !closed else { return finishRestore(.closed) }; activate(id)
        }
        guard !closed else { return finishRestore(.closed) }
        selected = requested.intersection(registry.enabled)
        let failed = requested.subtracting(selected)
        return finishRestore(failed.isEmpty ? .restored(selected) : .restoreFailed(restored: selected, failed: failed))
    }

    private func finishRestore(_ result: RestoreResult) -> RestoreResult {
        lastRestoreResult = result
        return result
    }

    /// Call only after an explicit, successful user toggle on the bound registry.
    /// Do not call in module callbacks, restore, automatic enable/disable or
    /// app shutdown. A failed save can be retried by a subsequent explicit toggle.
    /// .storageUnavailable means this session's applied toggle has not been
    /// confirmed saved. The adapter may have written before reporting failure;
    /// next launch could restore either previous or newly requested selection.
    /// A later valid explicit toggle must retry even if it equals lastSaved.
    /// .saved only means the injected adapter returned successfully, not a
    /// physical disk-flush guarantee.
    @discardableResult public func recordExplicitToggle(id: String, enabled: Bool,
                                                         registry: HarborModuleRegistry) -> RecordResult {
        guard !closed, restored, !busy, self.registry === registry,
              eligible(in: registry).contains(id), registry.enabled.contains(id) == enabled
        else { return .notApplicable }
        guard canPersist else { return .storageUnavailable }
        if enabled { selected.insert(id) } else { selected.remove(id) }
        guard hasUnconfirmedWrite || selected != lastSaved else { return .unchanged }
        let snapshot = selected
        busy = true; defer { busy = false }
        do {
            try storage.save(snapshot.sorted())
            lastSaved = snapshot
            hasUnconfirmedWrite = false
            return .saved
        } catch {
            hasUnconfirmedWrite = true
            return .storageUnavailable
        }
    }

    private func eligible(in registry: HarborModuleRegistry) -> Set<String> {
        Set(registry.catalog.lazy.filter { $0.capabilities.isEmpty && self.allowed.contains($0.id) }.map(\.id))
            .subtracting(registry.duplicateIDs)
    }
}
