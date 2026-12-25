#!/usr/bin/env python3
"""Offline regression checks for desktop Folia lyrics invariants and screen safety."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FOLIA_TSX = (ROOT / "scripts/folia-rail.tsx").read_text()
HOME_SWIFT = (ROOT / "boringNotch/components/Notch/NotchHomeView.swift").read_text()
APP_SWIFT = (ROOT / "boringNotch/boringNotchApp.swift").read_text()
DOCK_SWIFT = (ROOT / "boringNotch/components/Notch/HarborFloatingDock.swift").read_text()
BRIDGE_SWIFT = (ROOT / "boringNotch/components/Notch/NativeDynamicIslandBridge.swift").read_text()

# 1. Desktop font size must remain locked per song, independent of current lyric line.
desktop_memo_start = FOLIA_TSX.index("const desktopOnlyFont = useMemo(")
desktop_memo_end = FOLIA_TSX.index("const compactNotchFont = useMemo(")
desktop_memo = FOLIA_TSX[desktop_memo_start:desktop_memo_end]
assert "measureText" not in desktop_memo, "desktopOnlyFont must not resize per line via measureText"
assert "activeText" not in desktop_memo, "desktopOnlyFont must not read active line text"
assert "clamp(snapshot.desktopFont ?? 27, 12, 60)" in desktop_memo, "desktop font range must match 12..60 stepper"
assert "[snapshot?.desktop, snapshot?.desktopFont, resolvedStyle, viewport[1]]" in desktop_memo, (
    "desktopOnlyFont deps must exclude lines and current index"
)

# 2. Single-line floating bar uses FoliaSingleLineTrack with cached mask & reduced-motion paging.
assert "const FoliaSingleLineTrack" in FOLIA_TSX
assert "const setMask = (nextMask: string)" in FOLIA_TSX
assert "curX = rawP < 0.5 ? 0 : -overflow;" in FOLIA_TSX
assert "<FoliaSingleLineTrack" in FOLIA_TSX and "reduced={reduced}" in FOLIA_TSX

# 3. Masked lit overlay must not duplicate textShadow (prevents vertical box clipping seams).
assert "textShadow: 'none'" in FOLIA_TSX
assert "if (t >= token.endTime) return 'none';" in FOLIA_TSX

# 4. NotchHomeView keeps fixed vertical lyric padding, 12..60 panel sizing, and clean audio mute edge.
panel_start = HOME_SWIFT.index("static func recommendedPanelSize(")
panel_end = HOME_SWIFT.index("func updateHeightForSettings(")
panel_fn = HOME_SWIFT[panel_start:panel_end]
assert "max(12, min(60, font))" in panel_fn
assert ".padding(.vertical, 6)" in HOME_SWIFT
assert "wasAudible = false\n                        FoliaWebViewHost.desktop.pushAudioPower(0)" in HOME_SWIFT

# 5. No NSScreen.screens.first! force-unwrap crash paths during transient display hotplug.
assert "NSScreen.screens.first!" not in APP_SWIFT
assert "NSScreen.screens.first!" not in DOCK_SWIFT
assert "private func targetScreen() -> NSScreen?" in DOCK_SWIFT
assert "stopFileDragPollTimer()" in DOCK_SWIFT[DOCK_SWIFT.index("private func cancelAllTimers()"):DOCK_SWIFT.index("private func cancelLeaveAndTuckTimers()")]
assert "private var postCollapseTask: Task<Void, Never>?" in DOCK_SWIFT
assert "self.schedulePostCollapse(delay: 0.14, expectedPhase: .rail, autoTuckDelay: 0.48)" in DOCK_SWIFT
assert "schedulePostCollapse(delay: 0.16, expectedPhase: .rail, autoTuckDelay: 0.45)" in DOCK_SWIFT
assert "self.schedulePostCollapse(delay: 0.18, expectedPhase: .tucked)" in DOCK_SWIFT
assert "postCollapseTask?.cancel()" in DOCK_SWIFT[DOCK_SWIFT.index("private func cancelLeaveAndTuckTimers()"):DOCK_SWIFT.index("private func isEditingTextInPanel()")]
assert "0 1px 3px rgba(0,0,0,0.72), 0 3px 14px rgba(0,0,0,0.38)" in FOLIA_TSX
CLIP_SWIFT = (ROOT / "boringNotch/components/Clipboard/ClipboardHistoryView.swift").read_text()
assert "max(1, max(entry.fileDisplayNames.count, urls.count))" in CLIP_SWIFT.split("private static func compute(")[0]

# 6. DynamicEnablerPatchManager.runSync must discard output cleanly and avoid overly broad pgrep.
assert "proc.standardOutput = FileHandle.nullDevice" in BRIDGE_SWIFT
assert "proc.standardError = FileHandle.nullDevice" in BRIDGE_SWIFT
assert "enable_dynamic_island\\\\.py" in BRIDGE_SWIFT

# 7. Bundle compilation check via build-folia-rail.mjs.
node = shutil.which("node")
if not node:
    for candidate in ("/opt/homebrew/bin/node", "/usr/local/bin/node"):
        if Path(candidate).is_file():
            node = candidate
            break
assert node, "node binary is required to build FoliaRail.html"
env = os.environ.copy()
env["PATH"] = f"{Path(node).parent}:{env.get('PATH', '')}"

with tempfile.TemporaryDirectory(prefix="notch-folia-test-") as tmp:
    out_html = Path(tmp) / "FoliaRail.html"
    subprocess.run(
        [node, str(ROOT / "scripts/build-folia-rail.mjs"), str(ROOT / "THIRD_PARTY/Folia"), str(ROOT / ".build/folia"), str(out_html)],
        check=True,
        env=env,
    )
    html = out_html.read_text()
    assert len(html) > 100_000, f"unexpectedly small FoliaRail.html: {len(html)}"
    assert "linear-gradient(90deg" in html
    assert "transparent 0px, black" in html

print("PASS: desktop Folia font lock, single-line marquee caching/reduced-motion, shadow seam fix, screen-safety and DynamicEnabler checks")
