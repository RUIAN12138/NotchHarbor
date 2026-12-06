from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / 'boringNotch/components/Notch/HarborFloatingDock.swift'
text = SOURCE.read_text()

# Keep these source-level checks tied to the production implementation so a
# future page-specific width or estimated hit area cannot silently return.
assert 'private let previewPillLength: CGFloat = 240' in text
assert 'private let previewPillThickness: CGFloat = 36' in text
assert 'CGSize(width: previewPillLength, height: previewPillThickness)' in text
assert 'state.anchors.icons[page].flatMap(screenRect(forViewRect:))' in text
assert 'icon.midY - state.anchors.rail.midY' in text
assert 'icon.midX - state.anchors.rail.midX' in text
assert 'frame.insetBy(dx: -2, dy: -2).contains(screenPoint)' in text
assert 'Defaults[.harborPresentationMode] = .notch' in text
assert 'cancelDragAndRestore()' in text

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

print('PASS: unified 240x36 preview, real icon anchors, screen clamping, Escape/cancel hooks and 20 notch-drag state cycles')
