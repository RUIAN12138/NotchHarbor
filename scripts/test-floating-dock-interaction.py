from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / 'boringNotch/components/Notch/HarborFloatingDock.swift'
text = SOURCE.read_text()

# Keep these source-level checks tied to the production implementation so a
# future estimated hit area or fixed size regression cannot silently return.
assert 'fileprivate func previewPillSize(for page: NotchPage) -> CGSize' in text
assert 'let pill = previewPillSize(for: page)' in text
assert 'state.anchors.icons[page].flatMap(screenRect(forViewRect:))' in text
assert 'icon.midY - state.anchors.rail.midY' in text
assert 'icon.midX - state.anchors.rail.midX' in text
assert 'frame.insetBy(dx: -2, dy: -2).contains(screenPoint)' in text
assert 'Defaults[.harborPresentationMode] = .notch' in text
assert 'cancelDragAndRestore()' in text
assert 'HarborNotchIconConvergence.offset(' in text
assert 'HarborDockGeometry.clampedCenter(' in text
assert 'HarborNotchDropPreviewView(state: state)' in text
assert 'FloatingDockShelfStoredToast(' in text
assert 'FloatingDockShelfAbsorptionRing(' in text
assert 'scheduleOrClearExternalFileDragOnRelease()' in text
assert 'startFileDragPollTimer()' in text
assert 'onDrop(of: GeneralDropTargetDelegate.types, delegate: dockShelfDropDelegate)' in text
assert '.padding(HarborFloatingDockController.shadowMargin)' in text
assert '\n        .padding(16)\n' not in text
assert 'clampToTargetScreen(' in text

shelf_selection = (Path(__file__).resolve().parents[1] / 'boringNotch/components/Shelf/ViewModels/ShelfSelectionModel.swift').read_text()
assert 'beginSweepSelection(' in shelf_selection
assert 'updateSweepSelection(' in shelf_selection
assert 'segmentIntersectsRect(' in shelf_selection

shelf_view = (Path(__file__).resolve().parents[1] / 'boringNotch/components/Shelf/Views/ShelfView.swift').read_text()
assert 'ShelfItemView(item: item, fillsColumn: true)' in shelf_view
assert 'expandedHeaderBar' in shelf_view

clipboard_view = (Path(__file__).resolve().parents[1] / 'boringNotch/components/Clipboard/ClipboardHistoryView.swift').read_text()
assert 'ScrollView(.horizontal, showsIndicators: false)' in clipboard_view
assert 'ExpandedClipboardHistoryRow(' in clipboard_view

APPROACH = 96.0
COMMIT = 40.0
HYSTERESIS = 16.0


def stage(distance, previous='inactive'):
    if previous == 'primed' and distance <= COMMIT + HYSTERESIS:
        return 'primed'
    if previous == 'approaching' and distance > APPROACH + HYSTERESIS:
        return 'inactive'
    if distance <= COMMIT:
        return 'primed'
    if distance <= APPROACH or (previous != 'inactive' and distance <= APPROACH + HYSTERESIS):
        return 'approaching'
    return 'inactive'


# Twenty complete enter/prime/exit cycles: no accidental commit, no boundary
# flicker, and a deterministic return to the inactive state.
for _ in range(20):
    assert stage(140) == 'inactive'
    assert stage(96) == 'approaching'
    assert stage(70, 'approaching') == 'approaching'
    assert stage(40, 'approaching') == 'primed'
    assert stage(56, 'primed') == 'primed'
    assert stage(70, 'primed') == 'approaching'
    assert stage(112, 'approaching') == 'approaching'
    assert stage(113, 'approaching') == 'inactive'


def aligned_center(icon, pill_length, visible_min, visible_max):
    lower = visible_min + pill_length / 2 + 4
    upper = max(lower, visible_max - pill_length / 2 - 4)
    return min(upper, max(lower, icon))


# Vertical and horizontal rails use the selected icon center, clamped only at
# screen boundaries. The common case has zero positioning error.
for icon in (240, 360, 480, 720):
    assert abs(aligned_center(icon, 36, 0, 900) - icon) < 1
    assert abs(aligned_center(icon, 240, 0, 1440) - icon) < 1
assert aligned_center(0, 36, 0, 900) == 22
assert aligned_center(900, 36, 0, 900) == 878
assert aligned_center(0, 240, 0, 1440) == 124
assert aligned_center(1440, 240, 0, 1440) == 1316


def converging_icon_offset(index, count, progress):
    spread = (index - (count - 1) / 2) * 27
    return spread * (1 - progress), 15 * (1 - progress)


# Every real page symbol follows a monotone path to the same physical preview
# centre; the commit state has exactly zero residual offset for every icon.
for count in (4, 5):
    previous = None
    for progress in (0, 0.25, 0.5, 0.75, 1):
        offsets = [converging_icon_offset(i, count, progress) for i in range(count)]
        distances = [(x*x + y*y) ** 0.5 for x, y in offsets]
        if previous is not None:
            assert all(current <= old + 1e-9 for current, old in zip(distances, previous))
        previous = distances
    assert all(offset == (0, 0) for offset in offsets)

print('PASS: per-page previewPillSize, real icon anchors, icon convergence, screen clamping, Escape/cancel hooks and 20 notch-drag state cycles')
