//
//  ClipboardShelfBridge.swift
//  boringNotch
//
//  Watches the general pasteboard and, when Finder puts file URLs on it,
//  stages them on the shelf. Each staged file expires after a user-chosen
//  number of minutes, so a day of copying doesn't pile up.
//

import AppKit
import Combine
import Defaults
import os

@MainActor
final class ClipboardShelfBridge {
    static let shared = ClipboardShelfBridge()

    private let log = Logger(subsystem: "com.notchharbor.app", category: "shelf.clipboard")
    private var observations = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var expiryTimer: Timer?
    private var lastChangeCount = 0
    private var bookmarkTask: Task<Void, Never>?
    private var generation = 0

    private init() {}

    func start() {
        guard observations.isEmpty else { return }
        Publishers.CombineLatest3(
            Defaults.publisher(.boringShelf).map(\.newValue),
            Defaults.publisher(.clipboardShelfEnabled).map(\.newValue),
            ClipboardHistoryStore.shared.$isPaused
        )
        .map { $0 && $1 && !$2 }
        .removeDuplicates()
        .receive(on: RunLoop.main)
        .sink { [weak self] enabled in self?.setWatching(enabled) }
        .store(in: &observations)

        // Rebuild from persisted dates after relaunch, re-copy and lifetime changes.
        Publishers.CombineLatest(
            ShelfStateViewModel.shared.$items.map { $0.compactMap(\.stagedAt).min() }.removeDuplicates(),
            Defaults.publisher(.clipboardShelfLifetimeMinutes).map(\.newValue).removeDuplicates()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.scheduleNextExpiry() }
        .store(in: &observations)
    }

    func stop() {
        observations.removeAll()
        setWatching(false)
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    private var mayStage: Bool {
        Defaults[.boringShelf] && Defaults[.clipboardShelfEnabled] && !ClipboardHistoryStore.shared.isPaused
    }

    private func setWatching(_ enabled: Bool) {
        generation &+= 1
        bookmarkTask?.cancel()
        bookmarkTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        guard enabled, mayStage else { return }
        // Never import the contents copied while the feature was off or locked.
        lastChangeCount = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func poll() {
        guard bookmarkTask == nil, mayStage else { return }
        let pasteboard = NSPasteboard.general
        let change = pasteboard.changeCount
        guard change != lastChangeCount else { return }
        lastChangeCount = change
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty, pasteboard.changeCount == change else { return }

        let stamp = Date()
        let worker = Task.detached(priority: .utility) {
            var bookmarks: [Data] = []
            for url in urls {
                if Task.isCancelled { break }
                if let bookmark = try? Bookmark(url: url) { bookmarks.append(bookmark.data) }
            }
            return bookmarks
        }
        bookmarkTask = Task { @MainActor [weak self, generation] in
            let data = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard let self, generation == self.generation else { return }
            self.bookmarkTask = nil
            guard !Task.isCancelled, self.mayStage, !data.isEmpty else { return }
            let staged = data.map {
                ShelfItem(kind: .file(bookmark: $0), isTemporary: false, lastUsedAt: stamp, stagedAt: stamp)
            }
            ShelfStateViewModel.shared.add(staged, announceDeposit: false)
            self.log.info("clipboard staged \(staged.count, privacy: .public) file(s)")
        }
    }

    private func scheduleNextExpiry() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        let shelf = ShelfStateViewModel.shared
        let lifetime = TimeInterval(min(240, max(1, Defaults[.clipboardShelfLifetimeMinutes])) * 60)
        let now = Date()
        shelf.expireStaged(through: now.addingTimeInterval(-lifetime))
        guard let earliest = shelf.items.compactMap(\.stagedAt).min() else { return }
        let timer = Timer(fire: earliest.addingTimeInterval(lifetime), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleNextExpiry() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }
}
