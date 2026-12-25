//
//  MusicManager.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 03/08/24.
//
import AppKit
import Carbon
import Combine
import Defaults
import OSLog
import SwiftUI

let defaultImage: NSImage = .init(
    systemSymbolName: "music.note",
    accessibilityDescription: "Album Art"
)!

class MusicManager: ObservableObject {
    struct Source: Identifiable, Equatable {
        let id: String
        let bundleIdentifier: String
        let title: String
        let isPlaying: Bool
    }

    // MARK: - Properties
    static let shared = MusicManager()
    private var cancellables = Set<AnyCancellable>()
    private var controllerCancellables = Set<AnyCancellable>()
    private var debounceIdleTask: Task<Void, Never>?
    private var pausedAt: ContinuousClock.Instant?
    private var lyricsTask: Task<Void, Never>?
    private var timelineResyncTask: Task<Void, Never>?
    private var visibleMusicViewports: Set<UUID> = []
    private var isMusicViewportVisible: Bool { !visibleMusicViewports.isEmpty }
    private var lastAvailablePlayback: PlaybackState?
    private var isDesktopLyricsVisible = false
    private var lyricsRequestID = UUID()
    private var lyricsTrackKey: String?
    private var lyricsAttemptAt = Date.distantPast
    private let lyricsLogger = Logger(subsystem: "app.notchharbor", category: "Lyrics")

    // Helper to check if macOS has removed support for NowPlayingController
    @Published public private(set) var isNowPlayingDeprecated: Bool = false
    private let mediaChecker = MediaChecker()

    // Active controller
    private var activeController: (any MediaControllerProtocol)?
    private var systemController: NowPlayingController?
    private var preferredController: (any MediaControllerProtocol)?
    private var systemState: PlaybackState?
    private var preferredState: PlaybackState?
    private var supplementalControllers: [MediaControllerType: any MediaControllerProtocol] = [:]
    private var supplementalStates: [MediaControllerType: PlaybackState] = [:]
    private var supplementalObservers: [MediaControllerType: AnyCancellable] = [:]
    private var pinnedSourceID: String?
    private var controllerGeneration = UUID()
    private var configuredMediaSource: MediaControllerType?
    private var applyNewMediaSource = false
    private var lastAppliedState: PlaybackState?
    /// Remembers the last actively playing music app so a brief interrupting audio
    /// (browser video, voice message, etc.) that stops does not strand the music page.
    private var lastPlayingMusicSource: (state: PlaybackState, observedAt: Date)?
    private var lastInterruptionRecoveryAt: Date = .distantPast

    fileprivate struct VolumeRoute: Equatable {
        let controllerID: ObjectIdentifier
        let configuration: UUID
        let selection: String?
        let target: NowPlayingController.VolumeTarget?
        let targetGeneration: UUID?
    }

    struct VolumeCommandToken: Equatable {
        fileprivate let route: VolumeRoute
        fileprivate let openingGeneration = UUID()
    }

    @MainActor @Published private(set) var volumeCommandToken: VolumeCommandToken?
    @MainActor private var volumeCommandsEnded = false

    // Published properties for UI
    @Published var songTitle: String = "I'm Handsome"
    @Published var artistName: String = "Me"
    @Published var albumArt: NSImage = defaultImage
    @Published var isPlaying = false
    @Published private(set) var hasPanelMedia = false
    @Published private(set) var sources: [Source] = []
    @Published private(set) var selectedSourceID: String?
    @Published private(set) var isSong = false
    @Published var album: String = "Self Love"
    @Published var isPlayerIdle: Bool = true
    @Published private(set) var isMusicWingVisible: Bool = false
    @Published var animations: BoringAnimations = .init()
    @Published var avgColor: NSColor = .white
    @Published private(set) var artworkAccentColor: NSColor = .white
    @Published var bundleIdentifier: String? = nil
    @Published var songDuration: TimeInterval = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var timestampDate: Date = .init()
    @Published var playbackRate: Double = 1
    @Published var isShuffled: Bool = false
    @Published var repeatMode: RepeatMode = .off
    @Published var volume: Double = 0.5
    @Published var volumeControlSupported: Bool = true
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Published var usingAppIconForArtwork: Bool = false
    @Published var currentLyrics: String = ""
    @Published var isFetchingLyrics: Bool = false
    private(set) var lyricsTimingRevision = 0
    @Published private(set) var lyricAdjustmentMilliseconds = 0
    @Published private(set) var syncedLyrics: [(time: Double, text: String)] = [] {
        didSet { lyricsTimingRevision &+= 1 }
    }
    @Published private(set) var richSyncedLyrics: [MusicLyricText.TimedLine] = []
    private var sourceTimedLyrics: [(time: Double, text: String)] = [] {
        didSet { updateLyricPresentation() }
    }
    private var sourceRichLyrics: [MusicLyricText.TimedLine] = []
    @Published var canFavoriteTrack: Bool = false
    @Published var isFavoriteTrack: Bool = false

    private var artworkData: Data? = nil

    // Store last values at the time artwork was changed
    private var lastArtworkTitle: String = "I'm Handsome"
    private var lastArtworkArtist: String = "Me"
    private var lastArtworkAlbum: String = "Self Love"
    private var lastArtworkBundleIdentifier: String? = nil

    @Published var isFlipping: Bool = false
    private var flipWorkItem: DispatchWorkItem?

    @Published var isTransitioning: Bool = false
    private var transitionWorkItem: DispatchWorkItem?

    // MARK: - Initialization
    init() {
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundle = app.bundleIdentifier else { return }
                if self.lastAvailablePlayback?.bundleIdentifier == bundle {
                    self.lastAvailablePlayback = nil
                    self.lastAppliedState = nil
                }
                if self.systemState?.bundleIdentifier == bundle { self.systemState = nil }
                if self.preferredState?.bundleIdentifier == bundle { self.preferredState = nil }
                self.refreshSupplementalSources()
                self.selectPlayback()
            }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundle = app.bundleIdentifier,
                      Self.supplementalApps.values.contains(bundle) else { return }
                self.refreshSupplementalSources()
            }
            .store(in: &cancellables)
        Defaults.publisher(.enableLyrics)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshLyrics() }
            }
            .store(in: &cancellables)

        Defaults.publisher(.waitInterval, options: [])
            .removeDuplicates(by: { $0.newValue == $1.newValue })
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isPlaying, self.pausedAt != nil else { return }
                    self.updateIdleState(state: false)
                }
            }
            .store(in: &cancellables)

        // Initialize deprecation check asynchronously
        Task { @MainActor in
            do {
                self.isNowPlayingDeprecated = try await self.mediaChecker.checkDeprecationStatus()
                print("Deprecation check completed: \(self.isNowPlayingDeprecated)")
            } catch {
                print("Failed to check deprecation status: \(error). Defaulting to false.")
                self.isNowPlayingDeprecated = false
            }
            
            // The key's default depends on the deprecation check and MusicManager.shared.
            // Observe only after singleton initialization, never from a settings view.
            self.observeMediaPreference()
        }
    }

    deinit {
        releaseResources()
    }

    @MainActor
    public func destroy() {
        volumeCommandsEnded = true
        if volumeCommandToken != nil { volumeCommandToken = nil }
        releaseResources()
    }

    private func releaseResources() {
        debounceIdleTask?.cancel()
        lyricsTask?.cancel()
        timelineResyncTask?.cancel()
        cancellables.removeAll()
        controllerCancellables.removeAll()
        supplementalObservers.removeAll()
        supplementalControllers.removeAll()
        supplementalStates.removeAll()
        flipWorkItem?.cancel()
        transitionWorkItem?.cancel()

        // Release active controller
        activeController = nil
        preferredController = nil
        systemController = nil
    }

    // MARK: - Setup Methods
    @MainActor
    private func observeMediaPreference() {
        Defaults.publisher(.mediaController, options: [])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.setActiveControllerBasedOnPreference() }
            .store(in: &cancellables)
        setActiveControllerBasedOnPreference()
    }

    @MainActor
    private func setActiveControllerBasedOnPreference() {
        let preference = Defaults[.mediaController]
        guard preference != configuredMediaSource else { return }
        applyNewMediaSource = configuredMediaSource != nil
        configuredMediaSource = preference
        if applyNewMediaSource { pinnedSourceID = nil }
        controllerCancellables.removeAll()
        controllerGeneration = UUID()
        if !isNowPlayingDeprecated && systemController == nil {
            systemController = NowPlayingController()
        }
        switch preference {
        case .nowPlaying:
            preferredController = systemController == nil ? AppleMusicController() : nil
        case .appleMusic: preferredController = AppleMusicController()
        case .spotify: preferredController = SpotifyController()
        case .youtubeMusic: preferredController = YouTubeMusicController()
        }

        preferredState = nil
        activeController = preferredController ?? systemController
        refreshVolumeCommandToken()
        if let systemController { observe(systemController, system: true) }
        if let preferredController { observe(preferredController, system: false) }
        refreshSupplementalSources()
        forceUpdate()
    }

    private static let supplementalApps: [MediaControllerType: String] = [
        .appleMusic: "com.apple.Music", .spotify: "com.spotify.client",
    ]

    @MainActor
    private func refreshSupplementalSources() {
        let preference = Defaults[.mediaController]
        for (kind, bundle) in Self.supplementalApps {
            let isPreferred = kind == preference
                || (kind == .appleMusic && preferredController is AppleMusicController)
                || (kind == .spotify && preferredController is SpotifyController)
            let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
            if isPreferred || !isRunning {
                supplementalObservers[kind] = nil
                supplementalControllers[kind] = nil
                supplementalStates[kind] = nil
                continue
            }
            guard supplementalControllers[kind] == nil else { continue }
            // Existing automation permission can be reused without prompting
            // or launching an application during passive media detection.
            let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
            guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
                continue
            }
            let controller: any MediaControllerProtocol = kind == .appleMusic ? AppleMusicController() : SpotifyController()
            supplementalControllers[kind] = controller
            supplementalObservers[kind] = controller.playbackStatePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak controller] state in
                    guard let self, let controller, self.supplementalControllers[kind] === controller else { return }
                    self.supplementalStates[kind] = state
                    self.selectPlayback()
                }
        }
    }

    @MainActor
    private func observe(_ controller: any MediaControllerProtocol, system: Bool) {
        let generation = controllerGeneration
        controller.playbackStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.controllerGeneration == generation else { return }
                if system { self.systemState = state } else { self.preferredState = state }
                self.selectPlayback()
            }
            .store(in: &controllerCancellables)
    }

    @MainActor
    private func selectPlayback() {
        typealias Candidate = MusicSourceRouting.Candidate
        var routes: [String: any MediaControllerProtocol] = [:]
        var candidates: [Candidate] = []
        if let systemState {
            let sysBundle = systemState.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isMusic = systemState.isMusicApp == true || systemState.isSong
            if systemState.isPlaying && isMusic && !sysBundle.isEmpty {
                lastPlayingMusicSource = (systemState, Date())
            } else if !systemState.isPlaying,
                      let cached = lastPlayingMusicSource,
                      cached.state.bundleIdentifier.lowercased() == sysBundle {
                // The music app itself explicitly paused/stopped.
                lastPlayingMusicSource = nil
            }
            candidates.append(Candidate(state: systemState, direct: false))
        }
        if let preferredState, let preferredController {
            let candidate = Candidate(state: preferredState, direct: true)
            candidates.append(candidate)
            routes[candidate.id] = preferredController
        }
        for (kind, state) in supplementalStates {
            let candidate = Candidate(state: state, direct: true)
            candidates.append(candidate)
            routes[candidate.id] = supplementalControllers[kind]
        }
        // If MediaRemote switched to an interrupting audio that has now stopped,
        // while a previously playing music app is still running in the background,
        // restore the music app as an active candidate and refresh supplemental sources.
        if let sys = systemState, !sys.isPlaying,
           let cached = lastPlayingMusicSource {
            let cachedBundle = cached.state.bundleIdentifier
            let cachedID = cachedBundle.lowercased()
            let sysID = sys.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isDifferentSource = !cachedID.isEmpty && cachedID != sysID
            let stillFresh = Date().timeIntervalSince(cached.observedAt) < 1800
            let appStillRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: cachedBundle).isEmpty
            let alreadyInCandidates = candidates.contains { $0.id == cachedID }
            if isDifferentSource && stillFresh && appStillRunning && !alreadyInCandidates {
                var restored = cached.state
                let delta = max(0, Date().timeIntervalSince(restored.lastUpdated))
                let rate = restored.playbackRate > 0 ? restored.playbackRate : 1.0
                if restored.duration > 0 {
                    restored.currentTime = min(restored.duration, restored.currentTime + delta * rate)
                } else {
                    restored.currentTime += delta * rate
                }
                restored.lastUpdated = Date()
                restored.isPlaying = true
                candidates.append(Candidate(state: restored, direct: false))
                if Date().timeIntervalSince(lastInterruptionRecoveryAt) >= 2.0 {
                    lastInterruptionRecoveryAt = Date()
                    refreshSupplementalSources()
                    let supps = Array(supplementalControllers.values)
                    Task { @MainActor in
                        for ctrl in supps { await ctrl.updatePlaybackInfo() }
                    }
                }
            } else if !appStillRunning || !stillFresh {
                lastPlayingMusicSource = nil
            }
        }
        let available = MusicSourceRouting.available(candidates)
        let summaries = available.map { Source(id: $0.id, bundleIdentifier: $0.state.bundleIdentifier,
                                                title: $0.state.title, isPlaying: $0.state.isPlaying) }
        if summaries != sources { sources = summaries }
        if let pinnedSourceID, !available.contains(where: { $0.id == pinnedSourceID }) { self.pinnedSourceID = nil }
        let preferredID = preferredState.map { Candidate(state: $0, direct: true).id }
        // A fresh preference outranks the previous track once, when its controller
        // actually reports media. Never pull playback away from an active source
        // simply because the newly selected player is paused or not running.
        let explicitID = applyNewMediaSource
            ? (preferredController == nil ? systemState.map { Candidate(state: $0, direct: false).id } : preferredID)
            : nil
        let selected = MusicSourceRouting.selected(in: available, pinned: pinnedSourceID,
                                                   previous: selectedSourceID, preferred: preferredID,
                                                   explicit: explicitID)
        if let explicitID, available.contains(where: { $0.id == explicitID }) {
            applyNewMediaSource = false
        }
        if selectedSourceID != selected?.id { selectedSourceID = selected?.id }
        let route = selected.flatMap { $0.direct ? routes[$0.id] : systemController }
        let previousController = activeController
        activeController = route ?? preferredController ?? systemController
        let state = selected?.state ?? PlaybackState(bundleIdentifier: "", title: "", artist: "", album: "")
        if lastAppliedState != state || previousController !== activeController {
            lastAppliedState = state
            updateFromPlaybackState(state)
            if previousController !== activeController { updateTimelineResyncSchedule() }
        }
        refreshVolumeCommandToken()
    }

    @MainActor
    func selectSource(_ id: String) {
        guard sources.contains(where: { $0.id == id }) else { return }
        applyNewMediaSource = false
        pinnedSourceID = id
        selectPlayback()
        Task { @MainActor [weak self] in await self?.refreshTimelinePosition() }
    }

    // MARK: - Update Methods
    @MainActor
    private func updateFromPlaybackState(_ state: PlaybackState) {
        if state.hasPanelMedia {
            lastAvailablePlayback = state
        } else if var previous = lastAvailablePlayback,
                  !previous.bundleIdentifier.isEmpty,
                  !NSRunningApplication.runningApplications(withBundleIdentifier: previous.bundleIdentifier).isEmpty {
            previous.isPlaying = false
            previous.currentTime = elapsedTime
            previous.lastUpdated = Date()
            updateFromPlaybackState(previous)
            return
        }
        if hasPanelMedia != state.hasPanelMedia { hasPanelMedia = state.hasPanelMedia }
        let kindChanged = isSong != state.isSong
        if kindChanged { isSong = state.isSong }
        let canAdjustVolume = activeController?.supportsVolumeControl ?? false
        let canFavorite = state.isSong && (activeController?.supportsFavorite ?? false)
        if volumeControlSupported != canAdjustVolume { volumeControlSupported = canAdjustVolume }
        if canFavoriteTrack != canFavorite { canFavoriteTrack = canFavorite }

        // Check for playback state changes (playing/paused) — 覆盖音乐与其他任意音频源
        if state.isPlaying != self.isPlaying {
            NSLog("Playback state changed: \(state.isPlaying ? "Playing" : "Paused")")
            harborAnimate(HarborMotion.smooth) {
                self.isPlaying = state.isPlaying
                self.updateIdleState(state: state.isPlaying)
            }
            updateTimelineResyncSchedule()
        } else if state.isPlaying && !self.isMusicWingVisible {
            harborAnimate(HarborMotion.smooth) {
                self.updateIdleState(state: true)
            }
        } else if !state.isPlaying && !state.hasPanelMedia && self.isMusicWingVisible && self.debounceIdleTask == nil {
            harborAnimate(HarborMotion.smooth) {
                self.updateIdleState(state: false)
            }
        }

        let preserveDuringLinger = !state.hasPanelMedia && !state.isPlaying && self.isMusicWingVisible

        // Check for changes in track metadata using last artwork change values
        let titleChanged = state.title != self.lastArtworkTitle
        let artistChanged = state.artist != self.lastArtworkArtist
        let albumChanged = state.album != self.lastArtworkAlbum
        let bundleChanged = state.bundleIdentifier != self.lastArtworkBundleIdentifier

        // Check for artwork changes
        let artworkChanged = state.artwork != self.artworkData
        let hasContentChange = titleChanged || artistChanged || albumChanged || artworkChanged || bundleChanged

        // Handle artwork and visual transitions for changed content (关闭音乐/音频停留期间保留最后封面不清空)
        if hasContentChange && !preserveDuringLinger {
            self.triggerFlipAnimation()

            if artworkChanged, let artwork = state.artwork {
                self.updateArtwork(artwork)
            } else if state.artwork == nil || ((titleChanged || bundleChanged) && !artworkChanged && (state.isMusicApp == false || bundleChanged)) {
                // 切歌或切换浏览器标签页后若无新封面（或浏览器沿用上一个视频的缓存封面字节），回退为应用图标避免封面错位
                self.usingAppIconForArtwork = true
                self.updateAlbumArt(newAlbumArt: AppIconAsNSImage(for: state.bundleIdentifier) ?? defaultImage)
            }
            self.artworkData = state.artwork

            self.lastArtworkTitle = state.title
            self.lastArtworkArtist = state.artist
            self.lastArtworkAlbum = state.album
            self.lastArtworkBundleIdentifier = state.bundleIdentifier

            // Only update sneak peek if there's actual content and something changed
            if state.isPlaying && state.hasMedia {
            }

        }

        let timeChanged = state.currentTime != self.elapsedTime
        let durationChanged = state.duration != self.songDuration
        let playbackRateChanged = state.playbackRate != self.playbackRate
        let shuffleChanged = state.isShuffled != self.isShuffled
        let repeatModeChanged = state.repeatMode != self.repeatMode
        let volumeChanged = state.volume != self.volume
        
        if !preserveDuringLinger {
            if state.title != self.songTitle {
                self.songTitle = state.title
            }

            if state.artist != self.artistName {
                self.artistName = state.artist
            }

            if state.album != self.album {
                self.album = state.album
            }
        }

        if timeChanged {
            self.elapsedTime = state.currentTime
        }

        if durationChanged {
            self.songDuration = state.duration
        }

        if playbackRateChanged {
            self.playbackRate = state.playbackRate
        }
        
        if shuffleChanged {
            self.isShuffled = state.isShuffled
        }

        if state.bundleIdentifier != self.bundleIdentifier {
            self.bundleIdentifier = state.bundleIdentifier
        }

        if repeatModeChanged {
            self.repeatMode = state.repeatMode
        }
        if state.isFavorite != self.isFavoriteTrack {
            self.isFavoriteTrack = state.isFavorite
        }
        
        if volumeChanged {
            self.volume = state.volume
        }
        
        self.timestampDate = state.lastUpdated
        if kindChanged || titleChanged || artistChanged || albumChanged || bundleChanged || (durationChanged && state.duration > 0 && currentLyrics.isEmpty && syncedLyrics.isEmpty) {
            fetchLyricsIfAvailable(bundleIdentifier: state.bundleIdentifier, title: state.title,
                                  artist: state.artist, album: state.album, duration: state.duration)
        }
    }

    func toggleFavoriteTrack() {
        guard canFavoriteTrack else { return }
        // Toggle based on current state
        setFavorite(!isFavoriteTrack)
    }

    @MainActor
    private func toggleAppleMusicFavorite() async {
        let script = """
        tell application \"Music\"
            if it is running then
                try
                    set loved of current track to (not loved of current track)
                    return loved of current track
                on error
                    return false
                end try
            else
                return false
            end if
        end tell
        """

        if let result = try? await AppleScriptHelper.execute(script) {
            let loved = result.booleanValue
            self.isFavoriteTrack = loved
            self.forceUpdate()
        }
    }

    func setFavorite(_ favorite: Bool) {
        guard canFavoriteTrack else { return }
        sendMediaCommand { controller in
            await controller.setFavorite(favorite)
            try? await Task.sleep(for: .milliseconds(150))
            await controller.updatePlaybackInfo()
        }
    }

    /// Placeholder dislike function
    func dislikeCurrentTrack() {
        setFavorite(false)
    }

    // MARK: - Lyrics
    // The panel preference must not disable a separately opened desktop window.
    private var needsLyrics: Bool { Defaults[.enableLyrics] || isDesktopLyricsVisible }

    @MainActor
    func refreshLyrics() {
        guard needsLyrics else { resetLyrics(); return }
        guard isPlaying || (songDuration.isFinite && songDuration > 0)
                || !(bundleIdentifier ?? "").isEmpty else { return }
        fetchLyricsIfAvailable(bundleIdentifier: bundleIdentifier, title: songTitle,
                              artist: artistName, album: album, duration: songDuration)
    }

    @MainActor
    private func resetLyrics() {
        guard lyricsTrackKey != nil || isFetchingLyrics || !currentLyrics.isEmpty || !syncedLyrics.isEmpty else { return }
        lyricsTask?.cancel()
        lyricsTask = nil
        lyricsRequestID = UUID()
        lyricsTrackKey = nil
        currentLyrics = ""
        lyricAdjustmentMilliseconds = 0
        sourceRichLyrics = []
        sourceTimedLyrics = []
        isFetchingLyrics = false
    }

    @MainActor
    private func applyParsedLyrics(lrc: String, yrc: String? = nil, tlyric: String? = nil, plainFallback: String? = nil) -> Bool {
        let rich = MusicLyricText.parseRich(lrc: lrc, yrc: yrc, tlyric: tlyric)
        let timed = rich.isEmpty ? parseLRC(lrc) : rich.map { (time: $0.time, text: $0.text) }
        sourceRichLyrics = rich
        sourceTimedLyrics = timed
        if let plainFallback, (!timed.isEmpty || currentLyrics.isEmpty) {
            currentLyrics = MusicLyricText.simplified(plainFallback)
        }
        return !timed.isEmpty
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x3400...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    @MainActor
    private func fetchLyricsIfAvailable(bundleIdentifier: String?, title: String, artist: String, album: String,
                                        duration: TimeInterval, retry: Bool = false) {
        let seconds = duration.isFinite ? min(864_000, max(0, duration)) : 0
        let key = [bundleIdentifier ?? "", title, artist, album, String(Int(seconds))].joined(separator: "\u{1F}")
        guard needsLyrics, isSong, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            resetLyrics()
            return
        }
        if key == lyricsTrackKey && (isFetchingLyrics || !syncedLyrics.isEmpty || (!retry && Date().timeIntervalSince(lyricsAttemptAt) < 30)) { return }
        lyricsTask?.cancel()
        let requestID = UUID()
        lyricsRequestID = requestID
        lyricsTrackKey = key
        lyricAdjustmentMilliseconds = MusicLyricCalibration.load(trackKey: key)
        lyricsAttemptAt = Date()
        isFetchingLyrics = true
        currentLyrics = ""
        sourceRichLyrics = []
        sourceTimedLyrics = []
        lyricsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if bundleIdentifier?.contains("com.apple.Music") == true {
                do {
                    let script = """
                    tell application \"Music\"
                        if it is running then
                            if player state is playing or player state is paused then
                                try
                                    set l to lyrics of current track
                                    if l is missing value then
                                        return \"\"
                                    else
                                        return l
                                    end if
                                on error
                                    return \"\"
                                end try
                            else
                                return \"\"
                            end if
                        else
                            return \"\"
                        end if
                    end tell
                    """
                    if let result = try await AppleScriptHelper.execute(script),
                       let lyrics = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !lyrics.isEmpty {
                        guard self.lyricsRequestID == requestID, !Task.isCancelled else { return }
                        self.currentLyrics = MusicLyricText.simplified(lyrics)
                        if self.applyParsedLyrics(lrc: lyrics, plainFallback: lyrics) {
                            self.isFetchingLyrics = false
                            return
                        }
                    }
                } catch { /* Continue to the existing public lyrics source. */ }
            }
            guard self.lyricsRequestID == requestID, !Task.isCancelled else { return }
            let bundleLower = bundleIdentifier?.lowercased() ?? ""
            let preferNetEase = bundleLower.contains("netease") || bundleLower.contains("qqmusic")
                || Self.containsCJK(title) || Self.containsCJK(artist)
            if preferNetEase,
               let netease = await self.fetchNetEaseLyrics(title: title, artist: artist, album: album, duration: duration) {
                guard self.lyricsRequestID == requestID, !Task.isCancelled else { return }
                if self.applyParsedLyrics(lrc: netease.lrc, yrc: netease.yrc, tlyric: netease.tlyric) {
                    self.isFetchingLyrics = false
                    self.lyricsLogger.info("Loaded \(self.syncedLyrics.count, privacy: .public) timed lines from NetEase")
                    return
                }
            }
            guard self.lyricsRequestID == requestID, !Task.isCancelled else { return }
            await self.fetchLyricsFromWeb(title: title, artist: artist, duration: duration, requestID: requestID)
            if !preferNetEase, self.lyricsRequestID == requestID, !Task.isCancelled, self.syncedLyrics.isEmpty,
               let netease = await self.fetchNetEaseLyrics(title: title, artist: artist, album: album, duration: duration) {
                guard self.lyricsRequestID == requestID, !Task.isCancelled else { return }
                if self.applyParsedLyrics(lrc: netease.lrc, yrc: netease.yrc, tlyric: netease.tlyric) {
                    self.isFetchingLyrics = false
                    self.lyricsLogger.info("Loaded \(self.syncedLyrics.count, privacy: .public) fallback timed lines from NetEase")
                    return
                }
            }
            guard !retry, self.lyricsRequestID == requestID, self.syncedLyrics.isEmpty else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, self.lyricsRequestID == requestID, self.syncedLyrics.isEmpty, self.isPlaying else {
                return
            }
            self.fetchLyricsIfAvailable(bundleIdentifier: bundleIdentifier, title: title, artist: artist,
                                       album: album, duration: duration, retry: true)
        }
    }

    private func fetchNetEaseLyrics(title: String, artist: String, album: String, duration: Double) async -> (lrc: String, yrc: String?, tlyric: String?)? {
        guard !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        func get(_ path: String, _ query: [URLQueryItem]) async throws -> [String: Any] {
            var address = URLComponents()
            address.scheme = "https"
            address.host = "music.163.com"
            address.path = path
            address.queryItems = query
            guard let url = address.url else { throw URLError(.badURL) }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 2_000_000,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw URLError(.badServerResponse)
            }
            return json
        }
        let queries = [
            (path: "/api/search/get", term: title + " " + artist),
            (path: "/api/cloudsearch/pc", term: title)
        ]
        var attempted = Set<Int>()
        for query in queries {
            guard !Task.isCancelled else { return nil }
            let result = try? await get(query.path, [
                .init(name: "s", value: query.term), .init(name: "type", value: "1"),
                .init(name: "limit", value: "12")
            ])
            let songs = (result?["result"] as? [String: Any])?["songs"] as? [[String: Any]] ?? []
            let ids = LyricsRecordSelection.netEaseIDs(songs, title: title, artist: artist, album: album, duration: duration)
            for id in ids.prefix(3) where attempted.insert(id).inserted {
                guard !Task.isCancelled else { return nil }
                guard let lyric = try? await get("/api/song/lyric", [
                    .init(name: "id", value: String(id)),
                    .init(name: "lv", value: "1"),
                    .init(name: "yv", value: "1"),
                    .init(name: "tv", value: "1")
                ]) else { continue }
                let lrc = (lyric["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
                let yrc = (lyric["yrc"] as? [String: Any])?["lyric"] as? String
                let tlyric = (lyric["tlyric"] as? [String: Any])?["lyric"] as? String
                let hasLrc = MusicLyricText.parse(lrc).contains(where: { !$0.text.isEmpty })
                let hasYrc = yrc.map { MusicLyricText.parseYRC($0).contains(where: { !$0.text.isEmpty }) } ?? false
                guard hasLrc || hasYrc else { continue }
                let cleanTlyric = tlyric?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (lrc: lrc, yrc: hasYrc ? yrc : nil, tlyric: (cleanTlyric?.isEmpty == false) ? cleanTlyric : nil)
            }
        }
        return nil
    }

    @MainActor
    private func fetchLyricsFromWeb(title: String, artist: String, duration: TimeInterval, requestID: UUID) async {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        guard let url = components.url else {
            if lyricsRequestID == requestID { isFetchingLyrics = false }
            return
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            guard lyricsRequestID == requestID, !Task.isCancelled else { return }
            defer { isFetchingLyrics = false }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 2_000_000,
                  let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let record = LyricsRecordSelection.best(records, title: title, artist: artist, duration: duration) else { return }
            let plain = (record["plainLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let synced = (record["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rich = MusicLyricText.parseRich(lrc: synced)
            let timed = rich.isEmpty ? parseLRC(synced) : rich.map { (time: $0.time, text: $0.text) }
            if !timed.isEmpty { lyricsLogger.info("Loaded \(timed.count, privacy: .public) timed lines from LRCLIB") }
            if !timed.isEmpty || currentLyrics.isEmpty {
                currentLyrics = MusicLyricText.simplified(plain.isEmpty ? synced : plain)
            }
            sourceRichLyrics = rich
            sourceTimedLyrics = timed
        } catch {
            guard lyricsRequestID == requestID, !Task.isCancelled else { return }
            isFetchingLyrics = false
        }
    }

    // MARK: - Synced lyrics helpers
    var lyricTimingTrackKey: String? { lyricsTrackKey }

    @MainActor
    func adjustLyricTiming(to milliseconds: Int, for trackKey: String?) {
        guard let trackKey, trackKey == lyricsTrackKey, !sourceTimedLyrics.isEmpty else { return }
        let value = MusicLyricCalibration.clamp(milliseconds)
        guard lyricAdjustmentMilliseconds != value else { return }
        lyricAdjustmentMilliseconds = value
        MusicLyricCalibration.save(value, trackKey: trackKey)
        updateLyricPresentation()
    }

    private func updateLyricPresentation() {
        richSyncedLyrics = MusicLyricCalibration.adjustedRich(sourceRichLyrics, by: lyricAdjustmentMilliseconds)
        syncedLyrics = MusicLyricCalibration.adjusted(sourceTimedLyrics, by: lyricAdjustmentMilliseconds)
    }

    @MainActor
    func setMusicViewportVisible(_ visible: Bool, id: UUID) {
        let wasVisible = isMusicViewportVisible
        if visible { visibleMusicViewports.insert(id) }
        else { visibleMusicViewports.remove(id) }
        guard wasVisible != isMusicViewportVisible else { return }
        if isMusicViewportVisible {
            refreshSupplementalSources()
            Task { @MainActor [weak self] in
                await self?.refreshTimelinePosition()
            }
        }
        updateTimelineResyncSchedule()
    }

    @MainActor
    func setDesktopLyricsVisible(_ visible: Bool) {
        guard isDesktopLyricsVisible != visible else { return }
        isDesktopLyricsVisible = visible
        if visible || !needsLyrics { refreshLyrics() }
        if visible {
            Task { @MainActor [weak self] in await self?.refreshTimelinePosition() }
        }
        updateTimelineResyncSchedule()
    }

    @MainActor
    func refreshTimelinePosition() async {
        if let systemController, activeController === systemController {
            await systemController.refreshTimelineOnly()
        } else if let controller = activeController, controller.isActive() {
            await controller.refreshTimelineOnly()
        }
    }

    @MainActor
    private func updateTimelineResyncSchedule() {
        timelineResyncTask?.cancel()
        timelineResyncTask = nil
        let needsBackgroundPoll = activeController is AppleMusicController || activeController is SpotifyController
        guard isPlaying, isMusicViewportVisible || isDesktopLyricsVisible || needsBackgroundPoll else { return }
        timelineResyncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying else { break }
                let duration = self.songDuration
                let nearTrackEnd = duration.isFinite && duration > 0
                    && self.estimatedPlaybackPosition() >= max(0, duration - 1.2)
                let interval: Duration = nearTrackEnd
                    ? .milliseconds(450)
                    : ((self.isMusicViewportVisible || self.isDesktopLyricsVisible) ? .milliseconds(2000) : .seconds(5))
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.isPlaying else { break }
                await self.refreshTimelinePosition()
            }
        }
    }

    func seek(toLyric timestamp: TimeInterval) {
        guard timestamp.isFinite else { return }
        seek(to: songDuration.isFinite && songDuration > 0 ? min(timestamp, songDuration) : timestamp)
    }

    private func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        MusicLyricText.parse(lrc)
    }

    func lyricLine(at elapsed: Double) -> String {
        MusicLyricTimeline.frame(lines: syncedLyrics, plain: currentLyrics, elapsed: elapsed).current
    }

    private func triggerFlipAnimation() {
        // Cancel any existing animation
        flipWorkItem?.cancel()

        // Create a new animation
        let workItem = DispatchWorkItem { [weak self] in
            self?.isFlipping = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self?.isFlipping = false
            }
        }

        flipWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func updateArtwork(_ artworkData: Data) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if let artworkImage = NSImage(data: artworkData) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.artworkData == artworkData else { return }
                    self.usingAppIconForArtwork = false
                    self.updateAlbumArt(newAlbumArt: artworkImage)
                }
            }
        }
    }

    @MainActor
    private func updateIdleState(state: Bool) {
        debounceIdleTask?.cancel()
        debounceIdleTask = nil
        if state {
            pausedAt = nil
            isPlayerIdle = false
            isMusicWingVisible = true
            return
        }

        // Changing the timeout while paused adjusts the original deadline.
        let now = ContinuousClock.now
        let start = pausedAt ?? now
        let limit = Defaults[.waitInterval]
        let deadline = start.advanced(by: .seconds(limit.isFinite ? min(60, max(0, limit)) : 15))
        guard deadline > now else {
            finishMusicLinger()
            return
        }
        pausedAt = start
        debounceIdleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self, !self.isPlaying else { return }
            harborAnimate(HarborMotion.smooth) { self.finishMusicLinger() }
        }
    }

    @MainActor
    private func finishMusicLinger() {
        pausedAt = nil
        debounceIdleTask = nil
        isPlayerIdle = true
        isMusicWingVisible = false
    }

    private var workItem: DispatchWorkItem?

    func updateAlbumArt(newAlbumArt: NSImage) {
        workItem?.cancel()
        harborAnimate(HarborMotion.smooth) {
            self.albumArt = newAlbumArt
            self.calculateAverageColor()
        }
    }

    // MARK: - Playback Position Estimation
    public func estimatedPlaybackPosition(at date: Date = Date()) -> TimeInterval {
        PlaybackPositionClock.position(elapsed: elapsedTime, anchor: timestampDate,
                                       rate: playbackRate, playing: isPlaying,
                                       duration: songDuration, repeatOne: repeatMode == .one, now: date)
    }

    func calculateAverageColor() {
        let artwork = albumArt
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let color = ColorThief.getColor(from: artwork, quality: 16)?.makeNSColor()
            DispatchQueue.main.async {
                guard let self, self.albumArt === artwork else { return }
                self.artworkAccentColor = color ?? self.avgColor
            }
        }
        artwork.averageColor { [weak self] color in
            DispatchQueue.main.async {
                guard let self, self.albumArt === artwork else { return }
                harborAnimate(HarborMotion.smooth) {
                    self.avgColor = color ?? .white
                    if color == nil { self.artworkAccentColor = .white }
                }
            }
        }
    }

    // MARK: - Public Methods for controlling playback
    private var commandController: (any MediaControllerProtocol)? {
        if selectedSourceID == nil && hasPanelMedia {
            // The paused card may outlive its independently routable session.
            guard activeController === systemController else { return nil }
        }
        if let systemController, activeController === systemController, hasPanelMedia {
            let live = MusicSourceRouting.Candidate(state: systemController.playbackState, direct: false).id
            let shown = selectedSourceID ?? lastAvailablePlayback.map { MusicSourceRouting.Candidate(state: $0, direct: false).id }
            guard live == shown else { return nil }
        }
        return activeController
    }

    private func sendMediaCommand(_ action: @escaping (any MediaControllerProtocol) async -> Void) {
        guard let controller = commandController else { return }
        let source = selectedSourceID
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.selectedSourceID == source,
                  self.commandController === controller else { return }
            await action(controller)
        }
    }

    func playPause() { togglePlay() }
    func play() { sendMediaCommand { await $0.play() } }
    func pause() { sendMediaCommand { await $0.pause() } }
    func toggleShuffle() { sendMediaCommand { await $0.toggleShuffle() } }
    func toggleRepeat() { sendMediaCommand { await $0.toggleRepeat() } }

    /// 单键循环切换播放模式：列表循环 → 单曲循环 → 随机播放 → 顺序播放
    func cyclePlaybackMode() {
        let nextShuffle: Bool
        let nextRepeat: RepeatMode
        if isShuffled {
            // 随机播放 → 顺序播放
            nextShuffle = false
            nextRepeat = .off
        } else {
            switch repeatMode {
            case .off:
                // 顺序播放 → 列表循环
                nextShuffle = false
                nextRepeat = .all
            case .all:
                // 列表循环 → 单曲循环
                nextShuffle = false
                nextRepeat = .one
            case .one:
                // 单曲循环 → 随机播放
                nextShuffle = true
                nextRepeat = .off
            }
        }
        let prevShuffle = isShuffled
        let prevRepeat = repeatMode
        isShuffled = nextShuffle
        repeatMode = nextRepeat
        sendMediaCommand { controller in
            if prevShuffle != nextShuffle {
                await controller.setShuffle(nextShuffle)
            }
            if prevRepeat != nextRepeat {
                await controller.setRepeatMode(nextRepeat)
            }
        }
    }

    func togglePlay() { sendMediaCommand { await $0.togglePlay() } }
    func nextTrack() { sendMediaCommand { await $0.nextTrack() } }
    func previousTrack() { sendMediaCommand { await $0.previousTrack() } }

    func seek(to position: TimeInterval) {
        guard let controller = commandController else { return }
        let clamped = songDuration.isFinite && songDuration > 0 ? min(max(0, position), songDuration) : max(0, position)
        let source = selectedSourceID
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.selectedSourceID == source,
                  self.commandController === controller else { return }
            self.elapsedTime = clamped
            self.timestampDate = Date()
            await controller.seek(to: clamped)
        }
    }
    func skip(seconds: TimeInterval) {
        let newPos = min(max(0, estimatedPlaybackPosition() + seconds), songDuration)
        seek(to: newPos)
    }
    
    @MainActor
    private func liveVolumeRoute() -> VolumeRoute? {
        guard !volumeCommandsEnded, let controller = commandController, controller.supportsVolumeControl else { return nil }
        let system = controller as? NowPlayingController
        return VolumeRoute(controllerID: ObjectIdentifier(controller), configuration: controllerGeneration,
                           selection: selectedSourceID, target: system?.volumeTarget,
                           targetGeneration: system?.volumeTargetGeneration)
    }

    @MainActor
    private func refreshVolumeCommandToken() {
        let route = liveVolumeRoute()
        guard route != volumeCommandToken?.route else { return }
        volumeCommandToken = route.map { VolumeCommandToken(route: $0) }
    }

    @MainActor
    private func isCurrentVolumeToken(_ token: VolumeCommandToken) -> Bool {
        volumeCommandToken == token && liveVolumeRoute() == token.route
    }

    @MainActor
    func setVolume(to level: Double, expected token: VolumeCommandToken) {
        guard level.isFinite, isCurrentVolumeToken(token), let controller = activeController else { return }
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.activeController === controller, self.isCurrentVolumeToken(token) else { return }
            if let system = controller as? NowPlayingController {
                guard let target = token.route.target, let generation = token.route.targetGeneration else { return }
                await system.setVolume(level, target: target, generation: generation) { [weak self] in
                    self?.isCurrentVolumeToken(token) == true
                }
            } else {
                await controller.setVolume(min(1, max(0, level)))
            }
        }
    }

    @MainActor
    func setVolume(to level: Double) {
        guard let token = volumeCommandToken else { return }
        setVolume(to: level, expected: token)
    }
    func openMusicApp() {
        guard let bundleID = bundleIdentifier else {
            print("Error: appBundleIdentifier is nil")
            return
        }

        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            workspace.openApplication(at: appURL, configuration: configuration) { (app, error) in
                if let error = error {
                    print("Failed to launch app with bundle ID: \(bundleID), error: \(error)")
                } else {
                    print("Launched app with bundle ID: \(bundleID)")
                }
            }
        } else {
            print("Failed to find app with bundle ID: \(bundleID)")
        }
    }

    func forceUpdate() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            async let systemRefresh: Void? = systemController?.updatePlaybackInfo()
            if let controller = preferredController, controller.isActive() {
                if let youtubeController = controller as? YouTubeMusicController {
                    await youtubeController.pollPlaybackState()
                } else {
                    await controller.updatePlaybackInfo()
                }
            }
            _ = await systemRefresh
            await self.syncVolumeFromActiveApp()
        }
    }
    
    
    @MainActor
    private func syncVolumeFromActiveApp() async {
        guard let bundleID = bundleIdentifier, let controller = commandController,
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return }
        let source = selectedSourceID
        
        var script: String?
        if bundleID == "com.apple.Music" {
            script = "tell application \"Music\" to get sound volume"
        } else if bundleID == "com.spotify.client" {
            script = "tell application \"Spotify\" to get sound volume"
        } else {
            // For unsupported apps, don't sync volume
            return
        }
        
        guard let script, let result = try? await AppleScriptHelper.execute(script),
              !Task.isCancelled, bundleIdentifier == bundleID, selectedSourceID == source,
              commandController === controller else { return }
        let currentVolume = Double(result.int32Value) / 100.0
        if abs(currentVolume - volume) > 0.01 { volume = currentVolume }
    }
}


/// Convert Han variants once on receipt; foreign words are not translated.
enum MusicLyricText {
    struct TimedWord: Equatable {
        let text: String
        let startTime: Double
        let endTime: Double
    }

    struct TimedLine: Equatable {
        let time: Double
        let endTime: Double?
        let text: String
        let words: [TimedWord]
        let translation: String?

        init(time: Double, endTime: Double? = nil, text: String, words: [TimedWord] = [], translation: String? = nil) {
            self.time = time
            self.endTime = endTime
            self.text = text
            self.words = words
            self.translation = translation
        }
    }

    private static let inlineWordTagRegex = try? NSRegularExpression(pattern: #"<(\d{1,3}):([0-5]\d)(?:\.(\d{1,3}))?>"#)
    private static let lrcStampRegex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):([0-5]\d)(?:\.(\d{1,3}))?\]"#)
    private static let lrcOffsetRegex = try? NSRegularExpression(pattern: #"(?i)\[offset:\s*([+-]?\d+)\s*\]"#)
    private static let yrcLineHeadRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    private static let yrcWordTokenRegex = try? NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)([^\(\r\n]*)"#)

    static func simplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    private static func stripInlineWordTags(_ text: String) -> String {
        guard let regex = inlineWordTagRegex else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    private static func parseTimestamp(minutes: String, seconds: String, fraction: String?) -> Double {
        let minVal = Double(minutes) ?? 0
        let secVal = Double(seconds) ?? 0
        let fracVal: Double
        if let fraction, !fraction.isEmpty {
            fracVal = (Double(fraction) ?? 0) / pow(10, Double(fraction.count))
        } else {
            fracVal = 0
        }
        return minVal * 60 + secVal + fracVal
    }

    static func parse(_ source: String) -> [(time: Double, text: String)] {
        guard let stamp = lrcStampRegex, let offset = lrcOffsetRegex else { return [] }
        let raw = source as NSString
        let shift = offset.matches(in: source, range: NSRange(location: 0, length: raw.length)).last
            .flatMap { Double(raw.substring(with: $0.range(at: 1))) }.map { $0 / 1000 } ?? 0
        var result: [(time: Double, text: String, order: Int)] = []
        for line in source.components(separatedBy: .newlines) {
            let ns = line as NSString
            let matches = stamp.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let rawBody = ns.substring(from: NSMaxRange(last.range))
            let cleaned = stripInlineWordTags(rawBody).trimmingCharacters(in: .whitespaces)
            let text = simplified(cleaned)
            for match in matches {
                let minutes = ns.substring(with: match.range(at: 1))
                let seconds = ns.substring(with: match.range(at: 2))
                let range = match.range(at: 3)
                let fraction = range.location == NSNotFound ? nil : ns.substring(with: range)
                let time = parseTimestamp(minutes: minutes, seconds: seconds, fraction: fraction) + shift
                if time.isFinite { result.append((max(0, time), text, result.count)) }
            }
        }
        return result.sorted { $0.time == $1.time ? $0.order < $1.order : $0.time < $1.time }
            .map { (time: $0.time, text: $0.text) }
    }

    static func parseYRC(_ source: String) -> [TimedLine] {
        guard let lineHead = yrcLineHeadRegex, let wordToken = yrcWordTokenRegex else { return [] }
        var lines: [(line: TimedLine, order: Int)] = []
        for rawLine in source.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let ns = trimmed as NSString
            guard let head = lineHead.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else { continue }
            let startMs = Double(ns.substring(with: head.range(at: 1))) ?? 0
            let durMs = Double(ns.substring(with: head.range(at: 2))) ?? 0
            let body = ns.substring(with: head.range(at: 3))
            let bodyNS = body as NSString
            let matches = wordToken.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            var words: [TimedWord] = []
            var fullText = ""
            for match in matches {
                let wStart = (Double(bodyNS.substring(with: match.range(at: 1))) ?? startMs) / 1000
                let wDur = max(0.02, (Double(bodyNS.substring(with: match.range(at: 2))) ?? 50) / 1000)
                let wText = simplified(bodyNS.substring(with: match.range(at: 3)))
                guard !wText.isEmpty else { continue }
                fullText += wText
                words.append(TimedWord(text: wText, startTime: max(0, wStart), endTime: max(0, wStart + wDur)))
            }
            let cleanText = fullText.trimmingCharacters(in: .whitespaces)
            let lineStart = max(0, startMs / 1000)
            let lineEnd = durMs > 0 ? max(lineStart + 0.05, (startMs + durMs) / 1000) : words.last?.endTime
            lines.append((TimedLine(time: lineStart, endTime: lineEnd, text: cleanText, words: words), lines.count))
        }
        return lines.sorted { $0.line.time == $1.line.time ? $0.order < $1.order : $0.line.time < $1.line.time }.map(\.line)
    }

    private static func isReadableTranslation(_ text: String, matching original: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "//", cleaned != original.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) || $0.value >= 0x3040 }
    }

    static func attachTranslations(_ lines: [TimedLine], tlyric: String?) -> [TimedLine] {
        guard let tlyric, !tlyric.isEmpty, !lines.isEmpty else { return lines }
        let translated = parse(tlyric).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !translated.isEmpty else { return lines }
        var used = Set<Int>()
        return lines.map { line in
            var bestIdx: Int?
            var bestDelta = 0.65
            // parse() returns sorted finite timestamps. Skip only candidates
            // earlier than the line whose exact old distance cannot match.
            // Keep the original scan order and tie/used-entry semantics.
            var low = 0
            var high = translated.count
            while low < high {
                let mid = low + (high - low) / 2
                let time = translated[mid].time
                if time < line.time && abs(time - line.time) > bestDelta {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            for idx in low..<translated.count where !used.contains(idx) {
                let cand = translated[idx]
                let delta = abs(cand.time - line.time)
                if delta <= bestDelta {
                    bestDelta = delta
                    bestIdx = idx
                } else if cand.time > line.time + 0.65 {
                    break
                }
            }
            guard let idx = bestIdx else { return line }
            used.insert(idx)
            let candidate = translated[idx].text
            guard isReadableTranslation(candidate, matching: line.text) else { return line }
            return TimedLine(time: line.time, endTime: line.endTime, text: line.text, words: line.words, translation: candidate)
        }
    }

    static func parseRich(lrc: String, yrc: String? = nil, tlyric: String? = nil) -> [TimedLine] {
        if let yrc, !yrc.isEmpty {
            let parsedYRC = parseYRC(yrc)
            if parsedYRC.contains(where: { !$0.text.isEmpty }) {
                return attachTranslations(parsedYRC, tlyric: tlyric)
            }
        }
        guard let stamp = lrcStampRegex,
              let offset = lrcOffsetRegex,
              let inlineTag = inlineWordTagRegex else { return [] }
        let raw = lrc as NSString
        let shift = offset.matches(in: lrc, range: NSRange(location: 0, length: raw.length)).last
            .flatMap { Double(raw.substring(with: $0.range(at: 1))) }.map { $0 / 1000 } ?? 0
        var entries: [(time: Double, text: String, rawWords: [(time: Double, text: String)], order: Int)] = []
        for line in lrc.components(separatedBy: .newlines) {
            let ns = line as NSString
            let matches = stamp.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let body = ns.substring(from: NSMaxRange(last.range))
            let bodyNS = body as NSString
            let wordMatches = inlineTag.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            var rawWords: [(time: Double, text: String)] = []
            if !wordMatches.isEmpty {
                for (idx, wMatch) in wordMatches.enumerated() {
                    let wMin = bodyNS.substring(with: wMatch.range(at: 1))
                    let wSec = bodyNS.substring(with: wMatch.range(at: 2))
                    let wFracRange = wMatch.range(at: 3)
                    let wFrac = wFracRange.location == NSNotFound ? nil : bodyNS.substring(with: wFracRange)
                    let wTime = max(0, parseTimestamp(minutes: wMin, seconds: wSec, fraction: wFrac) + shift)
                    let textStart = NSMaxRange(wMatch.range)
                    let textEnd = idx + 1 < wordMatches.count ? wordMatches[idx + 1].range.location : bodyNS.length
                    if textEnd > textStart {
                        let segment = simplified(bodyNS.substring(with: NSRange(location: textStart, length: textEnd - textStart)))
                        if !segment.isEmpty { rawWords.append((wTime, segment)) }
                    }
                }
            }
            let text = simplified(stripInlineWordTags(body).trimmingCharacters(in: .whitespaces))
            for match in matches {
                let minutes = ns.substring(with: match.range(at: 1))
                let seconds = ns.substring(with: match.range(at: 2))
                let range = match.range(at: 3)
                let fraction = range.location == NSNotFound ? nil : ns.substring(with: range)
                let time = parseTimestamp(minutes: minutes, seconds: seconds, fraction: fraction) + shift
                if time.isFinite {
                    entries.append((max(0, time), text, matches.count == 1 ? rawWords : [], entries.count))
                }
            }
        }
        let sorted = entries.sorted { $0.time == $1.time ? $0.order < $1.order : $0.time < $1.time }
        let built = sorted.enumerated().map { index, item -> TimedLine in
            let nextLineTime = index + 1 < sorted.count ? sorted[index + 1].time : nil
            let words: [TimedWord] = item.rawWords.enumerated().map { wIdx, w in
                let wEnd: Double
                if wIdx + 1 < item.rawWords.count {
                    wEnd = max(w.time + 0.04, item.rawWords[wIdx + 1].time)
                } else if let nextLineTime {
                    wEnd = max(w.time + 0.08, min(nextLineTime, w.time + 1.2))
                } else {
                    wEnd = w.time + 0.5
                }
                return TimedWord(text: w.text, startTime: w.time, endTime: wEnd)
            }
            return TimedLine(time: item.time, endTime: words.last?.endTime, text: item.text, words: words)
        }
        return attachTranslations(built, tlyric: tlyric)
    }
}

/// Match recording metadata before displaying lyrics; search order is not identity.
enum LyricsRecordSelection {
    static func normalized(_ text: String) -> String {
        String(String.UnicodeScalarView(MusicLyricText.simplified(text).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }
    static func best(_ records: [[String: Any]], title: String, artist: String, duration: TimeInterval) -> [String: Any]? {
        let titleKey = normalized(title), artistKey = normalized(artist)
        guard !titleKey.isEmpty else { return nil }
        let knownDuration = duration.isFinite && duration > 0
        var candidates: [(record: [String: Any], score: Double, timed: Bool)] = []
        for record in records.prefix(100) {
            guard let name = record["trackName"] as? String, normalized(name) == titleKey else { continue }
            let candidateArtist = normalized(record["artistName"] as? String ?? "")
            guard artistKey.isEmpty || candidateArtist == artistKey ||
                (candidateArtist.count >= 2 && artistKey.contains(candidateArtist)) ||
                (artistKey.count >= 2 && candidateArtist.contains(artistKey)) else { continue }
            let seconds = (record["duration"] as? NSNumber)?.doubleValue
            if knownDuration {
                guard let seconds, seconds.isFinite, abs(seconds-duration) <= max(5, duration * 0.025) else { continue }
            }
            let plain = record["plainLyrics"] as? String ?? ""
            let synced = record["syncedLyrics"] as? String ?? ""
            let visible = (plain + "\n" + synced).replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression)
            guard visible.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { continue }
            let delta = knownDuration ? abs((seconds ?? duration) - duration) : 0
            candidates.append((record, delta, MusicLyricText.parse(synced).contains { !$0.text.isEmpty }))
        }
        return candidates.min {
            $0.timed != $1.timed ? $0.timed : $0.score < $1.score
        }?.record
    }

    static func netEaseIDs(_ songs: [[String: Any]], title: String, artist: String, album: String, duration: Double) -> [Int] {
        let titleKey = normalized(title), artistKey = normalized(artist)
        guard !titleKey.isEmpty, !artistKey.isEmpty else { return [] }
        let albumKey = normalized(album)
        let knownDuration = duration.isFinite && duration > 0
        let matching = songs.prefix(12).enumerated().compactMap { index, song -> (id: Int, delta: Double, milliseconds: Double, albumMatch: Bool, index: Int)? in
            guard let id = song["id"] as? Int, id > 0,
                  let name = song["name"] as? String, normalized(name) == titleKey,
                  let artists = (song["artists"] ?? song["ar"]) as? [[String: Any]],
                  let milliseconds = ((song["duration"] ?? song["dt"]) as? NSNumber)?.doubleValue,
                  milliseconds.isFinite, milliseconds > 0 else { return nil }
            let delta = knownDuration ? abs(milliseconds / 1000 - duration) : 0
            guard !knownDuration || delta <= max(5, duration * 0.025) else { return nil }
            let albumName = ((song["album"] ?? song["al"]) as? [String: Any])?["name"] as? String ?? ""
            let albumMatch = !albumKey.isEmpty && normalized(albumName) == albumKey
            let credits = artists.compactMap { ($0["name"] as? String).map(normalized) }.filter { !$0.isEmpty }
            guard credits.joined() == artistKey || (knownDuration && delta <= 1 && albumMatch && credits.contains(artistKey)) else {
                return nil
            }
            return (id, delta, milliseconds, albumMatch, index)
        }
        let preferred = matching.filter(\.albumMatch)
        let ordered = (preferred.isEmpty ? matching : preferred).sorted {
            $0.delta == $1.delta ? $0.index < $1.index : $0.delta < $1.delta
        }
        guard let first = ordered.first else { return [] }
        guard knownDuration else { return ordered.count == 1 ? [first.id] : [] }
        // Reissues can have distinct IDs for the same exact recorded length.
        // A different, nearly tied length remains ambiguous.
        let duplicates = ordered.filter { $0.milliseconds == first.milliseconds }
        if let alternative = ordered.first(where: { $0.milliseconds != first.milliseconds }),
           alternative.delta - first.delta <= 0.2 { return [] }
        var seen = Set<Int>()
        let ranked = duplicates + matching.filter { $0.milliseconds == first.milliseconds && !$0.albumMatch }
        return ranked.map(\.id).filter { seen.insert($0).inserted }
    }
}


/// A presentation of real timestamped lines, including pre-roll and backwards seeking.
enum MusicLyricTimeline {
    struct Frame: Equatable {
        let current: String
        let next: String?
        let index: Int?
        let isPrelude: Bool
    }

    static func frame(lines: [(time: Double, text: String)], plain: String, elapsed: Double) -> Frame {
        guard !lines.isEmpty else {
            var selected: [String] = []
            var begin = plain.startIndex
            while begin < plain.endIndex && selected.count < 2 {
                let end = plain[begin...].firstIndex(where: \.isNewline) ?? plain.endIndex
                let line = plain[begin..<end].trimmingCharacters(in: .whitespaces)
                if !line.isEmpty { selected.append(line) }
                guard end != plain.endIndex else { break }
                begin = plain.index(after: end)
            }
            let text = selected.joined(separator: "\n")
            return Frame(current: text, next: nil, index: nil, isPrelude: false)
        }
        let time = elapsed.isFinite ? max(0, elapsed) : 0
        // parseLRC provides sorted timestamps; upper-bound selects the last
        // line at duplicate timestamps without a linear scan on every frame.
        var low = 0, high = lines.count
        while low < high {
            let mid = low + (high - low) / 2
            if lines[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else {
            return Frame(current: "", next: lines.first?.text, index: nil, isPrelude: true)
        }
        let index = low - 1
        return Frame(current: lines[index].text,
                     next: lines.indices.contains(index + 1) ? lines[index + 1].text : nil,
                     index: index, isPrelude: false)
    }
}

enum MusicLyricCalibration {
    static let step = 250
    static let limit = 5000
    private static let storageKey = "musicLyricCalibration"
    private static let maximumRecords = 200

    static func clamp(_ milliseconds: Int) -> Int {
        min(limit, max(-limit, milliseconds))
    }

    static func adjusted(_ lines: [(time: Double, text: String)], by milliseconds: Int) -> [(time: Double, text: String)] {
        guard milliseconds != 0 else { return lines }
        let shift = Double(clamp(milliseconds)) / 1000
        return lines.map { (max(0, $0.time + shift), $0.text) }
    }

    static func adjustedRich(_ lines: [MusicLyricText.TimedLine], by milliseconds: Int) -> [MusicLyricText.TimedLine] {
        guard milliseconds != 0 else { return lines }
        let shift = Double(clamp(milliseconds)) / 1000
        return lines.map { line in
            let start = max(0, line.time + shift)
            let end = line.endTime.map { max(start + 0.04, $0 + shift) }
            let words = line.words.map { w in
                let ws = max(0, w.startTime + shift)
                return MusicLyricText.TimedWord(text: w.text, startTime: ws, endTime: max(ws + 0.02, w.endTime + shift))
            }
            return MusicLyricText.TimedLine(time: start, endTime: end, text: line.text, words: words, translation: line.translation)
        }
    }

    static func load(trackKey: String, defaults: UserDefaults = .standard) -> Int {
        let records = defaults.array(forKey: storageKey) as? [[String: Any]] ?? []
        return clamp(records.first { $0["track"] as? String == trackKey }?["ms"] as? Int ?? 0)
    }

    static func save(_ milliseconds: Int, trackKey: String, defaults: UserDefaults = .standard) {
        var records = defaults.array(forKey: storageKey) as? [[String: Any]] ?? []
        records.removeAll { $0["track"] as? String == trackKey }
        if milliseconds != 0 {
            records.insert(["track": trackKey, "ms": clamp(milliseconds)], at: 0)
        }
        defaults.set(Array(records.prefix(maximumRecords)), forKey: storageKey)
    }
}
