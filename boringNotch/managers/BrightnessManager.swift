//  BrightnessManager.swift
//  boringNotch
//
//  Created by JeanLouis on 08/22/24.

import AppKit

/// Each device channel owns a separate pipeline. A relative key adjustment
/// must read and write before the next adjustment reads; overlapping XPC
/// calls can otherwise lose key steps or publish an older slider value.
@MainActor
private final class BrightnessCommandPipeline {
	enum Command {
		case refresh
		case relative(Float)
		case absolute(Float)
	}

	struct IO {
		let read: @MainActor () async -> Float?
		let write: @MainActor (Float) async -> Bool
		let cached: @MainActor () -> Float
		let publish: @MainActor (Float, Bool) -> Void
		let showHUD: @MainActor (Float) -> Void
	}

	private let io: IO
	private var pending: [Command] = []
	private var worker: Task<Void, Never>?

	init(io: IO) { self.io = io }

	func enqueue(_ command: Command) {
		// Neither current slider call site awaits a write. Collapse an unsent
		// slider burst to its latest position, without crossing a step/read.
		if case .absolute = command, let last = pending.last, case .absolute = last {
			pending[pending.count - 1] = command
		} else {
			pending.append(command)
		}
		guard worker == nil else { return }
		worker = Task { @MainActor [weak self] in
			while !Task.isCancelled, let next = self?.takeNext(), let io = self?.io {
				// Do not hold the queue/owner alive across XPC suspension.
				await Self.apply(next, using: io)
			}
			self?.worker = nil
		}
	}

	private func takeNext() -> Command? {
		pending.isEmpty ? nil : pending.removeFirst()
	}

	private static func valid(_ value: Float?) -> Float? {
		guard let value, value.isFinite else { return nil }
		return max(0, min(1, value))
	}

	private static func apply(_ command: Command, using io: IO) async {
		let target: Float
		let showsHUD: Bool
		switch command {
		case .refresh:
			let current = valid(await io.read())
			guard !Task.isCancelled else { return }
			if let current { io.publish(current, false) }
			return
		case .relative(let delta):
			guard delta.isFinite else { return }
			let measured = valid(await io.read())
			guard !Task.isCancelled else { return }
			let starting = measured ?? valid(io.cached()) ?? 0
			target = max(0, min(1, starting + delta))
			showsHUD = true
		case .absolute(let value):
			guard let clamped = valid(value) else { return }
			target = clamped
			showsHUD = false
		}
		guard !Task.isCancelled else { return }
		let success = await io.write(target)
		guard !Task.isCancelled else { return }
		if success {
			io.publish(target, true)
			if showsHUD { io.showHUD(target) }
		} else {
			// Preserve the original single recovery read, but complete it
			// before the next write. Do not display the failed target as real.
			let measured = valid(await io.read())
			guard !Task.isCancelled else { return }
			if let measured {
				io.publish(measured, false)
				if showsHUD { io.showHUD(measured) }
			}
		}
	}

	deinit { worker?.cancel() }
}

@MainActor
final class BrightnessManager: ObservableObject {
	static let shared = BrightnessManager()

	@Published private(set) var rawBrightness: Float = 0
	@Published private(set) var animatedBrightness: Float = 0
	@Published private(set) var lastChangeAt: Date = .distantPast

	private let visibleDuration: TimeInterval = 1.2
	private let client = XPCHelperClient.shared
	private lazy var commands = BrightnessCommandPipeline(io: .init(
		read: { [client] in await client.currentScreenBrightness() },
		write: { [client] value in await client.setScreenBrightness(value) },
		cached: { [weak self] in self?.rawBrightness ?? 0 },
		publish: { [weak self] value, touchDate in self?.publish(brightness: value, touchDate: touchDate) },
		showHUD: { [weak self] value in
			guard self != nil else { return }
			BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .brightness, value: CGFloat(value))
		}
	))

	private init() { refresh() }

	var shouldShowOverlay: Bool { Date().timeIntervalSince(lastChangeAt) < visibleDuration }

	func refresh() { commands.enqueue(.refresh) }
	func setRelative(delta: Float) { commands.enqueue(.relative(delta)) }
	func setAbsolute(value: Float) {
		guard value.isFinite else { return }
		commands.enqueue(.absolute(value))
	}

	private func publish(brightness: Float, touchDate: Bool) {
		if rawBrightness != brightness || touchDate {
			if touchDate { lastChangeAt = Date() }
			rawBrightness = brightness
			animatedBrightness = brightness
		}
	}
}

// (DisplayServices helpers moved into XPC helper)

// MARK: - Keyboard Backlight Controller
@MainActor
final class KeyboardBacklightManager: ObservableObject {
	static let shared = KeyboardBacklightManager()

	@Published private(set) var rawBrightness: Float = 0
	@Published private(set) var lastChangeAt: Date = .distantPast

	private let visibleDuration: TimeInterval = 1.2
	private let client = XPCHelperClient.shared
	private lazy var commands = BrightnessCommandPipeline(io: .init(
		read: { [client] in await client.currentKeyboardBrightness() },
		write: { [client] value in await client.setKeyboardBrightness(value) },
		cached: { [weak self] in self?.rawBrightness ?? 0 },
		publish: { [weak self] value, touchDate in self?.publish(brightness: value, touchDate: touchDate) },
		showHUD: { [weak self] value in
			guard self != nil else { return }
			BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .backlight, value: CGFloat(value))
		}
	))

	private init() { refresh() }

	var shouldShowOverlay: Bool { Date().timeIntervalSince(lastChangeAt) < visibleDuration }

	func refresh() { commands.enqueue(.refresh) }
	func setRelative(delta: Float) { commands.enqueue(.relative(delta)) }
	func setAbsolute(value: Float) {
		guard value.isFinite else { return }
		commands.enqueue(.absolute(value))
	}

	private func publish(brightness: Float, touchDate: Bool) {
		if rawBrightness != brightness || touchDate {
			if touchDate { lastChangeAt = Date() }
			rawBrightness = brightness
		}
	}
}
