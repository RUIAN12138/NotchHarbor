//
//  ShelfStateViewModel.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-09.

import Foundation
import AppKit

struct ShelfDepositEvent: Equatable, Identifiable {
    let id: UUID
    let addedCount: Int
    let duplicateCount: Int
    let totalCount: Int
    let primaryName: String

    var alreadyPresentOnly: Bool { addedCount == 0 && duplicateCount > 0 }
}

@MainActor
final class ShelfStateViewModel: ObservableObject {
    static let shared = ShelfStateViewModel()

    @Published private(set) var items: [ShelfItem] = [] {
        didSet {
            sortedItemsCache = nil
            // Pending refreshes belong to the exact file bookmark version.
            // Invalidate before another version (or a removed item) can return.
            if !pendingBookmarkUpdates.isEmpty {
                pendingBookmarkUpdates = pendingBookmarkUpdates.filter { id, update in
                    items.contains { $0.id == id && $0.kind == .file(bookmark: update.expected) }
                }
            }
            ShelfPersistenceService.shared.save(items)
            // The file-focus prompt only lives while the shelf still holds a
            // file. Text/link items do not keep it alive.
            if !hasFileItems {
                if filePriorityActive { emptyShelfFallbackPending = true }
                filePriorityActive = false
            }
        }
    }

    @Published private(set) var isLoading: Bool = false
    @Published private(set) var lastDepositEvent: ShelfDepositEvent? = nil
    private var pendingLoads = 0

    /// Process-local hint set when a newly dropped file is actually appended.
    /// ContentView reads it on open so a fresh file opens the shelf ahead of
    /// the usual agent/timer/music routes. It is never persisted and clears as
    /// soon as the shelf has no file left.
    @Published private(set) var filePriorityActive: Bool = false

    /// Set when the last file that held the shelf priority is removed. The next
    /// open can leave an empty remembered shelf without disturbing a shelf the
    /// user selected on their own.
    @Published private(set) var emptyShelfFallbackPending: Bool = false

    var isEmpty: Bool { items.isEmpty }

    /// Reads and clears the one-shot empty-shelf fallback.
    func consumeEmptyShelfFallback() -> Bool {
        guard emptyShelfFallbackPending else { return false }
        emptyShelfFallbackPending = false
        return true
    }

    var hasFileItems: Bool {
        items.contains {
            if case .file = $0.kind { return true }
            return false
        }
    }

    // Queue for deferred bookmark updates to avoid publishing during view updates
    private struct BookmarkRefresh {
        let expected: Data
        let refreshed: Data
    }
    private var pendingBookmarkUpdates: [ShelfItem.ID: BookmarkRefresh] = [:]
    private var updateTask: Task<Void, Never>?

    private init() {
        items = ShelfPersistenceService.shared.load()
    }


    func add(_ newItems: [ShelfItem], announceDeposit: Bool = true) {
        guard !newItems.isEmpty else { return }
        var merged = items
        // Deduplicate by identityKey while preserving order (existing first)
        var indexByKey: [String: Int] = [:]
        for (idx, existing) in merged.enumerated() {
            indexByKey[existing.identityKey] = idx
        }
        var appendedFile = false
        var addedCount = 0
        var duplicateCount = 0
        let now = Date()
        for it in newItems {
            let key = it.identityKey
            if let existingIndex = indexByKey[key] {
                duplicateCount += 1
                merged[existingIndex].lastUsedAt = now
                // A manual drop promotes an existing staged file. Copying an
                // already permanent item must never put it on the expiry clock.
                if merged[existingIndex].isStaged {
                    merged[existingIndex].stagedAt = it.stagedAt
                }
            } else {
                indexByKey[key] = merged.count
                merged.append(it)
                addedCount += 1
                if case .file = it.kind { appendedFile = true }
            }
        }
        items = merged
        // Duplicates, text, links and failed drops never raise this flag.
        if appendedFile && hasFileItems {
            filePriorityActive = true
            emptyShelfFallbackPending = false
        }
        if announceDeposit {
            let firstName = newItems.first?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let primaryName = firstName.isEmpty ? "文件" : firstName
            lastDepositEvent = ShelfDepositEvent(
                id: UUID(),
                addedCount: addedCount,
                duplicateCount: duplicateCount,
                totalCount: newItems.count,
                primaryName: primaryName
            )
        }
    }

    /// Display order: most recently used first. Ties keep their stored order,
    /// so nothing shuffles on its own.
    private var sortedItemsCache: [ShelfItem]?
    var sortedItems: [ShelfItem] {
        guard items.count > 1 else { return items }
        if let cached = sortedItemsCache { return cached }
        let sorted = items.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.usageDate != rhs.element.usageDate {
                    return lhs.element.usageDate > rhs.element.usageDate
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        sortedItemsCache = sorted
        return sorted
    }

    var stagedItems: [ShelfItem] { items.filter(\.isStaged) }
    var hasStagedItems: Bool { items.contains { $0.isStaged } }

    /// Records a real use, which is what moves an item to the front.
    func touch(_ item: ShelfItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].lastUsedAt = Date()
    }

    /// One-tap cleanup of everything the clipboard watcher staged. Hand-dropped
    /// items are deliberately left alone.
    func clearStaged(removingFromDisk: Bool = false) {
        guard hasStagedItems else { return }
        if removingFromDisk { stagedItems.forEach { $0.cleanupStoredData() } }
        items.removeAll { $0.isStaged }
    }

    /// Drop only expired clipboard references, in one persistence write.
    /// Files on the user's disk, including manually deposited copies, stay put.
    func expireStaged(through cutoff: Date) {
        guard items.contains(where: { ($0.stagedAt ?? .distantFuture) <= cutoff }) else { return }
        items.removeAll { ($0.stagedAt ?? .distantFuture) <= cutoff }
    }

    func remove(_ item: ShelfItem) {
        item.cleanupStoredData()
        items.removeAll { $0.id == item.id }
    }

    func remove(_ itemsToRemove: [ShelfItem]) {
        guard !itemsToRemove.isEmpty else { return }
        let ids = Set(itemsToRemove.map(\.id))
        for item in itemsToRemove {
            item.cleanupStoredData()
        }
        items.removeAll { ids.contains($0.id) }
    }

    func updateBookmark(for item: ShelfItem, bookmark: Data) {
        guard case .file(let expected) = item.kind else { return }
        applyBookmarkRefresh(id: item.id, expected: expected, refreshed: bookmark)
    }

    private func applyBookmarkRefresh(id: ShelfItem.ID, expected: Data, refreshed: Data) {
        guard expected != refreshed,
              let idx = items.firstIndex(where: { $0.id == id }),
              items[idx].kind == .file(bookmark: expected) else { return }
        items[idx].kind = .file(bookmark: refreshed)
    }

    func renameFile(id: ShelfItem.ID, to name: String) throws -> ShelfItem {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..",
              !name.contains("/"), !name.contains(":"), !name.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .file(let data) = items[index].kind,
              let source = Bookmark(data: data).resolveURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard source.lastPathComponent != name else { return items[index] }
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        try source.accessSecurityScopedResource { source in
            try FileManager.default.moveItem(at: source, to: destination)
            do {
                let data = try Bookmark(url: destination).data
                pendingBookmarkUpdates.removeValue(forKey: id)
                items[index].kind = .file(bookmark: data)
            } catch {
                // An open bookmark can still track the same file after a rename.
                let moved = Bookmark(data: data).resolve()
                if moved.url?.standardizedFileURL.path == destination.standardizedFileURL.path {
                    pendingBookmarkUpdates.removeValue(forKey: id)
                    items[index].kind = .file(bookmark: moved.refreshedData ?? data)
                } else {
                    try FileManager.default.moveItem(at: destination, to: source)
                    throw error
                }
            }
        }
        return items[index]
    }

    private func scheduleDeferredBookmarkUpdate(for item: ShelfItem, bookmark: Data) {
        guard case .file(let expected) = item.kind, expected != bookmark,
              items.contains(where: { $0.id == item.id && $0.kind == .file(bookmark: expected) }) else { return }
        pendingBookmarkUpdates[item.id] = BookmarkRefresh(expected: expected, refreshed: bookmark)
        scheduleBookmarkDrainIfNeeded()
    }

    /// Keep one deferred drain. A view refreshing another file need not cancel
    /// a scheduled drain; the most recent refresh for the same version wins.
    private func scheduleBookmarkDrainIfNeeded() {
        guard updateTask == nil, !pendingBookmarkUpdates.isEmpty else { return }
        updateTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            // Take only the keys, not stale copies of their updates: writing
            // one item can invalidate another queued refresh.
            for itemID in Array(self.pendingBookmarkUpdates.keys) {
                guard let update = self.pendingBookmarkUpdates.removeValue(forKey: itemID) else { continue }
                self.applyBookmarkRefresh(id: itemID, expected: update.expected, refreshed: update.refreshed)
            }
            self.updateTask = nil
            // Synchronous observers may have enqueued an additional item.
            self.scheduleBookmarkDrainIfNeeded()
        }
    }


    func load(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        beginLoading()
        Task { [weak self] in
            let dropped = await ShelfDropService.items(from: providers)
            guard let self else { return }
            self.add(dropped)
            self.endLoading()
        }
    }

    func beginLoading() {
        pendingLoads += 1
        if !isLoading { isLoading = true }
    }

    func endLoading() {
        guard pendingLoads > 0 else { return }
        pendingLoads -= 1
        if pendingLoads == 0 { isLoading = false }
    }

    func cleanupInvalidItems() {
        Task { [weak self] in
            guard let self else { return }
            var invalid: [ShelfItem.ID: Data] = [:]
            for item in self.items {
                guard case .file(let data) = item.kind else { continue }
                if !(await Bookmark(data: data).validate()) { invalid[item.id] = data }
            }
            // Validation can suspend while the user adds a file or refreshes a
            // bookmark. Only remove the exact item version we validated.
            let removed = self.items.filter { item in
                guard case .file(let data) = item.kind else { return false }
                return invalid[item.id] == data
            }
            guard !removed.isEmpty else { return }
            let removedIDs = Set(removed.map(\.id))
            removed.forEach { $0.cleanupStoredData() }
            self.items.removeAll { removedIDs.contains($0.id) }
        }
    }


    func resolveFileURL(for item: ShelfItem) -> URL? {
        guard case .file(let bookmarkData) = item.kind else { return nil }
        let bookmark = Bookmark(data: bookmarkData)
        let result = bookmark.resolve()
        if let refreshed = result.refreshedData, refreshed != bookmarkData {
            NSLog("Bookmark for \(item) stale; refreshing")
            scheduleDeferredBookmarkUpdate(for: item, bookmark: refreshed)
        }
        return result.url
    }

    func resolveAndUpdateBookmark(for item: ShelfItem) -> URL? {
        guard case .file(let bookmarkData) = item.kind else { return nil }
        let bookmark = Bookmark(data: bookmarkData)
        let result = bookmark.resolve()
        if let refreshed = result.refreshedData, refreshed != bookmarkData {
            NSLog("Bookmark for \(item) stale; refreshing")
            updateBookmark(for: item, bookmark: refreshed)
        }
        return result.url
    }

    func resolveFileURLs(for items: [ShelfItem]) -> [URL] {
        var urls: [URL] = []
        for it in items {
            if let u = resolveFileURL(for: it) { urls.append(u) }
        }
        return urls
    }
}
