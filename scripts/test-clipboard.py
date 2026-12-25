#!/usr/bin/env python3
"""Exercise the production ClipboardHistoryStore against a private pasteboard.

The real production source file is compiled with swiftc and driven through a
unique NSPasteboard. The system pasteboard (.general) is never touched, and all
file/image samples live under the process temporary directory.

Exit codes:
  0  all checks passed
  1  a production assertion failed
  2  the environment or sources are missing
"""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
STORE_SOURCE = ROOT / "boringNotch/components/Clipboard/ClipboardHistoryStore.swift"
ARCHIVE_SOURCE = ROOT / "boringNotch/components/Clipboard/ClipboardHistoryArchive.swift"

SWIFT_TEST = r'''
import AppKit
import Combine
@MainActor final class UnifiedActivities {
    static let shared = UnifiedActivities()
    func announceClipboard(kindLabel: String, detail: String) {}
    func withdrawClipboardAnnouncement() {}
}
import CoreImage
import CoreText
import Dispatch
import Foundation
import ImageIO

var failures: [String] = []

func check(_ condition: Bool, _ name: String) {
    print((condition ? "PASS " : "FAIL ") + name)
    if !condition { failures.append(name) }
}

func expect(_ condition: Bool, _ name: String) -> Bool {
    check(condition, name)
    return condition
}

@MainActor
func waitUntil(
    _ name: String,
    timeout: TimeInterval = 3,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    let result = condition()
    check(result, name)
    return result
}

func makePasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("boringnotch.clipboard.test.\(UUID().uuidString)"))
}

func writeString(_ text: String, to pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}

func writeItems(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    _ = pasteboard.writeObjects(items)
}

func makeImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.9, green: 0.35, blue: 0.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

func encode(_ image: CGImage, as type: String) -> Data {
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(
        output as CFMutableData,
        type as CFString,
        1,
        nil
    )!
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
}

func imageSize(_ data: Data) -> (Int, Int) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return (0, 0) }
    return (image.width, image.height)
}

func textContent(of entry: ClipboardHistoryEntry) -> ClipboardTextContent? {
    guard case .text(let content) = entry.kind else { return nil }
    return content
}

func files(of entry: ClipboardHistoryEntry) -> [URL]? {
    guard case .files(let urls) = entry.kind else { return nil }
    return urls
}

func image(of entry: ClipboardHistoryEntry) -> ClipboardImageContent? {
    guard case .image(let content) = entry.kind else { return nil }
    return content
}

@main
struct ClipboardTests {
    @MainActor
    static func main() async {
        // Only a successful copy should present an island. No old row may
        // become a copy simply because it is first after restore or deletion.
        do {
            let pasteboard = makePasteboard()
            defer { pasteboard.releaseGlobally() }
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            var copies: [ClipboardHistoryStore.CopyReceipt] = []
            var cancellations = 0
            let listener = store.copyReceipts.sink { event in
                if let event { copies.append(event) } else { cancellations += 1 }
            }
            defer { listener.cancel() }
            for value in ["alpha", "beta", "alpha"] {
                let before = copies.count
                writeString(value, to: pasteboard)
                store.checkForChanges()
                _ = await waitUntil("receipt: copied \(value)") { copies.count == before + 1 }
            }
            guard copies.count == 3, store.items.count == 2 else { exit(1) }
            let first = store.items[0], second = store.items[1]
            let originalCard = Island(store: store, clipboardReceipt: store.latestCopy)
            let payload = originalCard.buildClipboardState(pinned: .auto)
            check(payload?.subtitle == "alpha" && payload?.actionURL?.contains(first.id.uuidString) == true,
                  "receipt: island action is bound to its displayed entry")
            check(copies.map(\.entryID) == [first.id, second.id, first.id], "receipt: an actual duplicate copy is distinct")
            check(!store.copyLatest(expectedID: second.id.uuidString) && !store.copyLatest(expectedID: "bad")
                  && pasteboard.string(forType: .string) == "alpha", "receipt: stale action never copies newer contents")
            store.remove(first)
            check(originalCard.buildClipboardState(pinned: .auto) == nil, "receipt: old island has no payload after deletion")
            check(copies.count == 3 && cancellations == 1 && store.latestCopy == nil, "receipt: removal only cancels")
            check(!store.copyLatest(expectedID: second.id.uuidString), "receipt: cannot replay a resurfaced entry")
            check(store.copy(second) && store.copyLatest(expectedID: second.id.uuidString), "receipt: current entry can be copied again")
            store.selectText(from: second, range: NSRange(location: 0, length: 2), toggles: false)
            check(store.copyFromCard(second) && store.latestCopy?.selectionOnly == true,
                  "receipt: selected text is distinguished from whole-row copy")
            let selected = Island(store: store, clipboardReceipt: store.latestCopy).buildClipboardState(pinned: .auto)
            check(selected?.title == "已复制所选文字" && selected?.subtitle.contains("beta") == false
                  && selected?.actionURL?.contains("copy-latest") == false,
                  "receipt: island exposes neither unselected text nor a whole-row action")
            check(!store.copyLatest(expectedID: second.id.uuidString) && pasteboard.string(forType: .string) == "be",
                  "receipt: selection cannot expand to the whole row")
            store.pause()
            let before = copies.count
            check(store.latestCopy == nil && store.copy(second) && copies.count == before, "receipt: paused history stays quiet")
            store.resume()
            store.markUsed(second)
            store.togglePin(second)
            check(copies.count == before && store.latestCopy == nil, "receipt: drag and pin do not signal copy")
            _ = store.copy(second)
            store.pauseForScreenLock()
            store.resumeFromScreenLock()
            check(store.latestCopy == nil, "receipt: lock clears the previous toast")
            _ = store.copy(second)
            store.setRecordingEnabled(false)
            store.setRecordingEnabled(true)
            check(store.latestCopy == nil && copies.count == before + 2, "receipt: disabling history cancels without replay")
            _ = store.copy(second)
            store.clear()
            check(store.latestCopy == nil && copies.count == before + 3, "receipt: clearing cancels the toast")
        }

        // MARK: Text round-trip, self-copy, stable single entry
        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let original = "第一行原文\nSecond line 123"
            writeString(original, to: pasteboard)
            store.checkForChanges()
            let captured = await waitUntil("text: entry captured") { store.items.count == 1 }
            if captured {
                let entry = store.items[0]
                check(textContent(of: entry)?.text == original, "text: original preserved")
                check(store.copy(entry), "text: copy reported success")
                check(pasteboard.string(forType: .string) == original, "text: exact pasteboard round-trip")
                store.checkForChanges()
                try? await Task.sleep(nanoseconds: 250_000_000)
                check(store.items.count == 1, "text: own copy did not add history")
            }
        }

        // Malformed image representations must not become an unpasteable
        // image record when a usable text representation is present.
        do {
            let queue = DispatchQueue(label: "boringnotch.clipboard.test.invalid-image")
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard, workQueue: queue)
            let item = NSPasteboardItem()
            item.setData(Data("not a PNG".utf8), forType: .png)
            item.setString("usable text fallback", forType: .string)
            writeItems([item], to: pasteboard)
            store.checkForChanges()
            await withCheckedContinuation { continuation in
                queue.async {
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            check(store.items.count == 1, "invalid image: usable fallback recorded")
            if let entry = store.items.first {
                check(textContent(of: entry)?.text == "usable text fallback",
                      "invalid image: never stores a corrupt zero-size PNG")
            }
        }

        // MARK: PNG and TIFF round-trip
        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let png = encode(makeImage(width: 80, height: 40), as: "public.png")
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            store.checkForChanges()
            let captured = await waitUntil("png: entry captured") { store.items.count == 1 }
            if captured {
                let entry = store.items[0]
                if let content = image(of: entry) {
                    check(content.pixelWidth == 80 && content.pixelHeight == 40, "png: dimensions kept")
                    check(content.thumbnailData != nil, "png: thumbnail generated")
                    check(content.pngData == png, "png: source reused verbatim")
                    check(store.copy(entry), "png: copy reported success")
                    let copied = pasteboard.data(forType: .png) ?? Data()
                    check(imageSize(copied) == (80, 40), "png: pasted image decodes at original size")
                } else {
                    check(false, "png: captured as image")
                }
            }
        }

        // Exercise Vision on an actual pasteboard image and persist its result.
        do {
            let pasteboard = makePasteboard()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = ClipboardHistoryStore(pasteboard: pasteboard, persistenceDirectory: directory)
            store.start()

            let canvas = CGContext(data: nil, width: 960, height: 410, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            canvas.setFillColor(CGColor(gray: 1, alpha: 1))
            canvas.fill(CGRect(x: 0, y: 0, width: 960, height: 410))
            let email = "reader@example.com"
            let url = "https://example.com/notch"
            let qrURL = "https://example.net/qr"
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 46),
                                                             .foregroundColor: NSColor.black]
            for (index, content) in ["Harbor clipboard", email, url].enumerated() {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: content, attributes: attributes))
                canvas.textPosition = CGPoint(x: 38, y: 320 - CGFloat(index * 76))
                CTLineDraw(line, canvas)
            }
            let generator = CIFilter(name: "CIQRCodeGenerator")!
            generator.setValue(Data(qrURL.utf8), forKey: "inputMessage")
            let qr = generator.outputImage!
            canvas.interpolationQuality = .none
            canvas.draw(CIContext().createCGImage(qr, from: qr.extent)!, in: CGRect(x: 688, y: 60, width: 200, height: 200))
            let png = encode(canvas.makeImage()!, as: "public.png")
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            store.checkForChanges()

            if await waitUntil("OCR: automatically finishes a newly copied image", timeout: 20, {
                store.items.first.flatMap(image(of:))?.recognizedText != nil
            }), let entry = store.items.first, let recognized = entry.selectableText {
                check(recognized.contains(email), "OCR: recognized email")
                check(recognized.contains(url), "OCR: recognized printed link")
                check(recognized.contains(qrURL), "OCR: decoded QR link")
                check(pasteboard.data(forType: .png) == png, "OCR: recognition left the system payload alone")
                let range = (recognized as NSString).range(of: qrURL)
                store.selectText(from: entry, range: range, toggles: false)
                check(store.copySelectedText(id: entry.id), "OCR: selected link copied as text")
                check(pasteboard.string(forType: .string) == qrURL, "OCR: exact QR URL on pasteboard")
                check(store.copy(entry) && pasteboard.data(forType: .png) == png, "OCR: original image still copies")
                _ = await store.flushPersistence()
                store.stop()

                let restored = ClipboardHistoryStore(pasteboard: makePasteboard(), persistenceDirectory: directory)
                restored.start()
                let loaded = await waitUntil("OCR: result survives restore") {
                    restored.items.first?.selectableText == recognized
                }
                check(loaded, "OCR: result survives restore")
                restored.stop()
            } else {
                check(false, "OCR: automatically finishes a newly copied image")
                store.stop()
            }
        }

        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let tiff = encode(makeImage(width: 64, height: 32), as: "public.tiff")
            pasteboard.clearContents()
            pasteboard.setData(tiff, forType: .tiff)
            store.checkForChanges()
            let captured = await waitUntil("tiff: entry captured") { store.items.count == 1 }
            if captured {
                let entry = store.items[0]
                if let content = image(of: entry) {
                    check(content.pngData.count > 0, "tiff: converted to PNG in the store")
                    check(content.thumbnailData != nil, "tiff: thumbnail generated")
                    check(content.pixelWidth == 64 && content.pixelHeight == 32, "tiff: dimensions kept")
                    check(store.copy(entry), "tiff: copy reported success")
                    let copied = pasteboard.data(forType: .png) ?? Data()
                    check(imageSize(copied) == (64, 32), "tiff: copied PNG decodes at original size")
                } else {
                    check(false, "tiff: captured as image")
                }
            }
        }

        // MARK: Multi-file group, order, missing file, clear safety
        do {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("boringnotch-clipboard-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }

            let first = folder.appendingPathComponent("first.txt")
            let second = folder.appendingPathComponent("second.txt")
            try? "first".write(to: first, atomically: true, encoding: .utf8)
            try? "second".write(to: second, atomically: true, encoding: .utf8)

            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let firstItem = NSPasteboardItem()
            firstItem.setString(first.absoluteString, forType: .fileURL)
            let secondItem = NSPasteboardItem()
            secondItem.setString(second.absoluteString, forType: .fileURL)
            writeItems([firstItem, secondItem], to: pasteboard)

            store.checkForChanges()
            let captured = await waitUntil("files: group captured as one entry") {
                store.items.count == 1
            }
            if captured {
                let entry = store.items[0]
                let urls = files(of: entry) ?? []
                check(urls.map(\.lastPathComponent) == ["first.txt", "second.txt"], "files: order preserved")
                check(store.copy(entry), "files: copy reported success")
                let pasted = pasteboard.pasteboardItems ?? []
                let pastedNames = pasted.compactMap { item -> String? in
                    guard let raw = item.string(forType: .fileURL),
                          let url = URL(string: raw)
                    else { return nil }
                    return url.lastPathComponent
                }
                check(pasted.count == 2, "files: two pasteboard items written")
                check(pastedNames == ["first.txt", "second.txt"], "files: multi-item order preserved")

                let changeCount = pasteboard.changeCount
                store.clear()
                check(store.items.isEmpty, "clear: history emptied")
                check(pasteboard.changeCount == changeCount, "clear: pasteboard untouched")
                check((pasteboard.pasteboardItems ?? []).count == 2, "clear: pasteboard contents preserved")
                check(FileManager.default.fileExists(atPath: first.path), "clear: user file still exists")

                try? FileManager.default.removeItem(at: second)
                let beforeFailedCopy = pasteboard.changeCount
                check(!store.copy(entry), "missing file: copy reports failure")
                check(pasteboard.changeCount == beforeFailedCopy, "missing file: pasteboard untouched")
                check(store.notice?.style == .error, "missing file: error state exposed")
            }
        }

        // MARK: File group wins over attached text
        do {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("boringnotch-clipboard-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("priority.txt")
            try? "priority".write(to: file, atomically: true, encoding: .utf8)

            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let fileItem = NSPasteboardItem()
            fileItem.setString(file.absoluteString, forType: .fileURL)
            fileItem.setString("attached text", forType: .string)
            let textItem = NSPasteboardItem()
            textItem.setString("second text", forType: .string)
            writeItems([fileItem, textItem], to: pasteboard)

            store.checkForChanges()
            let captured = await waitUntil("priority: file group captured") { store.items.count == 1 }
            if captured {
                check(files(of: store.items[0])?.count == 1, "priority: fileURL group beats text")
                check(textContent(of: store.items[0]) == nil, "priority: attached text not recorded")
            }
        }

        // MARK: Duplicate moves to front and keeps its id
        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)

            writeString("alpha", to: pasteboard)
            store.checkForChanges()
            _ = await waitUntil("duplicate: alpha captured") { store.items.count == 1 }
            let alphaID = store.items.first?.id

            writeString("beta", to: pasteboard)
            store.checkForChanges()
            _ = await waitUntil("duplicate: beta captured") {
                store.items.first.flatMap { textContent(of: $0)?.text } == "beta"
            }

            writeString("alpha", to: pasteboard)
            store.checkForChanges()
            let moved = await waitUntil("duplicate: alpha moved to front") {
                store.items.first.flatMap { textContent(of: $0)?.text } == "alpha"
            }
            check(moved, "duplicate: most recent copy leads")
            check(store.items.count == 2, "duplicate: logical copy not duplicated")
            check(store.items.first?.id == alphaID, "duplicate: existing id kept")
        }

        // MARK: Pause/resume does not backfill
        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)

            writeString("one", to: pasteboard)
            store.checkForChanges()
            _ = await waitUntil("pause: first entry captured") { store.items.count == 1 }

            store.pause()
            writeString("two", to: pasteboard)
            store.checkForChanges()
            try? await Task.sleep(nanoseconds: 250_000_000)
            check(store.items.count == 1, "pause: new copy ignored")

            store.resume()
            store.checkForChanges()
            try? await Task.sleep(nanoseconds: 250_000_000)
            check(store.items.count == 1, "resume: paused content not backfilled")

            writeString("three", to: pasteboard)
            store.checkForChanges()
            let captured = await waitUntil("resume: new copy captured") { store.items.count == 2 }
            if captured {
                check(store.items.first.flatMap { textContent(of: $0)?.text } == "three", "resume: new copy leads")
            }
        }

        // MARK: Concealed / transient / auto-generated markers
        for marker in [
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType",
        ] {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard)
            let item = NSPasteboardItem()
            item.setString("sensitive", forType: .string)
            item.setString("", forType: NSPasteboard.PasteboardType(marker))
            writeItems([item], to: pasteboard)
            store.checkForChanges()
            try? await Task.sleep(nanoseconds: 250_000_000)
            check(store.items.isEmpty, "ignored marker: \(marker)")
        }

        // MARK: Count and memory budgets
        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard, maxItems: 2)
            for text in ["one", "two", "three"] {
                writeString(text, to: pasteboard)
                store.checkForChanges()
                _ = await waitUntil("limit: \(text) processed") {
                    store.items.first.flatMap { textContent(of: $0)?.text } == text
                }
            }
            check(store.items.count == 2, "limit: entry count capped")
            check(store.items.map { textContent(of: $0)?.text } == ["three", "two"], "limit: oldest trimmed")
        }

        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard, maxTotalBytes: 512)
            writeString(String(repeating: "x", count: 2_000), to: pasteboard)
            store.checkForChanges()
            let noticed = await waitUntil("memory: oversize notice") { store.notice != nil }
            check(noticed, "memory: oversize text reported")
            check(store.items.isEmpty, "memory: oversize text not stored")
            check(store.notice?.text.contains("内容较大") == true, "memory: short oversize status")
        }

        do {
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard, maxImageBytes: 32)
            let png = encode(makeImage(width: 200, height: 200), as: "public.png")
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            store.checkForChanges()
            let noticed = await waitUntil("image budget: oversize notice") { store.notice != nil }
            check(noticed, "image budget: oversize image reported")
            check(store.items.isEmpty, "image budget: oversize image not stored")
        }

        // MARK: Late snapshot cannot restore cleared history
        do {
            let queue = DispatchQueue(label: "boringnotch.clipboard.test.suspended")
            queue.suspend()
            let pasteboard = makePasteboard()
            let store = ClipboardHistoryStore(pasteboard: pasteboard, workQueue: queue)

            writeString("late snapshot", to: pasteboard)
            store.checkForChanges()
            store.clear()

            queue.resume()
            try? await Task.sleep(nanoseconds: 400_000_000)
            check(store.items.isEmpty, "late snapshot: generation rejects cleared read")

            store.checkForChanges()
            try? await Task.sleep(nanoseconds: 200_000_000)
            check(store.items.isEmpty, "late snapshot: current pasteboard aligned after clear")
        }

        if failures.isEmpty {
            print("PASS: clipboard history production store")
            exit(0)
        } else {
            print("FAIL: \(failures.count) check(s) failed")
            for failure in failures { print("  - \(failure)") }
            exit(1)
        }
    }
}
'''


def main() -> int:
    if not STORE_SOURCE.is_file() or not ARCHIVE_SOURCE.is_file():
        print(f"missing production source: {STORE_SOURCE} / {ARCHIVE_SOURCE}", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="boring-clipboard-test-") as directory:
        folder = pathlib.Path(directory)
        main_source = folder / "main.swift"
        # Compile the native island card builder with this store. Only its
        # singleton lookup is replaced, so tests cannot read personal history.
        notch = ROOT / "boringNotch/components/Notch"
        attrs = (notch / "NativeIslandAttributes.swift").read_text()
        model = attrs[:attrs.index("#if ENABLE_MACOS_NATIVE_ISLAND\nstruct NotchHarborIslandAttributes")]
        bridge = (notch / "NativeDynamicIslandBridge.swift").read_text()
        start = bridge.index("    private func buildClipboardState(")
        builder = bridge[start:bridge.index("    private func emptyClipboardState(", start)]
        builder = builder.replace("private func", "func").replace("let store = ClipboardHistoryStore.shared", "")
        assert "ClipboardHistoryStore.shared" not in builder
        probe = """
enum ThinkingOrbDesign: String, Codable, Hashable, Sendable { case breathing, composing }
@MainActor struct Island {
    let store: ClipboardHistoryStore
    let clipboardReceipt: ClipboardHistoryStore.CopyReceipt?
    let animPhase = 0
""" + builder + "}\n"
        main_source.write_text(model + probe + SWIFT_TEST)
        binary = folder / "clipboard-check"

        compile_result = subprocess.run(
            [
                "xcrun",
                "swiftc",
                "-parse-as-library",
                str(STORE_SOURCE),
                str(ARCHIVE_SOURCE),
                str(main_source),
                "-o",
                str(binary),
            ],
            capture_output=True,
            text=True,
        )
        if compile_result.returncode != 0:
            print(compile_result.stdout)
            print(compile_result.stderr, file=sys.stderr)
            return 1

        run_result = subprocess.run([str(binary)])
        return run_result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
