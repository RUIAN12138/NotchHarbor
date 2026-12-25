//
//  NSItemProvider+LoadHelpers.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//


import AppKit
import Foundation
import UniformTypeIdentifiers

extension NSItemProvider {
    
    func extractItem() async -> URL? {
        return await loadFileURL(typeIdentifier: UTType.item.identifier)
    }

    
    /// Detects if this is a file dragged from the filesystem.
    /// Prefers `loadObject(ofClass: URL.self)` so AppKit preserves any attached
    /// App Sandbox security-scoped extension token and resolves file reference URLs.
    func extractFileURL() async -> URL? {
        if canLoadObject(ofClass: URL.self) {
            let loaded: URL? = await withCheckedContinuation { cont in
                _ = self.loadObject(ofClass: URL.self) { url, _ in
                    if let url, url.isFileURL {
                        cont.resume(returning: (url as NSURL).filePathURL ?? url)
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
            if let loaded { return loaded }
        }
        if hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await loadFileURL(typeIdentifier: UTType.fileURL.identifier)
        }
        return nil
    }

    /// Fallback for file promises or sandbox-restricted providers: copies the
    /// represented file into TemporaryFileStorageService so the drop succeeds.
    func loadPromisedFileCopy() async -> URL? {
        let candidateTypes: [String] = [
            UTType.fileURL.identifier,
            UTType.item.identifier,
            UTType.data.identifier,
        ]
        guard let typeID = candidateTypes.first(where: { hasItemConformingToTypeIdentifier($0) }) else {
            return nil
        }
        let existingSuggestedName = self.suggestedName
        let copiedData: (Data, String?)? = await withCheckedContinuation { cont in
            loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                guard let url, let data = try? Data(contentsOf: url) else {
                    cont.resume(returning: nil)
                    return
                }
                let name = existingSuggestedName ?? url.lastPathComponent
                cont.resume(returning: (data, name))
            }
        }
        guard let (data, name) = copiedData else { return nil }
        return await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: name))
    }
    
    /// Loads raw data for the given type identifier
    func loadData() async -> Data? {
        NSLog(String(describing: self.registeredTypeIdentifiers))
        guard hasItemConformingToTypeIdentifier(UTType.data.identifier) else { return nil }
        let existingSuggestedName = self.suggestedName
        let loaded: (Data, String?)? = await withCheckedContinuation { (cont: CheckedContinuation<(Data, String?)?, Never>) in
            loadItem(forTypeIdentifier: UTType.data.identifier, options: nil) { item, error in
                if let error = error {
                    print("Error loading data for type \(UTType.data.identifier): \(error.localizedDescription)")
                    cont.resume(returning: nil)
                    return
                }
                if let url = item as? URL, let data = try? Data(contentsOf: url) {
                    if !url.absoluteString.contains("com.apple.SwiftUI.filePromises") {
                        cont.resume(returning: nil)
                        return
                    }
                    let inferredName = existingSuggestedName ?? url.lastPathComponent
                    
                    let fileManager = FileManager.default
                    let folderURL = url.deletingLastPathComponent()

                    do {
                        // Delete the file first
                        try fileManager.removeItem(at: url)
                        print("Deleted file: \(url.path)")

                        // Check folder contents
                        let contents = try fileManager.contentsOfDirectory(atPath: folderURL.path)
                        if contents.isEmpty {
                            try fileManager.removeItem(at: folderURL)
                            print("Folder was empty, deleted folder: \(folderURL.path)")
                        } else {
                            print("Folder not deleted — it still contains \(contents.count) item(s).")
                        }

                    } catch {
                        print("Error: \(error.localizedDescription)")
                    }
                    
                    cont.resume(returning: (data, inferredName))
                } else if let data = item as? Data {
                    cont.resume(returning: (data, existingSuggestedName))
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
        guard let (data, inferredName) = loaded else { return nil }
        if self.suggestedName == nil, let inferredName {
            self.suggestedName = inferredName
        }
        return data
    }

    /// Attempts to extract a URL (web link) from the provider
    func extractURL() async -> URL? {
        if self.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadURL(typeIdentifier: UTType.url.identifier) {
                //Validate URL
                guard url.scheme != nil else { return nil }
                return url
            }
        }

        return nil
    }

    func extractText() async -> String? {
        let textTypes = [UTType.utf8PlainText.identifier, UTType.plainText.identifier]

        for typeIdentifier in textTypes where self.hasItemConformingToTypeIdentifier(typeIdentifier) {
            if let text = await loadText(typeIdentifier: typeIdentifier) {
                return text
            }
        }

        return nil
    }

    /// Loads a file URL from the provider for the given type identifier.
    func loadFileURL(typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if let error = error {
                    print("❌ Error loading item for type \(typeIdentifier): \(error.localizedDescription)")
                    cont.resume(returning: nil)
                    return
                }
                var resolvedURL: URL?
                if let url = item as? URL {
                    // Direct URL provided (retains security scope when present)
                    resolvedURL = (url as NSURL).filePathURL ?? url
                } else if let data = item as? Data {
                    // An explicitly advertised raw absolute path cannot contain
                    // NUL. Reject it before either URL initializer or fallback.
                    if typeIdentifier == UTType.fileURL.identifier, data.contains(0),
                       let rawPath = String(data: data, encoding: .utf8), rawPath.hasPrefix("/") {
                        cont.resume(returning: nil)
                        return
                    }
                    // Prefer NSURL(dataRepresentation:relativeTo:) so file reference URLs
                    // (`file:///.file/id=...`) and sandbox tokens stay intact.
                    if let nsurl = NSURL(dataRepresentation: data, relativeTo: nil) as URL?, nsurl.isFileURL {
                        resolvedURL = (nsurl as NSURL).filePathURL ?? nsurl
                    }
                    if resolvedURL == nil, let string = String(data: data, encoding: .utf8) {
                        if typeIdentifier == UTType.fileURL.identifier, string.hasPrefix("/") {
                            resolvedURL = URL(fileURLWithPath: string)
                        } else if let url = URL(string: string) {
                            resolvedURL = (url as NSURL).filePathURL ?? url
                        } else if string.hasPrefix("/") {
                            resolvedURL = URL(fileURLWithPath: string)
                        }
                    }
                    if resolvedURL == nil {
                        let bookmark = Bookmark(data: data)
                        resolvedURL = bookmark.resolveURL()
                    }
                } else if let string = item as? String {
                    // A raw absolute path in a file-URL representation is not
                    // a relative URL, even if URL(string:) accepts it.
                    if typeIdentifier == UTType.fileURL.identifier, string.hasPrefix("/") {
                        guard !string.utf8.contains(0) else {
                            cont.resume(returning: nil)
                            return
                        }
                        resolvedURL = URL(fileURLWithPath: string)
                    } else if let url = URL(string: string) {
                        resolvedURL = (url as NSURL).filePathURL ?? url
                    } else if string.hasPrefix("/") {
                        resolvedURL = URL(fileURLWithPath: string)
                    }
                }
                cont.resume(returning: resolvedURL)
            }
        }
    }

    /// Loads a URL from the provider for the given type identifier.
    func loadURL(typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if error != nil {
                    cont.resume(returning: nil)
                    return
                }

                if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let data = item as? Data {
                    if let string = String(data: data, encoding: .utf8) {
                        if let url = URL(string: string) {
                            cont.resume(returning: url)
                            return
                        } else if string.hasPrefix("/") {
                            cont.resume(returning: URL(fileURLWithPath: string))
                            return
                        }
                    }
                    cont.resume(returning: nil)
                } else if let string = item as? String {
                    if let url = URL(string: string) {
                        cont.resume(returning: url)
                    } else if string.hasPrefix("/") {
                        cont.resume(returning: URL(fileURLWithPath: string))
                    } else {
                        cont.resume(returning: nil)
                    }
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Loads text from the provider for the given type identifier.
    func loadText(typeIdentifier: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if error != nil {
                    cont.resume(returning: nil)
                    return
                }

                if let string = item as? String {
                    cont.resume(returning: string)
                } else if let data = item as? Data,
                          let string = String(data: data, encoding: .utf8) {
                    cont.resume(returning: string)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}
