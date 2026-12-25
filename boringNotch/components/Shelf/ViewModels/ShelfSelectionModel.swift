//
//  ShelfSelectionModel.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-26.
//

import AppKit
import Combine
import Defaults
import Foundation

private let _shelfTypeAnchor: Bool = {
    _ = String(describing: ShelfItem.self)
    return true
}()

private final class WeakShelfItemViewBox {
    weak var view: NSView?
    init(_ view: NSView) { self.view = view }
}

@MainActor
final class ShelfSelectionModel: ObservableObject {
    static let shared = ShelfSelectionModel()

    enum SweepSelectionMode {
        case select
        case deselect
    }

    @Published private(set) var selectedIDs: Set<UUID> = []
    @Published private(set) var isSweepSelecting: Bool = false
    @Published private(set) var sweepAnchorID: UUID? = nil

    // Anchor for shift-range selection
    private var lastAnchorID: UUID? = nil
    private var sweepMode: SweepSelectionMode = .select
    private var sweepVisitedIDs: Set<UUID> = []
    // The same shelf item can be mounted in several display windows.
    // Within each window the latest registration still wins.
    private var registeredViews: [UUID: [ObjectIdentifier: WeakShelfItemViewBox]] = [:]

    func isSelected(_ id: UUID) -> Bool { selectedIDs.contains(id) }

    var hasSelection: Bool { !selectedIDs.isEmpty }

    var firstSelectedItem: ShelfItem? {
        guard let firstID = selectedIDs.first else { return nil }
        return ShelfStateViewModel.shared.items.first(where: { $0.id == firstID })
    }

    func selectedItems(in allItems: [ShelfItem]) -> [ShelfItem] {
        allItems.filter { selectedIDs.contains($0.id) }
    }

    func selectSingle(_ item: ShelfItem) {
        selectedIDs = [item.id]
        lastAnchorID = item.id
    }

    func selectAll(in allItems: [ShelfItem]) {
        selectedIDs = Set(allItems.map(\.id))
        lastAnchorID = allItems.last?.id
    }

    func toggle(_ item: ShelfItem) {
        if selectedIDs.contains(item.id) {
            selectedIDs.remove(item.id)
        } else {
            selectedIDs.insert(item.id)
        }
        lastAnchorID = item.id
    }

    func shiftSelect(to item: ShelfItem, in allItems: [ShelfItem]) {
        // Determine anchor
        let anchorID = lastAnchorID ?? selectedIDs.first ?? item.id
        guard let startIndex = allItems.firstIndex(where: { $0.id == anchorID }),
              let endIndex = allItems.firstIndex(where: { $0.id == item.id }) else {
            // Fallback to single select if indices not found
            return selectSingle(item)
        }
        let lower = min(startIndex, endIndex)
        let upper = max(startIndex, endIndex)
        let rangeIDs = allItems[lower...upper].map { $0.id }
        selectedIDs = Set(rangeIDs)
    }

    func clear() {
        selectedIDs.removeAll()
        lastAnchorID = nil
    }

    // Keep anchor sane if items array changed drastically (optional helper)
    func ensureValidAnchor(in allItems: [ShelfItem]) {
        let validIDs = Set(allItems.map(\.id))
        let pruned = selectedIDs.intersection(validIDs)
        if pruned != selectedIDs {
            selectedIDs = pruned
        }
        if let anchor = lastAnchorID, !validIDs.contains(anchor) {
            lastAnchorID = selectedIDs.first
        }
    }

    // MARK: - Long-Press Slide Multi-Select

    func registerItemView(_ view: NSView, for id: UUID) {
        guard let window = view.window else { return }
        // Re-registering a view after a window move must not leave its old
        // entry behind. Unrelated live views in other windows stay registered.
        var views = (registeredViews[id] ?? [:]).filter { _, box in
            guard let existing = box.view else { return false }
            return existing !== view
        }
        views[ObjectIdentifier(window)] = WeakShelfItemViewBox(view)
        registeredViews[id] = views
    }

    func unregisterItemView(_ view: NSView, for id: UUID) {
        guard let registered = registeredViews[id] else { return }
        let views = registered.filter { _, box in
            guard let existing = box.view else { return false }
            return existing !== view
        }
        guard views.count != registered.count else { return }
        if views.isEmpty {
            registeredViews.removeValue(forKey: id)
        } else {
            registeredViews[id] = views
        }
    }

    func beginSweepSelection(anchor: ShelfItem, additive: Bool, initialSelected: Bool) {
        sweepVisitedIDs = [anchor.id]
        sweepAnchorID = anchor.id
        lastAnchorID = anchor.id
        if additive {
            sweepMode = initialSelected ? .deselect : .select
            if sweepMode == .select {
                selectedIDs.insert(anchor.id)
            } else {
                selectedIDs.remove(anchor.id)
            }
        } else if initialSelected && selectedIDs.count > 1 {
            sweepMode = .deselect
            selectedIDs.remove(anchor.id)
        } else {
            sweepMode = .select
            selectedIDs = [anchor.id]
        }
        isSweepSelecting = true
    }

    func updateSweepSelection(from prevWindowPoint: NSPoint, to currentWindowPoint: NSPoint, in window: NSWindow) {
        guard isSweepSelecting else { return }
        let windowID = ObjectIdentifier(window)
        var staleRegistrations: [(UUID, ObjectIdentifier)] = []
        var changedCount = 0

        for (id, views) in registeredViews {
            for (key, box) in views where box.view == nil {
                staleRegistrations.append((id, key))
            }
            guard let view = views[windowID]?.view else { continue }
            guard view.window === window, !view.isHiddenOrHasHiddenAncestor,
                  view.bounds.width > 1, view.bounds.height > 1 else { continue }
            let windowRect = view.convert(view.bounds, to: nil).insetBy(dx: -2, dy: -2)
            guard Self.segmentIntersectsRect(p0: prevWindowPoint, p1: currentWindowPoint, rect: windowRect) else { continue }
            guard !sweepVisitedIDs.contains(id) else { continue }
            sweepVisitedIDs.insert(id)
            switch sweepMode {
            case .select:
                if selectedIDs.insert(id).inserted {
                    changedCount += 1
                }
            case .deselect:
                if selectedIDs.remove(id) != nil {
                    changedCount += 1
                }
            }
            lastAnchorID = id
        }

        for (id, key) in staleRegistrations {
            // Selection publications can mount a replacement while we sweep.
            // Only remove a registration that is still dead.
            guard let box = registeredViews[id]?[key], box.view == nil else { continue }
            registeredViews[id]?.removeValue(forKey: key)
            if registeredViews[id]?.isEmpty == true {
                registeredViews.removeValue(forKey: id)
            }
        }

        if changedCount > 0 && Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    func endSweepSelection() {
        isSweepSelecting = false
        sweepAnchorID = nil
        sweepVisitedIDs.removeAll()
    }

    /// Liang-Barsky line segment vs axis-aligned rectangle intersection test.
    nonisolated static func segmentIntersectsRect(p0: CGPoint, p1: CGPoint, rect: CGRect) -> Bool {
        if rect.contains(p0) || rect.contains(p1) { return true }
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1
        let checks: [(CGFloat, CGFloat)] = [
            (-dx, p0.x - rect.minX),
            (dx, rect.maxX - p0.x),
            (-dy, p0.y - rect.minY),
            (dy, rect.maxY - p0.y),
        ]
        for (p, q) in checks {
            if abs(p) < 1e-6 {
                if q < 0 { return false }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return false }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return false }
                    if r < t1 { t1 = r }
                }
            }
        }
        return t0 <= t1
    }

    @Published private(set) var isDragging: Bool = false

    func beginDrag() {
        isDragging = true
    }

    func endDrag() {
        isDragging = false
    }
}
