"""Check production UTF-16 word, email, link, and drag selection."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
view = (root / 'boringNotch/components/Clipboard/ClipboardHistoryView.swift').read_text()
source = view.split('// === CLIPBOARD_SELECTION_BEGIN ===')[1].split('// === CLIPBOARD_SELECTION_END ===')[0]
layout = view.split('// === CLIPBOARD_PREVIEW_LAYOUT_BEGIN ===')[1].split('// === CLIPBOARD_PREVIEW_LAYOUT_END ===')[0]
checks = r'''
let value = "📬 邮箱 Alice+tag@example.co.uk，资料 https://example.com/path?q=1。\nstart final word"
let string = value as NSString
let tokens = ClipboardTextTokens(text: value)
func pick(_ probe: String) -> String? {
    tokens.token(at: string.range(of: probe).location).map { string.substring(with: $0) }
}
assert(pick("tag") == "Alice+tag@example.co.uk")
assert(pick("co.uk") == "Alice+tag@example.co.uk")
assert(pick("path") == "https://example.com/path?q=1")
assert(pick("邮箱") == "邮箱")
assert(pick("📬") == "📬")
assert(tokens.token(at: 2) == nil)
let selection = string.range(of: "art fin")
assert(tokens.expanding(selection).map { string.substring(with: $0) } == "start final")
assert(tokens.expanding(string.range(of: "tag@example")).map { string.substring(with: $0) } == "Alice+tag@example.co.uk")
assert(tokens.expanding(NSRange(location: string.length, length: 1)) == nil)
let blocks = tokens.blocks(in: NSRange(location: 0, length: string.length)).map { string.substring(with: $0) }
assert(blocks.contains("Alice+tag@example.co.uk") && blocks.contains("https://example.com/path?q=1"))
assert(!blocks.contains("tag") && !blocks.contains("path") && blocks.contains("final"))
let mixed = "blave: search-browser WebKit-based 7.0.0 mail@example.org，链接 https://brew.sh/blog/7.0.0"
let mixedTokens = ClipboardTextTokens(text: mixed)
let mixedString = mixed as NSString
let mixedBlocks = mixedTokens.blocks(in: NSRange(location: 0, length: mixedString.length))
let mixedWords = mixedBlocks.map { mixedString.substring(with: $0) }
assert(mixedWords.contains("blave:") && mixedWords.contains("search-browser") && mixedWords.contains("WebKit-based"))
assert(mixedWords.contains("7.0.0") && mixedWords.contains("mail@example.org"))
assert(mixedTokens.token(at: mixedString.range(of: "based").location).map { mixedString.substring(with: $0) } == "WebKit-based")
assert(zip(mixedBlocks, mixedBlocks.dropFirst()).allSatisfy { NSMaxRange($0.0) <= $0.1.location })
print("PASS: Chinese word, email with plus tag, full URL, emoji, drag selection and invalid ranges")

let short = ClipboardPreviewLayout(text: "一小段文字")
let multiline = ClipboardPreviewLayout(text: "第一行\n第二行\n第三行")
let long = ClipboardPreviewLayout(text: String(repeating: "一段很长的内容\n", count: 90_000))
let picture = CGSize(width: 960, height: 410)
let pendingImage = ClipboardPreviewLayout(imageSize: picture)
let recognizedImage = ClipboardPreviewLayout(text: "第一行\n第二行\n第三行\nhttps://example.com", imageSize: picture)
let portrait = ClipboardPreviewLayout(imageSize: CGSize(width: 300, height: 2_000))
let smallPicture = ClipboardPreviewLayout(imageSize: CGSize(width: 64, height: 32))
let singleFile = ClipboardPreviewLayout(fileNames: ["readme.md"])
let fileList = ClipboardPreviewLayout(fileNames: Array(repeating: "A long document name.png", count: 100))
let cases = [short, multiline, long, pendingImage, recognizedImage, portrait, smallPicture, singleFile, fileList]
assert(cases.allSatisfy { ClipboardPreviewLayout.widths.contains($0.size.width) && ClipboardPreviewLayout.heights.contains($0.size.height) })
assert(short.size.width == ClipboardPreviewLayout.widths.lowerBound && short.size.height <= 90)
assert(multiline.size.height > short.size.height)
assert(long.size == CGSize(width: ClipboardPreviewLayout.widths.upperBound,
                           height: ClipboardPreviewLayout.heights.upperBound))
assert(pendingImage.size.height < recognizedImage.size.height)
assert(portrait.size.width < pendingImage.size.width && portrait.imageHeight == ClipboardPreviewLayout.imageCap)
assert(smallPicture.imageHeight == 32 && smallPicture.size.height < pendingImage.size.height)
assert(fileList.size.height == ClipboardPreviewLayout.heights.upperBound && singleFile.size.height < fileList.size.height)
// Typesetting must never drop or add characters: token ranges are measured on
// the plain string and applied to the styled one, which used to crash AppKit.
let messy = "标题\n\n第一段，带一个链接 https://example.com/a。\n\n\n  • 一  \n  \n • 二\n\n"
let typeset = ClipboardOCRDisplay.attributed(messy, dark: true)
assert(typeset.string == messy)
assert(typeset.length == (messy as NSString).length)
// The preview's spacing pass applies token ranges measured on the plain string
// to this styled copy; that range mismatch is what aborted the app.
let kerned = NSMutableAttributedString(attributedString: typeset)
let kernBlocks = ClipboardTextTokens(text: messy).blocks(in: NSRange(location: 0, length: typeset.length))
for token in kernBlocks where NSMaxRange(token) < typeset.length {
    kerned.addAttribute(.kern, value: 6.5, range: token)
}
assert(kerned.length == typeset.length)
let tolerate = ClipboardPreviewLayout(text: messy, imageSize: CGSize(width: 900, height: 560), recognized: true)
assert(ClipboardPreviewLayout.widths.contains(tolerate.size.width))
assert(tolerate.imageHeight == ClipboardPreviewLayout.imageCap)
print("PASS: adaptive preview bounds and text, OCR, portrait, small image and file list sizes")
'''
with tempfile.TemporaryDirectory(prefix='notch-clip-select-') as work:
    path = Path(work) / 'main.swift'
    path.write_text('import AppKit\nimport NaturalLanguage\n' + source + layout + checks)
    subprocess.run(['xcrun', 'swift', str(path)], check=True)
