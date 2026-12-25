//
//  Bookmark.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-08.
//

import Foundation
import AppKit

struct Bookmark: Sendable, Equatable, Codable {
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(url: URL) throws {
        let resolved = (url as NSURL).filePathURL ?? url
        guard resolved.isFileURL, FileManager.default.fileExists(atPath: resolved.path) else {
            throw NSError(domain: "Bookmark", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not a valid file URL or file does not exist at \(resolved.path)"])
        }
        let optionCandidates: [URL.BookmarkCreationOptions] = [
            [.withSecurityScope],
            [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            [],
        ]
        var lastError: Error?
        for options in optionCandidates {
            do {
                let bookmark = try resolved.bookmarkData(
                    options: options,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                self.data = bookmark
                return
            } catch {
                lastError = error
            }
        }
        let error = lastError ?? NSError(domain: "Bookmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unable to create bookmark for \(resolved.path)"])
        throw error
    }

    func resolve() -> (url: URL?, refreshedData: Data?) {
        guard !data.isEmpty else { return (nil, nil) }
        var isStale = false
        let resolveOptions: [URL.BookmarkResolutionOptions] = [
            [.withSecurityScope],
            [],
        ]
        for options in resolveOptions {
            do {
                let url = try URL(
                    resolvingBookmarkData: data,
                    options: options,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                if isStale, let refreshed = try? Bookmark(url: url).data {
                    return (url, refreshed)
                }
                return (url, nil)
            } catch {
                continue
            }
        }
        NSLog("❌ Failed to resolve bookmark")
        return (nil, nil)
    }

    func resolveURL() -> URL? {
        return resolve().url
    }

    
    static func update(in items: inout [ShelfItem], for item: ShelfItem, newBookmark: Data) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard case .file = items[idx].kind else { return }
        items[idx].kind = ShelfItemKind.file(bookmark: newBookmark)
    }

    func validate() async -> Bool {
        let (url, _) = resolve()
        guard let url = url else { return false }
        return url.accessSecurityScopedResource { url in
            FileManager.default.fileExists(atPath: url.path)
        }
    }

    func withAccess<T: Sendable>(_ block: @Sendable (URL) async throws -> T) async rethrows -> T? {
        let url = resolveURL()
        guard let url = url else { return nil }
        return try await url.accessSecurityScopedResource { url in
            try await block(url)
        }
    }

    func withAccess<T>(_ block: (URL) throws -> T) rethrows -> T? {
        let url = resolveURL()
        guard let url = url else { return nil }
        return try url.accessSecurityScopedResource { url in
            try block(url)
        }
    }
}
