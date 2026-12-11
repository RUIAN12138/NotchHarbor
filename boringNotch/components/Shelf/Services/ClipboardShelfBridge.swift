//
//  ClipboardShelfBridge.swift
//  boringNotch
//
//  Watches the general pasteboard and, when Finder puts file URLs on it,
//  stages them on the shelf. Each staged file expires after a user-chosen
//  number of minutes, so a day of copying doesn't pile up.
//

import AppKit
import Defaults
import os

@MainActor
final class ClipboardShelfBridge {
    static let shared = ClipboardShelfBridge()

    private let log = Logger(subsystem: "com.notchharbor.app", category: "shelf.clipboard")
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    /// Expiry countdowns keyed by the shelf item's identity, so a re-copy
    /// restarts the clock instead of stacking two removals on one file.
    private var expiryTasks: [String: Task<Void, Never>] = [:]

    private init() {}

    func start() {
        guard timer == nil else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        log.info("clipboard shelf watch started")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for task in expiryTasks.values { task.cancel() }
        expiryTasks.removeAll()
    }

    private func poll() {
        guard Defaults[.clipboardShelfEnabled], Defaults[.boringShelf] else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else { return }

        let staged = urls.compactMap { url -> ShelfItem? in
            guard FileManager.default.fileExists(atPath: url.path),
                  let bookmark = try? Bookmark(url: url) else { return nil }
            return ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: false,
                             lastUsedAt: Date(), stagedAt: Date())
        }
        guard !staged.isEmpty else { return }
        ShelfStateViewModel.shared.add(staged)
        for item in staged {
            scheduleExpiry(identityKey: item.identityKey)
        }
        log.info("clipboard staged \(staged.count, privacy: .public) file(s), lifetime=\(Defaults[.clipboardShelfLifetimeMinutes], privacy: .public)min")
    }

    private func scheduleExpiry(identityKey: String) {
        expiryTasks[identityKey]?.cancel()
        let minutes = max(1, Defaults[.clipboardShelfLifetimeMinutes])
        expiryTasks[identityKey] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self else { return }
            self.expire(identityKey: identityKey)
        }
    }

    private func expire(identityKey: String) {
        expiryTasks[identityKey] = nil
        guard let item = ShelfStateViewModel.shared.items.first(where: { $0.identityKey == identityKey }) else { return }
        ShelfStateViewModel.shared.remove(item)
        log.info("clipboard staged file expired")
    }
}
