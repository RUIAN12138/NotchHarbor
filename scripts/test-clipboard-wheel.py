"""Production wheel offset plus native clip-view behavior, without event injection."""
from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[1]
source = (root / 'boringNotch/components/Clipboard/ClipboardHistoryView.swift').read_text()
geometry = source[source.index('enum ClipboardWheelNavigation {'):source.index('\nprivate struct ClipboardWheelScrollBridge:')]
bridge_start = source.index('private struct ClipboardWheelScrollBridge:')
bridge = source[bridge_start:source.index('\n}', bridge_start) + 2]
harness = 'import AppKit\nimport SwiftUI\n' + geometry + bridge + '\nenum NotchScrollHitRegion {\n    static func contains(eventWindow: NSWindow?, locationInWindow: NSPoint, in view: NSView) -> Bool { false }\n}\n' + '''
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 92))
scroll.hasHorizontalScroller = false
scroll.hasVerticalScroller = false
let document = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 92))
scroll.documentView = document
let marker = NSView(frame: document.bounds)
document.addSubview(marker)
assert(marker.enclosingScrollView === scroll)
let clip = scroll.contentView
let maximum = document.bounds.maxX - clip.bounds.width
func move(_ delta: CGFloat, precise: Bool) -> CGFloat {
    let step = ClipboardWheelNavigation.delta(x: 0, y: delta, precise: precise)!
    let x = ClipboardWheelNavigation.clamp(clip.bounds.minX + step,
        minimum: document.bounds.minX, maximum: maximum)
    clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
    scroll.reflectScrolledClipView(clip)
    return clip.bounds.minX
}
assert(move(-3, precise: false) == 42)
assert(move(1, precise: false) == 28)
assert(abs(move(-0.5, precise: true) - 28.8) < 0.001)
assert(abs(ClipboardWheelNavigation.delta(x: -4, y: 1, precise: true)! - 6.4) < 0.001)
assert(ClipboardWheelNavigation.clamp(590 + ClipboardWheelNavigation.delta(x: 0, y: -10, precise: false)!, minimum: 0, maximum: 600) == 600)
assert(ClipboardWheelNavigation.clamp(4 + ClipboardWheelNavigation.delta(x: 0, y: 10, precise: false)!, minimum: 0, maximum: 600) == 0)
assert(ClipboardWheelNavigation.delta(x: 0, y: .nan, precise: false) == nil)
assert(ClipboardWheelNavigation.delta(x: 0, y: 0, precise: true) == nil)
assert(ClipboardWheelNavigation.clamp(50, minimum: 0, maximum: 0) == 0)

let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.contentView = scroll
var remembered: CGFloat = 243.5
private func attach() -> ClipboardWheelScrollBridge.WheelView {
    let marker = ClipboardWheelScrollBridge.WheelView()
    marker.savedOffset = { remembered }
    marker.onOffsetChanged = { remembered = $0 }
    document.addSubview(marker)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    return marker
}
private let firstPage = attach()
assert(clip.bounds.minX == 243.5)
clip.scroll(to: NSPoint(x: 352.5, y: 0))
assert(remembered == 352.5)
firstPage.removeFromSuperview()
clip.scroll(to: .zero)
assert(remembered == 352.5)
private let reopenedPage = attach()
assert(clip.bounds.minX == 352.5)
reopenedPage.removeFromSuperview()
remembered = 900
private let shortenedPage = attach()
assert(clip.bounds.minX == maximum)
shortenedPage.removeFromSuperview()
print("PASS: native scroll geometry, exact offset through page reattachment, and bounds clamping")

'''
with tempfile.TemporaryDirectory(prefix='notch-clipboard-wheel-') as directory:
    directory = Path(directory)
    (directory / 'main.swift').write_text(harness)
    subprocess.run(['xcrun', 'swiftc', str(directory / 'main.swift'), '-o', str(directory / 'test')], check=True)
    subprocess.run([str(directory / 'test')], check=True)
