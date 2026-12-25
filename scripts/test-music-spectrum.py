"""Verify frequency bands from generated PCM, without accessing system audio."""

from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
analyzer = root / "boringNotch/components/Music/MusicSpectrumSignal.swift"
test = r'''
import Foundation
@main struct Verify {
    static func run(_ frequency: Double, volume: Double, rate: Double) -> [CGFloat] {
        let analyzer = MusicSpectrumAnalyzer(sampleRate: rate)!
        let input = (0..<4096).map { index in Float(volume * sin(2 * .pi * frequency * Double(index) / rate)) }
        return input.withUnsafeBufferPointer { analyzer.append($0.baseAddress!, count: $0.count, stride: 1)! }
    }
    static func main() {
        for rate in [44_100.0, 48_000, 96_000] {
            let quiet = run(94, volume: 0.03, rate: rate)
            let bass = run(94, volume: 0.4, rate: rate)
            let treble = run(5000, volume: 0.4, rate: rate)
            let silence = run(0, volume: 0, rate: rate)
            precondition(silence.allSatisfy { $0 == 0 })
            precondition(bass.max()! > quiet.max()! && bass.prefix(8).max()! > 0.65)
            precondition(treble.suffix(10).max()! > 0.65 && treble.prefix(8).max()! < 0.15)
            precondition([bass, treble].flatMap { $0 }.allSatisfy { $0.isFinite && (0...1).contains($0) })
        }
        let frequencies = (0..<16).map { 62 * pow(12_000.0 / 62, (Double($0) + 0.5) / 16) }
        for rate in [44_100.0, 48_000, 96_000] {
            for (index, frequency) in frequencies.enumerated() {
                let bands = MusicSpectrumSignal.lightBands(run(frequency, volume: 0.4, rate: rate))
                precondition(bands[index] > 0.65)
                for other in 0..<16 where abs(other - index) > 2 {
                    precondition(bands[other] < bands[index] * 0.55)
                }
            }
        }
        print("PASS all sixteen light bands respond to their own frequency ranges")
        print("PASS real PCM: silence, bass vs treble, volume response, and three sample rates")
        for hz in [24.0, 48.0, 96.0] {
            let step = 1 / hz
            var envelope = MusicLightEnvelope()
            for _ in 0..<Int(hz) { envelope.update(.init(repeating: 0.04), interval: step) }
            precondition(envelope.light == .zero)
            for _ in 0..<Int(hz * 0.13) { envelope.update(.init(0.41, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), interval: step) }
            let accent = envelope.light[0]
            precondition(accent > 0.6 && (1..<16).allSatisfy { envelope.light[$0] == 0 })
            for _ in 0..<Int(hz * 2) { envelope.update(.init(0.41, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), interval: step) }
            precondition((0.20...0.28).contains(envelope.light[0]))
            for _ in 0..<Int(hz * 0.12) { envelope.update(.zero, interval: step) }
            precondition((0.09...0.16).contains(envelope.light[0]))
            for _ in 0..<Int(hz * 0.57) { envelope.update(.zero, interval: step) }
            precondition(envelope.light[0] < 0.008)
        }
        print("PASS music light: noise floor, distinct onset, steady-note restraint, silence and three callback rates")
    }
}
'''

tap = r'''
// Substitute only the OS input. Keep the actual listener, level analysis,
// synchronization, release and silence detection paths.
private final class MusicSpectrumTap {
    static let lock = NSLock()
    static var active: [UUID: ([CGFloat]) -> Void] = [:]
    static var opens = 0
    static var count: Int { lock.withLock { active.count } }
    let id = UUID()
    init(receive: @escaping ([CGFloat]) -> Void) throws {
        Self.lock.withLock {
            Self.active[id] = receive
            Self.opens += 1
        }
    }
    deinit { Self.lock.withLock { Self.active[id] = nil } }
    static func callbacks() -> [([CGFloat]) -> Void] { lock.withLock { Array(active.values) } }
}
'''
lifecycle = r'''
@main struct TestSubscribers {
    @MainActor static func wait(_ condition: () -> Bool) async {
        for _ in 0..<125 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(12))
        }
        precondition(condition(), "timed out waiting for the spectrum input")
    }

    @MainActor static func main() async {
        var views = (0..<4).map { _ in MusicSpectrumSignal() }
        for view in views { view.setActive(true); view.setActive(true) }
        await wait { MusicSpectrumTap.count == 1 }
        let levels = [CGFloat](repeating: 0.65, count: MusicSpectrumSignal.bandCount)
        MusicSpectrumTap.callbacks().forEach { $0(levels) }
        await wait { views.allSatisfy(\.audible) }
        let frame = views[0].lightResponse()
        precondition(frame.max() > 0 && views.allSatisfy { $0.lightResponse() == frame })
        views[0].setActive(false)
        views[0].setActive(false)
        precondition(!views[0].audible && views[0].lightResponse() == .zero)
        views.removeLast()
        views[1].setActive(false)
        precondition(MusicSpectrumTap.count == 1 && views[2].audible)
        for _ in 0..<40 {
            views[0].setActive(true)
            views[0].setActive(false)
        }
        await wait { !views[2].audible }
        precondition(MusicSpectrumTap.lock.withLock { MusicSpectrumTap.opens == 1 })
        MusicSpectrumTap.callbacks().forEach { $0(levels) }
        await wait { views[2].audible }
        views.removeAll()
        await wait { MusicSpectrumTap.count == 0 }
        let fresh = MusicSpectrumSignal()
        fresh.setActive(true)
        await wait { MusicSpectrumTap.count == 1 }
        precondition(!fresh.audible && fresh.lightResponse() == .zero)
        fresh.setActive(false)
        await wait { MusicSpectrumTap.count == 0 }
        print("PASS four consumers, one input, independent pause, 40 toggles, stall recovery and release on deinit")
    }
}'''

with tempfile.TemporaryDirectory(prefix="harbor-music-spectrum-") as temporary:
    source = Path(temporary) / "Verify.swift"
    output = Path(temporary) / "test"
    source.write_text(test)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(analyzer), str(source), "-o", str(output)], check=True)
    subprocess.run([str(output)], check=True)
    production = analyzer.read_text()
    start = production.index("@available(macOS 14.4, *)\nprivate final class MusicSpectrumTap")
    end = production.index("/// Hann window", start)
    source.write_text(production[:start] + tap + production[end:] + "\n" + lifecycle)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source), "-o", str(output)], check=True)
    subprocess.run([str(output)], check=True, timeout=12)
