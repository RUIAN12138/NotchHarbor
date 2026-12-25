//
//  NSScreen+UUID.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-21.
//

import AppKit
import CoreGraphics

extension NSScreen {
    /// AppKit's actual primary (menu-bar / origin) display. Unlike `NSScreen.main`,
    /// this does not jump to whichever display holds the focused key window.
    @MainActor static var primaryDisplay: NSScreen? {
        NSScreen.screens.first ?? NSScreen.main
    }

    /// Resolves the screen containing `point`, including half-open outer edges/corners
    /// (`maxX` / `maxY`) on multi-display topologies within a tight tolerance.
    @MainActor static func screen(containing point: NSPoint, edgeTolerance: CGFloat = 4) -> NSScreen? {
        let screens = NSScreen.screens
        if let exact = screens.first(where: { $0.frame.contains(point) }) {
            return exact
        }
        var best: (screen: NSScreen, distance: CGFloat)?
        for screen in screens {
            let f = screen.frame
            let dx = max(f.minX - point.x, 0, point.x - f.maxX)
            let dy = max(f.minY - point.y, 0, point.y - f.maxY)
            let dist = hypot(dx, dy)
            if dist <= edgeTolerance, best == nil || dist < best!.distance {
                best = (screen, dist)
            }
        }
        return best?.screen
    }

    var isPrimaryDisplay: Bool {
        guard let first = NSScreen.screens.first else { return false }
        if let uuid = displayUUID, let firstUUID = first.displayUUID {
            return uuid == firstUUID
        }
        return self == first
    }

    var hasNotch: Bool {
        safeAreaInsets.top > 0
    }

    var logicalResolutionLabel: String {
        "\(Int(frame.width.rounded()))×\(Int(frame.height.rounded()))"
    }

    /// Actual menu-bar thickness on this screen in AppKit points.
    /// When macOS "Displays have separate Spaces" is off, secondary displays can
    /// report `frame.maxY == visibleFrame.maxY` even while WindowServer still
    /// draws a menu bar at `kCGMainMenuWindowLevel` (layer 24).
    @MainActor var effectiveMenuBarHeight: CGFloat {
        let reported = max(0, frame.maxY - visibleFrame.maxY)
        if reported > 0 { return reported }
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return 0
        }
        let displayBounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        for entry in windowList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == menuBarLevel,
                  let owner = entry[kCGWindowOwnerName as String] as? String, owner == "Window Server",
                  let name = entry[kCGWindowName as String] as? String, name == "Menubar",
                  let dict = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = dict["X"] as? CGFloat,
                  let y = dict["Y"] as? CGFloat,
                  let w = dict["Width"] as? CGFloat,
                  let h = dict["Height"] as? CGFloat,
                  h > 0, h <= 64 else {
                continue
            }
            let rect = CGRect(x: x, y: y, width: w, height: h)
            if abs(rect.minX - displayBounds.minX) <= 4
                && abs(rect.minY - displayBounds.minY) <= 4
                && rect.width >= displayBounds.width * 0.5 {
                return h
            }
        }
        return 0
    }

    /// Returns a persistent UUID for this display
    var displayUUID: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(number.uint32Value)
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else {
            return nil
        }
        let uuidString = CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
        return uuidString
    }
    
    /// Find a screen by its UUID
    @MainActor static func screen(withUUID uuid: String) -> NSScreen? {
        return NSScreenUUIDCache.shared.screen(forUUID: uuid)
    }
    
    /// Get UUID to NSScreen mapping for all screens
    @MainActor static var screensByUUID: [String: NSScreen] {
        return NSScreenUUIDCache.shared.allScreens
    }
}

/// Cache for UUID to NSScreen mappings to avoid repeated lookups
@MainActor
final class NSScreenUUIDCache {
    static let shared = NSScreenUUIDCache()
    
    private var cache: [String: NSScreen] = [:]
    private var observer: Any?
    
    private init() {
        rebuildCache()
        setupObserver()
    }
    
    deinit {
        if let observer = observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    private func setupObserver() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildCache()
            }
        }
    }
    
    private func rebuildCache() {
        var newCache: [String: NSScreen] = [:]
        
        for screen in NSScreen.screens {
            if let uuid = screen.displayUUID {
                newCache[uuid] = screen
            }
        }
        
        cache = newCache
    }
    
    func screen(forUUID uuid: String) -> NSScreen? {
        return cache[uuid]
    }
    
    var allScreens: [String: NSScreen] {
        return cache
    }
}
