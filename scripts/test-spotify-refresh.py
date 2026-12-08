"""Exercise the real Spotify controller with controlled AppleScript and artwork replies."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
fixture = r'''
import AppKit
import Combine

@MainActor
enum ThirdPartyMusicFavoriteHelper {
    static func toggleFavorite(bundleIdentifier: String, desiredFavorite: Bool) async -> Bool { false }
}

@MainActor
enum AppleScriptHelper {
    static var reads: [CheckedContinuation<NSAppleEventDescriptor?, Never>] = []

    static func execute(_ script: String) async throws -> NSAppleEventDescriptor? {
        await withCheckedContinuation { reads.append($0) }
    }

    static func executeVoid(_ script: String) async throws {}

    static func reply(at index: Int = 0, title: String, position: Int, playing: Bool, artwork: String) {
        let descriptor = NSAppleEventDescriptor.list()
        let fields: [NSAppleEventDescriptor] = [
            .init(boolean: playing), .init(string: title), .init(string: "Artist"), .init(string: "Album"),
            .init(int32: Int32(position)), .init(int32: 120_000), .init(boolean: false),
            .init(boolean: false), .init(int32: 50), .init(string: artwork),
        ]
        for (index, value) in fields.enumerated() { descriptor.insert(value, at: index + 1) }
        reads.remove(at: index).resume(returning: descriptor)
    }
}

@MainActor
final class ImageService {
    static let shared = ImageService()
    var reads: [URL: [CheckedContinuation<Data, Error>]] = [:]

    func fetchImageData(from url: URL) async throws -> Data {
        // Keep cancelled requests pending to reproduce a response that races cancellation.
        try await withCheckedThrowingContinuation { reads[url, default: []].append($0) }
    }

    func reply(_ url: URL, with value: UInt8) {
        reads[url]?.removeFirst().resume(returning: Data([value]))
    }
}

final class TestSpotifyController: SpotifyController {
    override func isActive() -> Bool { true }
}

@main
struct Check {
    @MainActor
    static func waitFor(_ description: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        precondition(condition(), description)
    }

    @MainActor
    static func main() async {
        let controller = TestSpotifyController()
        let imageService = ImageService.shared
        let first = URL(string: "https://example.test/a")!
        let second = URL(string: "https://example.test/b")!
        var state: PlaybackState?
        let subscription = controller.playbackStatePublisher.sink { state = $0 }
        defer { subscription.cancel() }

        await waitFor("startup read") { AppleScriptHelper.reads.count == 1 }
        AppleScriptHelper.reply(title: "First", position: 5, playing: true, artwork: first.absoluteString)
        await waitFor("first artwork load") { imageService.reads[first]?.count == 1 }

        let paused = Task { await controller.updatePlaybackInfo() }
        await waitFor("pause read") { AppleScriptHelper.reads.count == 1 }
        AppleScriptHelper.reply(title: "First", position: 30, playing: false, artwork: first.absoluteString)
        await paused.value
        precondition(imageService.reads[first]?.count == 1, "repeat snapshot should share the download")
        imageService.reply(first, with: 1)
        await waitFor("artwork applied") { state?.artwork == Data([1]) }
        precondition(state?.currentTime == 30 && state?.isPlaying == false)

        let older = Task { await controller.updatePlaybackInfo() }
        await waitFor("older read") { AppleScriptHelper.reads.count == 1 }
        let newer = Task { await controller.updatePlaybackInfo() }
        await waitFor("newer read") { AppleScriptHelper.reads.count == 2 }
        AppleScriptHelper.reply(at: 1, title: "Second", position: 14, playing: true, artwork: second.absoluteString)
        await newer.value
        await waitFor("second artwork load") { imageService.reads[second]?.count == 1 }
        AppleScriptHelper.reply(title: "First", position: 30, playing: false, artwork: first.absoluteString)
        await older.value
        precondition(state?.title == "Second" && state?.currentTime == 14)

        let switchedBack = Task { await controller.updatePlaybackInfo() }
        await waitFor("new track read") { AppleScriptHelper.reads.count == 1 }
        AppleScriptHelper.reply(title: "Third", position: 3, playing: false, artwork: first.absoluteString)
        await switchedBack.value
        await waitFor("replacement artwork load") { imageService.reads[first]?.count == 1 }
        imageService.reply(second, with: 2)
        imageService.reply(first, with: 3)
        await waitFor("replacement artwork applied") { state?.artwork == Data([3]) }
        precondition(state?.title == "Third" && state?.currentTime == 3 && state?.isPlaying == false)
        print("PASS: shared download, delayed artwork, out-of-order reads, and replaced artwork")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='harbor-spotify-') as temp:
    path = Path(temp)
    (path / 'Check.swift').write_text(fixture)
    subprocess.run([
        'xcrun', 'swiftc', '-parse-as-library', str(path / 'Check.swift'),
        str(root / 'boringNotch/models/PlaybackState.swift'),
        str(root / 'boringNotch/MediaControllers/MediaControllerProtocol.swift'),
        str(root / 'boringNotch/MediaControllers/SpotifyController.swift'),
        '-o', str(path / 'check'),
    ], check=True)
    subprocess.run([str(path / 'check')], check=True, timeout=20)
