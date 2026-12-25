//
//  NowPlayingController.swift
//  boringNotch
//
//  Created by Alexander on 2025-03-29.
//

import AppKit
import Combine
import Foundation
import OSLog

@MainActor
final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    nonisolated private static let commandLog = Logger(subsystem: "app.notchharbor", category: "MediaCommands")
    @MainActor
    func updatePlaybackInfo() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        let revision = playbackRevision
        let snapshotProcess = adapterProcess("get")
        let reader = JSONLinesPipeHandler()
        snapshotProcess.standardOutput = await reader.getPipe()
        snapshotProcess.standardError = FileHandle.nullDevice
        guard (try? snapshotProcess.run()) != nil else { return }
        await reader.readJSONLines(as: NowPlayingPayload.self) { [weak self] payload in
            await self?.applySnapshot(payload, revision: revision)
        }
        await reader.close()
    }

    @MainActor
    func refreshTimelineOnly() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        let revision = playbackRevision
        let snapshotProcess = adapterProcess("get", "--no-artwork")
        let reader = JSONLinesPipeHandler()
        snapshotProcess.standardOutput = await reader.getPipe()
        snapshotProcess.standardError = FileHandle.nullDevice
        guard (try? snapshotProcess.run()) != nil else { return }
        await reader.readJSONLines(as: NowPlayingPayload.self) { [weak self] payload in
            guard let self, self.playbackRevision == revision else { return }
            let incomingBundle = payload.parentApplicationBundleIdentifier ?? payload.bundleIdentifier
            let trackChanged = (payload.title != nil && payload.title != self.playbackState.title)
                || (payload.artist != nil && payload.artist != self.playbackState.artist)
                || (incomingBundle != nil && incomingBundle != self.playbackState.bundleIdentifier)
            await self.handleAdapterUpdate(NowPlayingUpdate(payload: payload, diff: true))
            if trackChanged {
                self.refreshing = false
                await self.updatePlaybackInfo()
            }
        }
        await reader.close()
    }

    @MainActor private var refreshing = false
    @MainActor private var playbackRevision = 0

    @MainActor
    private func applySnapshot(_ payload: NowPlayingPayload, revision: Int) async {
        guard playbackRevision == revision else { return }
        await handleAdapterUpdate(NowPlayingUpdate(payload: payload, diff: false))
    }

    // MARK: - Properties
    @Published private(set) var playbackState = PlaybackState(bundleIdentifier: "", title: "", artist: "", album: "") {
        didSet {
            // Catch a system A → B → A even before queued manager deliveries arrive.
            if oldValue.bundleIdentifier != playbackState.bundleIdentifier,
               VolumeTarget(rawValue: oldValue.bundleIdentifier) != volumeTarget {
                volumeTargetGeneration = UUID()
            }
        }
    }
    private(set) var volumeTargetGeneration = UUID()

    enum VolumeTarget: String, Equatable {
        case music = "com.apple.Music"
        case spotify = "com.spotify.client"

        func script(percentage: Int) -> String {
            switch self {
            case .music: return "tell application \"Music\" to set sound volume to \(percentage)"
            case .spotify: return "tell application \"Spotify\" to set sound volume to \(percentage)"
            }
        }
    }

    var volumeTarget: VolumeTarget? {
        VolumeTarget(rawValue: playbackState.bundleIdentifier)
    }

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        volumeTarget != nil
    }

    var supportsFavorite: Bool {
        let bundleID = playbackState.bundleIdentifier.lowercased()
        if bundleID.isEmpty { return false }
        return ThirdPartyMusicFavoriteHelper.supports(bundleIdentifier: bundleID) || playbackState.isSong
    }

    func setFavorite(_ favorite: Bool) async {
        let bundleID = playbackState.bundleIdentifier

        if bundleID == "com.apple.Music" {
            let flag = favorite ? "true" : "false"
            let script = """
            tell application "Music"
                try
                    set favorited of current track to \(flag)
                on error
                    try
                        set loved of current track to \(flag)
                    end try
                end try
            end tell
            """
            try? await AppleScriptHelper.executeVoid(script)
            self.playbackState.isFavorite = favorite
        } else if ThirdPartyMusicFavoriteHelper.supports(bundleIdentifier: bundleID) {
            let handled = await ThirdPartyMusicFavoriteHelper.toggleFavorite(
                bundleIdentifier: bundleID,
                desiredFavorite: favorite
            )
            if !handled {
                // MediaRemote fallback: kMRLikeTrack (21) / kMRDislikeTrack (22)
                await command("send", favorite ? "21" : "22")
            }
            self.playbackState.isFavorite = favorite
        } else {
            await command("send", favorite ? "21" : "22")
            self.playbackState.isFavorite = favorite
        }

        // Fetch updated info
        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    private var lastMusicItem:
        (title: String, artist: String, album: String, duration: TimeInterval, artworkData: Data?)?

    // The bundled adapter reads and controls the same system media session.
    private let adapterScript: URL
    private let adapterFramework: String

    nonisolated(unsafe) private var process: Process?
    nonisolated(unsafe) private var pipeHandler: JSONLinesPipeHandler?
    nonisolated(unsafe) private var streamTask: Task<Void, Never>?

    // MARK: - Initialization
    init?() {
        guard let script = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let frameworks = Bundle.main.privateFrameworksPath else { return nil }
        adapterScript = script
        adapterFramework = frameworks.appending("/MediaRemoteAdapter.framework")
        Task { [weak self] in await self?.setupNowPlayingObserver() }
    }

    deinit {
        streamTask?.cancel()
        
        if let pipeHandler = self.pipeHandler {
            Task { await pipeHandler.close()
            }
        }
        
        if let process = self.process {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        self.process = nil
        self.pipeHandler = nil
    }

    // MARK: - Protocol Implementation
    func play() async { await command("send", "0") }
    func pause() async { await command("send", "1") }
    func togglePlay() async { await command("send", "2") }
    func nextTrack() async { await command("send", "4") }
    func previousTrack() async { await command("send", "5") }

    func seek(to time: Double) async {
        guard time.isFinite, time >= 0,
              let microseconds = Int64(exactly: (time * 1_000_000).rounded()) else { return }
        await command("seek", String(microseconds))
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
        await updatePlaybackInfo()
    }

    func isActive() -> Bool { true }

    func toggleShuffle() async {
        await setShuffle(!playbackState.isShuffled)
    }

    func setShuffle(_ enabled: Bool) async {
        await command("shuffle", enabled ? "3" : "1")
        self.playbackState.isShuffled = enabled
    }

    func toggleRepeat() async {
        let next: RepeatMode = switch playbackState.repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
        await setRepeatMode(next)
    }

    func setRepeatMode(_ mode: RepeatMode) async {
        await command("repeat", String(mode.rawValue))
        self.playbackState.repeatMode = mode
    }

    private func command(_ function: String, _ argument: String) async {
        let process = adapterProcess(function, argument)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { process in
                if process.terminationStatus != 0 {
                    Self.commandLog.error("Media command \(function, privacy: .public) exited with status \(process.terminationStatus)")
                }
                done.resume()
            }
            do { try process.run() }
            catch {
                Self.commandLog.error("Could not start media command \(function, privacy: .public)")
                done.resume()
            }
        }
    }

    private func adapterProcess(_ arguments: String...) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [adapterScript.path, adapterFramework] + arguments
        return process
    }

    func setVolume(_ level: Double) async {
        guard let target = volumeTarget else { return }
        await setVolume(level, target: target, generation: volumeTargetGeneration, isCurrent: { true })
    }

    /// The script cannot retarget itself after suspension. Only acknowledge a successful
    /// write if the same system source and manager route are still current.
    func setVolume(_ level: Double, target: VolumeTarget, generation: UUID,
                   isCurrent: @MainActor () -> Bool) async {
        guard level.isFinite, target == volumeTarget, generation == volumeTargetGeneration, isCurrent() else { return }
        let clamped = min(1, max(0, level))
        do {
            try await AppleScriptHelper.executeVoid(target.script(percentage: Int(clamped * 100)))
        } catch { return }
        guard target == volumeTarget, generation == volumeTargetGeneration, isCurrent() else { return }
        playbackState.volume = clamped
    }

    // MARK: - Setup Methods
    private func setupNowPlayingObserver() async {
        let process = adapterProcess("stream")
        let pipeHandler = JSONLinesPipeHandler()
        process.standardOutput = await pipeHandler.getPipe()
        
        self.process = process
        self.pipeHandler = pipeHandler

        do {
            try process.run()
            streamTask = Task { [weak self] in
                await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
                    await self?.handleAdapterUpdate(update)
                }
            }
        } catch {
            assertionFailure("Failed to launch mediaremote-adapter.pl: \(error)")
        }
    }

    // MARK: - Update Methods
    @MainActor
    private func handleAdapterUpdate(_ update: NowPlayingUpdate) async {
        playbackRevision += 1
        let payload = update.payload
        let diff = update.diff ?? false

        let incomingBundle = payload.parentApplicationBundleIdentifier ?? payload.bundleIdentifier
        let sourceChanged = incomingBundle.map { $0 != playbackState.bundleIdentifier } == true
        let canInherit = diff && !sourceChanged
        var newPlaybackState = PlaybackState(bundleIdentifier: incomingBundle ?? (diff ? playbackState.bundleIdentifier : ""))
        newPlaybackState.title = payload.title ?? (canInherit ? playbackState.title : "")
        newPlaybackState.artist = payload.artist ?? (canInherit ? playbackState.artist : "")
        newPlaybackState.album = payload.album ?? (canInherit ? playbackState.album : "")
        newPlaybackState.duration = payload.duration ?? (canInherit ? playbackState.duration : 0)
        newPlaybackState.mediaType = payload.mediaType ?? (canInherit ? playbackState.mediaType : nil)
        newPlaybackState.isMusicApp = payload.isMusicApp ?? (canInherit ? playbackState.isMusicApp : nil)
        let durationShifted = payload.duration.map { abs($0 - playbackState.duration) > 2.0 } ?? false
        let trackChanged = newPlaybackState.title != playbackState.title
            || newPlaybackState.artist != playbackState.artist
            || newPlaybackState.album != playbackState.album
            || durationShifted
            || sourceChanged
        if let shuffleMode = payload.shuffleMode {
            newPlaybackState.isShuffled = shuffleMode != 1
        } else if !canInherit {
            newPlaybackState.isShuffled = false
        } else {
            newPlaybackState.isShuffled = self.playbackState.isShuffled
        }
        if let repeatModeValue = payload.repeatMode {
            newPlaybackState.repeatMode = RepeatMode(rawValue: repeatModeValue) ?? .off
        } else if !canInherit {
            newPlaybackState.repeatMode = .off
        } else {
            newPlaybackState.repeatMode = self.playbackState.repeatMode
        }

        if let artworkDataString = payload.artworkData {
            newPlaybackState.artwork = Data(
                base64Encoded: artworkDataString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } else if diff && !trackChanged {
            newPlaybackState.artwork = playbackState.artwork
        }

        newPlaybackState.isPlaying = payload.playing
            ?? (payload.playbackRate.flatMap { $0.isFinite ? $0 > 0 : nil })
            ?? (canInherit && playbackState.isPlaying)
        let resumed = newPlaybackState.isPlaying && !playbackState.isPlaying
        let fallbackRate = newPlaybackState.isPlaying ? (playbackState.playbackRate > 0 ? playbackState.playbackRate : 1) : 0
        let reportedRate = payload.playbackRate ?? (diff && !resumed && payload.playing == nil ? playbackState.playbackRate : fallbackRate)
        newPlaybackState.playbackRate = newPlaybackState.isPlaying && (!reportedRate.isFinite || reportedRate <= 0)
            ? fallbackRate : reportedRate
        let timing = PlaybackPositionClock.merge(
            previous: playbackState, elapsed: payload.elapsedTime,
            stamp: PlaybackPositionClock.timestamp(payload.timestamp), now: Date(),
            sameTrack: !trackChanged, playing: newPlaybackState.isPlaying,
            rate: newPlaybackState.playbackRate
        )
        newPlaybackState.currentTime = timing.elapsed
        newPlaybackState.lastUpdated = timing.anchor
        newPlaybackState.volume = payload.volume ?? (canInherit ? playbackState.volume : 0.5)
        
        self.playbackState = newPlaybackState
        
        // Fetch favorite state only when track changes or on full snapshot
        if trackChanged || !diff {
            await fetchFavoriteStateIfSupported()
        }
    }
    
    private func fetchFavoriteStateIfSupported() async {
        let bundleID = playbackState.bundleIdentifier
        
        if bundleID == "com.apple.Music" {
            let script = """
            tell application "Music"
                try
                    return favorited of current track
                on error
                    return false
                end try
            end tell
            """
            if let result = try? await AppleScriptHelper.execute(script) {
                var updated = self.playbackState
                updated.isFavorite = result.booleanValue
                self.playbackState = updated
            }
        }
    }
    
}

struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let playbackRate: Double?
    let playing: Bool?
    let mediaType: String?
    let isMusicApp: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let volume: Double?
}

actor JSONLinesPipeHandler {
    private let pipe: Pipe
    private let fileHandle: FileHandle
    private var buffer = Data()
    
    init() {
        self.pipe = Pipe()
        self.fileHandle = pipe.fileHandleForReading
    }
    
    func getPipe() -> Pipe {
        return pipe
    }
    
    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            try await self.processLines(as: type) { decodedObject in
                await onLine(decodedObject)
            }
        } catch {
            print("Error processing JSON stream: \(error)")
        }
    }
    
    private func processLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async throws {
        while true {
            let data = try await readData()
            guard !data.isEmpty else { break }
            
            // Bytes retained from the previous read have already been checked for LF.
            var searchStart = buffer.endIndex
            buffer.append(data)
            while let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                searchStart = buffer.startIndex
                if !line.isEmpty { await processJSONLine(line, as: type, onLine: onLine) }
            }
        }
        if !buffer.isEmpty {
            let line = buffer
            buffer.removeAll()
            await processJSONLine(line, as: type, onLine: onLine)
        }
    }

    private func processJSONLine<T: Decodable>(_ line: Data, as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            let decodedObject = try JSONDecoder().decode(T.self, from: line)
            await onLine(decodedObject)
        } catch {
            // Ignore lines that can't be decoded
        }
    }
    
    private func readData() async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            
            fileHandle.readabilityHandler = { handle in
                let data = handle.availableData
                handle.readabilityHandler = nil
                continuation.resume(returning: data)
            }
        }
    }
    
    func close() async {
        do {
            fileHandle.readabilityHandler = nil
            try fileHandle.close()
            try pipe.fileHandleForWriting.close()
        } catch {
            print("Error closing pipe handler: \(error)")
        }
    }
}

/// 跨音乐软件无焦点真实收藏助手：支持 Apple Music、Spotify、网易云音乐、QQ 音乐。
/// 通过后台 AppleScript / System Events 菜单点击触发收藏，不激活目标软件、不抢占用户焦点。
enum ThirdPartyMusicFavoriteHelper {
    private static let supportedBundles: Set<String> = [
        "com.apple.music",
        "com.spotify.client",
        "com.netease.163music",
        "com.tencent.qqmusicmac"
    ]

    static func supports(bundleIdentifier: String) -> Bool {
        supportedBundles.contains(bundleIdentifier.lowercased())
    }

    static func toggleFavorite(bundleIdentifier: String, desiredFavorite: Bool) async -> Bool {
        let lower = bundleIdentifier.lowercased()
        let script: String?
        switch lower {
        case "com.netease.163music":
            let targetTitles = desiredFavorite
                ? "{\"喜欢\", \"收藏\", \"Like\", \"红心\"}"
                : "{\"取消喜欢\", \"取消收藏\", \"Unlike\", \"喜欢\"}"
            script = menuClickScript(processNames: ["NeteaseMusic", "网易云音乐"], menuCandidates: ["控制", "播放", "Controls"], itemTitles: targetTitles)
        case "com.tencent.qqmusicmac":
            let targetTitles = desiredFavorite
                ? "{\"喜欢\", \"收藏\", \"我喜欢\", \"Like\"}"
                : "{\"取消喜欢\", \"取消收藏\", \"Unlike\", \"喜欢\"}"
            script = menuClickScript(processNames: ["QQMusic", "QQ音乐"], menuCandidates: ["播放控制", "控制", "播放", "Controls"], itemTitles: targetTitles)
        case "com.spotify.client":
            let targetTitles = desiredFavorite
                ? "{\"Save to Your Liked Songs\", \"Like\", \"收藏到已点赞的歌曲\", \"点赞\", \"喜欢\"}"
                : "{\"Remove from Your Liked Songs\", \"Unlike\", \"从已点赞的歌曲中移除\", \"取消点赞\", \"取消喜欢\", \"Save to Your Liked Songs\"}"
            script = menuClickScript(processNames: ["Spotify"], menuCandidates: ["Playback", "Song", "播放", "歌曲", "控制"], itemTitles: targetTitles)
        default:
            script = nil
        }

        guard let script else { return false }
        if let result = try? await AppleScriptHelper.execute(script) {
            return result.booleanValue
        }
        return false
    }

    private static func menuClickScript(processNames: [String], menuCandidates: [String], itemTitles: String) -> String {
        let procList = processNames.map { "\"\($0)\"" }.joined(separator: ", ")
        let menuList = menuCandidates.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        tell application "System Events"
            set procNames to {\(procList)}
            set targetProc to missing value
            repeat with pn in procNames
                if exists process (pn as text) then
                    set targetProc to process (pn as text)
                    exit repeat
                end if
            end repeat
            if targetProc is missing value then return false
            try
                set mb to menu bar 1 of targetProc
                set preferredMenus to {\(menuList)}
                set targetItems to \(itemTitles)
                repeat with mn in preferredMenus
                    if exists menu bar item (mn as text) of mb then
                        set m to menu 1 of menu bar item (mn as text) of mb
                        repeat with ti in targetItems
                            repeat with mi in (every menu item of m)
                                try
                                    set itemName to name of mi
                                    if itemName is not missing value and (itemName as text) contains (ti as text) then
                                        click mi
                                        return true
                                    end if
                                end try
                            end repeat
                        end repeat
                    end if
                end repeat
                repeat with mbi in (every menu bar item of mb)
                    try
                        set m to menu 1 of mbi
                        repeat with ti in targetItems
                            repeat with mi in (every menu item of m)
                                try
                                    set itemName to name of mi
                                    if itemName is not missing value and (itemName as text) contains (ti as text) then
                                        click mi
                                        return true
                                    end if
                                end try
                            end repeat
                        end repeat
                    end try
                end repeat
            end try
        end tell
        return false
        """
    }
}
