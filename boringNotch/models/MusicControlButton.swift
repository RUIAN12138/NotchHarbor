//
//  MusicControlButton.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-16.
//

import Combine
import Defaults
import Foundation

enum MusicControlButton: String, CaseIterable, Identifiable, Codable, Defaults.Serializable {
    case shuffle
    case previous
    case playPause
    case next
    case repeatMode
    case volume
    case favorite
    case goBackward
    case goForward
    case none

    var id: String { rawValue }

    static let defaultLayout: [MusicControlButton] = [
        .none,
        .previous,
        .playPause,
        .next,
        .none
    ]

    static let minSlotCount: Int = 3
    static let maxSlotCount: Int = 5

    static let pickerOptions: [MusicControlButton] = [
        .shuffle,
        .previous,
        .playPause,
        .next,
        .repeatMode,
        .favorite,
        .volume,
        .goBackward,
        .goForward
    ]

    var label: String {
        switch self {
        case .shuffle:
            return "Shuffle"
        case .previous:
            return "Previous"
        case .playPause:
            return "Play/Pause"
        case .next:
            return "Next"
        case .repeatMode:
            return "Repeat"
        case .volume:
            return "Volume"
        case .favorite:
            return "Favorite"
        case .goBackward:
            return "Backward 15s"
        case .goForward:
            return "Forward 15s"
        case .none:
            return "Empty slot"
        }
    }

    var iconName: String {
        switch self {
        case .shuffle:
            return "shuffle"
        case .previous:
            return "backward.fill"
        case .playPause:
            return "playpause"
        case .next:
            return "forward.fill"
        case .repeatMode:
            return "repeat"
        case .volume:
            return "speaker.wave.2.fill"
        case .favorite:
            return "heart"
        case .goBackward:
            return "gobackward.15"
        case .goForward:
            return "goforward.15"
        case .none:
            return ""
        }
    }

    var prefersLargeScale: Bool {
        self == .playPause
    }
}

/// Live mirror of the stored music transport layout.
///
/// `@Default` on its own is enough inside the settings window, but the notch
/// panel lives in a window that spends most of its life collapsed or hidden.
/// When the stored layout changes while that panel is not on screen, SwiftUI has
/// nothing to invalidate, so the panel keeps rendering the layout it was built
/// with until the next relaunch — which reads as "改了个摆设".
///
/// One long-lived subscription owned by this singleton fixes that. It must not
/// live inside `body`: a per-body `onReceive` is torn down and re-created on
/// every invalidation, and whenever the upstream replays its current value on
/// subscribe that becomes an endless rebuild loop (measured at 100% CPU).
@MainActor
final class MusicSlotLayout: ObservableObject {
    static let shared = MusicSlotLayout()

    @Published private(set) var slots: [MusicControlButton]

    private var observation: Task<Void, Never>?

    private init() {
        slots = Defaults[.musicControlSlots]
        observation = Task { [weak self] in
            // `initial: false` keeps the first render from re-assigning the
            // value it already has.
            for await value in Defaults.updates(.musicControlSlots, initial: false) {
                guard let self, !Task.isCancelled else { return }
                guard value != self.slots else { continue }
                self.slots = value
            }
        }
    }

    deinit {
        observation?.cancel()
    }
}
