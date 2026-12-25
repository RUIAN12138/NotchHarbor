//
//  MediaControllerProtocol.swift
//  boringNotch
//
//  Created by Alexander on 2025-03-29.
//

import Foundation
import AppKit
import Combine

@MainActor
protocol MediaControllerProtocol: ObservableObject {
    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> { get }
    var supportsVolumeControl: Bool { get }
    var supportsFavorite: Bool { get }

    func setFavorite(_ favorite: Bool) async
    func play() async
    func pause() async
    func seek(to time: Double) async
    func nextTrack() async
    func previousTrack() async
    func togglePlay() async
    func toggleShuffle() async
    func toggleRepeat() async
    func setShuffle(_ enabled: Bool) async
    func setRepeatMode(_ mode: RepeatMode) async
    func setVolume(_ level: Double) async
    func isActive() -> Bool
    func updatePlaybackInfo() async
    func refreshTimelineOnly() async
}

extension MediaControllerProtocol {
    func setShuffle(_ enabled: Bool) async {
        await toggleShuffle()
    }

    func setRepeatMode(_ mode: RepeatMode) async {
        await toggleRepeat()
    }

    func refreshTimelineOnly() async {
        await updatePlaybackInfo()
    }
}
