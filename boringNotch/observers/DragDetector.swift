//
//  DragDetector.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-20.
//

import Cocoa

enum ShelfFileDrag {
    static let legacyFileNames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, legacyFileNames]

    static func containsFiles(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: types) != nil
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let files = urls.compactMap { url -> URL? in
            guard url.isFileURL else { return nil }
            let normalized = (url as NSURL).filePathURL ?? url
            return normalized.path.hasPrefix("/") ? normalized : nil
        }
        if !files.isEmpty { return files }
        let filenames = pasteboard.propertyList(forType: legacyFileNames) as? [String] ?? []
        return filenames.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
    }
}

final class DragDetector {

    var onFileDragChanged: ((Bool) -> Void)?
    private var mouseDownMonitor: Any?
    private var mouseDraggedMonitor: Any?
    private var mouseUpMonitor: Any?
    private let dragPasteboard = NSPasteboard(name: .drag)
    private var initialChangeCount: Int?
    private(set) var fileDragActive = false

    private func endDrag() {
        initialChangeCount = nil
        guard fileDragActive else { return }
        fileDragActive = false
        onFileDragChanged?(false)
    }

    func startMonitoring() {
        stopMonitoring()

        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            guard let self else { return }
            // A mouse-up can be consumed by another app or a cancelled drag.
            self.endDrag()
            self.initialChangeCount = self.dragPasteboard.changeCount
        }

        mouseDraggedMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            // Once a file is classified, AppKit routes position changes to the
            // destination window. No pasteboard IPC or actor hops on each move.
            guard let self, !self.fileDragActive, let initial = self.initialChangeCount,
                  self.dragPasteboard.changeCount != initial,
                  ShelfFileDrag.containsFiles(self.dragPasteboard) else { return }
            self.fileDragActive = true
            self.onFileDragChanged?(true)
        }

        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.endDrag()
        }
    }

    func stopMonitoring() {
        [mouseDownMonitor, mouseDraggedMonitor, mouseUpMonitor].forEach { monitor in
            if let monitor = monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
        mouseDownMonitor = nil
        mouseDraggedMonitor = nil
        mouseUpMonitor = nil
        endDrag()
    }

    deinit {
        stopMonitoring()
    }
}
