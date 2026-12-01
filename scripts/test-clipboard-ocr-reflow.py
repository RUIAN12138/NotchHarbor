"""Exercise the production OCR paragraph reflow on a rendered text image.

The Swift code under test is lifted verbatim from ClipboardHistoryStore.swift
between the CLIPBOARD_OCR markers, so the test runs the shipping implementation
rather than a copy. Vision reads the image, then the reflow must turn wrapped
lines into one paragraph and keep block items apart.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
store = (root / 'boringNotch/components/Clipboard/ClipboardHistoryStore.swift').read_text()
ocr = store.split('// === CLIPBOARD_OCR_BEGIN ===')[1].split('// === CLIPBOARD_OCR_END ===')[0]

harness = r'''
import AppKit
import ImageIO
import Vision
''' + ocr + r'''

let width = 900, height = 560
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(2) }
rep.size = NSSize(width: width, height: height)
NSGraphicsContext.saveGraphicsState()
guard let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(2) }
NSGraphicsContext.current = context
NSColor.white.setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()

func draw(_ text: String, x: CGFloat, top: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular) {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
    let string = text as NSString
    let h = string.size(withAttributes: attributes).height
    string.draw(at: NSPoint(x: x, y: CGFloat(height) - top - h), withAttributes: attributes)
}

draw("产品评审纪要", x: 40, top: 28, size: 30, weight: .semibold)
draw("本次评审覆盖新版灵动岛的音乐页、剪贴板与设置面板，", x: 40, top: 96, size: 20)
draw("并确认玻璃材质仍沿用首次发布的版本。", x: 40, top: 126, size: 20)
draw("• 音乐页：歌词和播放按钮在白色窗口上仍可读", x: 40, top: 186, size: 20)
draw("• 剪贴板：识别文字按段落重排", x: 40, top: 230, size: 20)
draw("• 设置：玻璃透明度回到首版默认", x: 40, top: 274, size: 20)
NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { exit(2) }
guard let text = ClipboardImageOCR.recognize(png) else { print("FAIL: no text"); exit(1) }
print(text)
assert(text.hasPrefix("产品评审纪要\n\n"), "title should own a paragraph")
assert(text.contains("本次评审覆盖新版灵动岛的音乐页、剪贴板与设置面板，并确认玻璃材质仍沿用首次发布的版本。"),
       "wrapped body lines should join into one paragraph without a stray Chinese space")
assert(text.contains("\n\n• 剪贴板"), "bullets should stay on their own paragraphs")
assert(text.components(separatedBy: "\n\n").count >= 4, "expected title, body and bullet blocks")
print("PASS: OCR paragraphs, continuation join and block separation")
'''

with tempfile.TemporaryDirectory() as directory:
    workspace = Path(directory)
    swift = workspace / 'main.swift'
    swift.write_text(harness)
    binary = workspace / 'ocr-test'
    compile_result = subprocess.run(
        ['xcrun', 'swiftc', '-O', str(swift), '-o', str(binary),
         '-framework', 'AppKit', '-framework', 'Vision', '-framework', 'ImageIO'],
        capture_output=True, text=True)
    if compile_result.returncode != 0:
        print(compile_result.stderr[-4000:])
        raise SystemExit(1)
    result = subprocess.run([str(binary)], capture_output=True, text=True)
    print(result.stdout.strip())
    if result.returncode != 0 or 'PASS' not in result.stdout:
        print(result.stderr[-2000:])
        raise SystemExit(1)
