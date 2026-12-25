#!/usr/bin/env python3
"""Exercise the Swift YouTube Music controller against a loopback-only Pear fixture.

The controller sees private app launch/quit notifications and fixed artwork.
The production URLSession HTTP, WebSocket, model and retry code run unchanged.
"""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import struct
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[1] / "boringNotch"
SOURCE = ROOT / "MediaControllers/YouTube Music Controller"


class Player(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, data, status=200):
        blob = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(blob)))
        self.end_headers()
        self.wfile.write(blob)

    def do_POST(self):
        if self.path.startswith("/auth/"):
            self.reply({"accessToken": "fixture.local_only.test"})
        else:
            self.reply({}, 404)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/api/v1/ws":
            if parse_qs(url.query).get("token") != ["fixture.local_only.test"]:
                self.reply({}, 401)
                return
            # RFC 6455 upgrade for a synthetic local player, no external traffic.
            key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            accept = base64.b64encode(hashlib.sha1(key.encode()).digest()).decode()
            with self.server.lock:
                self.server.connections += 1
                number = self.server.connections
            if number == 1:
                self.reply({}, 503)
                return
            self.send_response(101)
            self.send_header("Connection", "Upgrade")
            self.send_header("Upgrade", "websocket")
            self.send_header("Sec-WebSocket-Accept", accept)
            self.end_headers()
            self.close_connection = True
            song = {"title": f"Song {number}", "artist": "Fixture", "songDuration": 100,
                    "imageSrc": "test-art://cover", "isPaused": False}
            try:
                for position in [4, 5, 6]:
                    blob = json.dumps({"type": "PLAYER_INFO", "song": song, "position": position}).encode()
                    self.wfile.write(b"\x81\x7e" + struct.pack(">H", len(blob)) + blob)
                self.connection.settimeout(10)
                self.connection.recv(256)
            except OSError:
                pass
        elif url.path == "/api/v1/song":
            with self.server.lock:
                self.server.reads += 1
                number = max(1, self.server.connections)
                slow_initial_read = self.server.slow and self.server.reads == 1
            # Longer than the first reconnect delay. A late HTTP result must
            # neither prevent a retry nor replace the more recent socket song.
            time.sleep(0.65 if slow_initial_read else 0.10)
            self.reply({"isPaused": False, "title": f"Song {number}", "artist": "Fixture",
                        "songDuration": 100, "imageSrc": "test-art://cover", "elapsedSeconds": 6})
        elif url.path == "/api/v1/like-state":
            self.reply({"state": "LIKE"})
        elif url.path == "/reads":
            self.reply(self.server.reads)
        else:
            self.reply({}, 404)


HARNESS = r"""
import AppKit
import Foundation

struct FixturePlayer {
    let bundleIdentifier: String
    static let notifications = NotificationCenter()
    static var active = true
}
@MainActor final class ImageService {
    static let shared = ImageService()
    var calls = 0
    func fetchImageData(from url: URL) async throws -> Data {
        calls += 1
        return Data([1, 2, 3])
    }
}
extension YouTubeMusicController {
    var httpPending: Bool { playbackRequest != nil }
    var transportReady: Bool { webSocketClient != nil && updateTimer == nil && playbackRequest == nil }
    var stopped: Bool { webSocketClient == nil && updateTimer == nil && reconnectTask == nil }
}
@main struct Test {
    @MainActor static func wait(_ label: String, until: () -> Bool) async {
        for _ in 0..<250 {
            if until() { print("PASS", label); return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        print("FAIL", label)
        exit(1)
    }
    @MainActor static func main() async throws {
        let base = CommandLine.arguments[1]
        let bundle = "synthetic.test.player"
        let settings = YouTubeMusicConfiguration(baseURL: base, bundleIdentifier: bundle,
            reconnectDelay: 0.25...1, updateInterval: 0.5)
        let player = YouTubeMusicController(configuration: settings)
        func notify(_ name: Notification.Name) {
            FixturePlayer.notifications.post(name: name, object: nil,
                userInfo: [NSWorkspace.applicationUserInfoKey: FixturePlayer(bundleIdentifier: bundle)])
        }
        if CommandLine.arguments[2] == "slow" {
            await wait("reconnected before pending HTTP completed") {
                player.playbackState.title == "Song 2" && player.httpPending
            }
        } else {
            await wait("HTTP fallback on failed handshake") {
                player.playbackState.title == "Song 1" && !player.transportReady
            }
        }
        await wait("reconnected, WebSocket owns updates") {
            player.transportReady && player.playbackState.title == "Song 2" && player.playbackState.currentTime == 6
        }
        let readsURL = URL(string: base + "/reads")!
        func reads() async throws -> Int {
            let result = try await URLSession.shared.data(from: readsURL)
            return try JSONDecoder().decode(Int.self, from: result.0)
        }
        let count = try await reads()
        try await Task.sleep(for: .milliseconds(650))
        let idle = try await reads()
        guard idle == count else { print("FAIL polling after handshake"); exit(1) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 { group.addTask { await player.updatePlaybackInfo() } }
        }
        let done = try await reads()
        guard done == count + 1 && ImageService.shared.calls == 1 else {
            print("FAIL duplicate HTTP or artwork", done - count, ImageService.shared.calls)
            exit(1)
        }
        print("PASS 16 requests coalesced to one, no redundant image loads")
        FixturePlayer.active = false
        notify(NSWorkspace.didTerminateApplicationNotification)
        await wait("quit stops polling and retries") { player.stopped && !player.playbackState.hasMedia }
        FixturePlayer.active = true
        notify(NSWorkspace.didLaunchApplicationNotification)
        await wait("same controller receives launch after quit") {
            player.playbackState.title == "Song 3" && player.transportReady
        }
        // Simulate a command refresh finishing after termination.
        let request = Task { await player.updatePlaybackInfo() }
        try await Task.sleep(for: .milliseconds(25))
        FixturePlayer.active = false
        notify(NSWorkspace.didTerminateApplicationNotification)
        await wait("second quit") { player.stopped }
        await request.value
        guard !player.playbackState.hasMedia && player.playbackState.artwork == nil else {
            print("FAIL late data restored a stopped player")
            exit(1)
        }
        print("PASS late HTTP response ignored")
    }
}
"""


def main():
    controller = (SOURCE / "YouTubeMusicController.swift").read_text()
    start = controller.index("    nonisolated func isActive()")
    end = controller.index("    func updatePlaybackInfo()", start)
    controller = controller[:start] + "    nonisolated func isActive() -> Bool { FixturePlayer.active }\n" + controller[end:]
    assert controller.count("NSWorkspace.shared.notificationCenter") == 2
    controller = controller.replace("NSWorkspace.shared.notificationCenter", "FixturePlayer.notifications")
    controller = controller.replace("as? NSRunningApplication", "as? FixturePlayer")
    with tempfile.TemporaryDirectory(prefix="nh-pear-") as temp:
        harness = Path(temp, "Harness.swift")
        harness.write_text(controller + "\n" + HARNESS)
        exe = Path(temp, "test")
        files = sorted(f for f in SOURCE.glob("*.swift") if f.name != "YouTubeMusicController.swift")
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                        ROOT / "models/PlaybackState.swift", ROOT / "MediaControllers/MediaControllerProtocol.swift",
                        *files, harness, "-o", exe], check=True)
        with ThreadingHTTPServer(("127.0.0.1", 0), Player) as server:
            server.lock = threading.Lock()
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                for scenario in ["normal", "slow"]:
                    with server.lock:
                        server.connections = server.reads = 0
                        server.slow = scenario == "slow"
                    subprocess.run([exe, f"http://127.0.0.1:{server.server_port}", scenario],
                                   check=True, timeout=24)
                    assert server.connections == 3, "a stale callback reconnected a stopped transport"
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
