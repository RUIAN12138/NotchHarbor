//
//  YouTubeMusicController.swift
//  boringNotch
//
//  Created By Alexander on 2025-03-30.
//  Modified by Pranav on 2025-06-16.
//

import Foundation
import Combine
import SwiftUI

@MainActor
final class YouTubeMusicController: MediaControllerProtocol {
    // MARK: - Published Properties
    @Published var playbackState = PlaybackState(
        bundleIdentifier: YouTubeMusicConfiguration.default.bundleIdentifier
    )

    nonisolated(unsafe) private var artworkFetchTask: Task<Void, Never>?
    
    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        return true
    }

    var supportsFavorite: Bool { true }

    func setFavorite(_ favorite: Bool) async {
        do {
            let token = try await authManager.authenticate()
            if favorite && !playbackState.isFavorite {
                _ = try await httpClient.toggleLike(token: token)
            } else if !favorite && playbackState.isFavorite {
                _ = try await httpClient.toggleLike(token: token)
            }
            try? await Task.sleep(for: .milliseconds(150))
            await updatePlaybackInfo()
        } catch {
            print("[YouTubeMusicController] Failed to set favorite: \(error)")
        }
    }

    // MARK: - Private Properties
    private let configuration: YouTubeMusicConfiguration
    private let httpClient: YouTubeMusicHTTPClient
    private let authManager: YouTubeMusicAuthManager
    private var webSocketClient: YouTubeMusicWebSocketClient?
    
    nonisolated(unsafe) private var updateTimer: Timer?
    nonisolated(unsafe) private var appStateObserver: Task<Void, Never>?
    nonisolated(unsafe) private var reconnectTask: Task<Void, Never>?
    private var reconnectDelay: TimeInterval
    private var connectionID: UInt64 = 0
    private var isConnecting = false
    private var playbackRequest: UUID?
    private var artworkURL: URL?
    
    // MARK: - Initialization
    init(configuration: YouTubeMusicConfiguration = .default) {
        self.configuration = configuration
        self.reconnectDelay = configuration.reconnectDelay.lowerBound
        self.httpClient = YouTubeMusicHTTPClient(baseURL: configuration.baseURL)
        self.authManager = YouTubeMusicAuthManager(httpClient: httpClient)
        
        setupAppStateObserver()
        
        Task {
            await initializeIfAppActive()
        }
    }

    deinit {
        updateTimer?.invalidate()
        appStateObserver?.cancel()
        reconnectTask?.cancel()
        artworkFetchTask?.cancel()
        if let client = webSocketClient { Task { await client.disconnect() } }
    }
    
    // MARK: - MediaControllerProtocol Implementation
    func play() async { await sendCommand(endpoint: "/play", method: "POST") }
    
    func pause() async { await sendCommand(endpoint: "/pause", method: "POST") }
    
    func togglePlay() async {
        if !isActive() { launchApp() }
        await sendCommand(endpoint: "/toggle-play", method: "POST")
    }
    
    func nextTrack() async { await sendCommand(endpoint: "/next", method: "POST") }

    func previousTrack() async { await sendCommand(endpoint: "/previous", method: "POST") }
    
    func seek(to time: Double) async {
        let payload = ["seconds": time]
        await sendCommand(endpoint: "/seek-to", method: "POST", body: payload)
    }

    func setVolume(_ level: Double) async {
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)
        let payload = ["volume": volumePercentage]
        await sendCommand(endpoint: "/volume", method: "POST", body: payload)
    }
    func fetchShuffleState() async { await sendCommand(endpoint: "/shuffle", method: "GET", refresh: false) }
    func fetchRepeatMode() async { await sendCommand(endpoint: "/repeat-mode", method: "GET", refresh: false) }
    
    func toggleShuffle() async { await sendCommand(endpoint: "/shuffle", method: "POST") }
    func toggleRepeat() async { await sendCommand(endpoint: "/switch-repeat", method: "POST") }

    nonisolated func isActive() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: configuration.bundleIdentifier).isEmpty
    }

    func updatePlaybackInfo() async {
        guard isActive() else {
            resetPlaybackState()
            return
        }
        // A settings change, a command and the fallback timer can request one
        // refresh together. Only the current player may publish the response.
        guard playbackRequest == nil else { return }
        let request = UUID()
        playbackRequest = request
        defer { if playbackRequest == request { playbackRequest = nil } }
        do {
            let token = try await authManager.authenticate()
            guard playbackRequest == request, !Task.isCancelled else { return }
            let previous = playbackState.lastUpdated
            let response = try await httpClient.getPlaybackInfo(token: token)
            guard playbackRequest == request, !Task.isCancelled else { return }
            if previous == playbackState.lastUpdated || !playbackState.hasPanelMedia {
                updatePlaybackState(with: response)
            }
            let track = (playbackState.title, playbackState.artist)
            if let like = try? await httpClient.getLikeState(token: token),
               playbackRequest == request, !Task.isCancelled,
               track == (playbackState.title, playbackState.artist) {
                let favorite = like.state?.uppercased() == "LIKE"
                if favorite != playbackState.isFavorite { playbackState.isFavorite = favorite }
            }
        } catch YouTubeMusicError.authenticationRequired {
            if playbackRequest == request { await authManager.invalidateToken() }
        } catch {
            if !Task.isCancelled { print("[YouTubeMusicController] Failed to update playback info") }
        }
    }

    // MARK: - Private Methods
    private func setupAppStateObserver() {
        appStateObserver = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    let launchNotifications = NSWorkspace.shared.notificationCenter.notifications(
                        named: NSWorkspace.didLaunchApplicationNotification
                    )
                    
                    for await notification in launchNotifications {
                        await self?.handleAppLaunched(notification)
                    }
                }
                
                group.addTask {
                    let terminateNotifications = NSWorkspace.shared.notificationCenter.notifications(
                        named: NSWorkspace.didTerminateApplicationNotification
                    )
                    
                    for await notification in terminateNotifications {
                        await self?.handleAppTerminated(notification)
                    }
                }
            }
        }
    }
    
    private func handleAppLaunched(_ notification: Notification) async {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == configuration.bundleIdentifier else {
            return
        }
        
        await initializeIfAppActive()
    }
    
    private func handleAppTerminated(_ notification: Notification) async {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == configuration.bundleIdentifier else {
            return
        }
        
        // Keep the workspace observer alive for the next player launch.
        connectionID &+= 1
        isConnecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectDelay = configuration.reconnectDelay.lowerBound
        stopPeriodicUpdates()
        let old = webSocketClient
        webSocketClient = nil
        resetPlaybackState()
        await old?.disconnect()
    }

    private func initializeIfAppActive() async {
        guard !Task.isCancelled, isActive(), !isConnecting, webSocketClient == nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        isConnecting = true
        connectionID &+= 1
        let id = connectionID
        defer { if connectionID == id { isConnecting = false } }
        do {
            let token = try await authManager.authenticate()
            guard connectionID == id, !Task.isCancelled, isActive() else { return }
            guard let url = WebSocketURLBuilder.buildURL(from: configuration.baseURL) else {
                startPeriodicUpdates()
                return
            }
            let client = YouTubeMusicWebSocketClient(
                onMessage: { [weak self] data in await self?.receive(data, connection: id) },
                onDisconnect: { [weak self] in await self?.disconnected(connection: id) }
            )
            webSocketClient = client
            // The client guards duplicate connections from here on. An HTTP
            // fallback can outlive a failed handshake and its first retry.
            isConnecting = false
            // resume() does not confirm a successful WebSocket handshake.
            startPeriodicUpdates()
            try await client.connect(to: url, with: token)
            guard connectionID == id, !Task.isCancelled else {
                await client.disconnect()
                return
            }
            await updatePlaybackInfo()
        } catch {
            guard connectionID == id, !Task.isCancelled else { return }
            webSocketClient = nil
            scheduleReconnect()
        }
    }

    private func receive(_ data: Data, connection id: UInt64) {
        guard connectionID == id, webSocketClient != nil else { return }
        guard let message = WebSocketMessage(from: data) else {
            if let response = try? JSONDecoder().decode(PlaybackResponse.self, from: data) {
                didReceivePlayback()
                updatePlaybackState(with: response)
            }
            return
        }
        // Only a successfully parsed payload confirms the WebSocket.
        switch message.type {
        case .playerInfo, .videoChanged, .playerStateChanged:
            if let data = message.extractData(),
               let response = PlaybackResponse.from(websocketData: data) {
                didReceivePlayback()
                updatePlaybackState(with: response)
            }

        case .positionChanged:
            guard let data = message.extractData() else { return }

            var position: Double? = nil
            if let pos = data["position"] as? Double {
                position = pos
            } else if let elapsed = data["elapsedSeconds"] as? Double {
                position = elapsed
            }
            guard let newPosition = position else { return }

            didReceivePlayback()
            var copied = playbackState
            copied.currentTime = newPosition
            copied.lastUpdated = Date()
            if copied != playbackState { playbackState = copied }

        case .repeatChanged:
            guard let data = message.extractData(), let repeatStr = data["repeat"] as? String else { return }
            let mode: RepeatMode
            switch repeatStr.uppercased() {
            case "NONE": mode = .off
            case "ALL": mode = .all
            case "ONE": mode = .one
            default: return
            }
            didReceivePlayback()
            var copy = playbackState
            copy.repeatMode = mode
            copy.lastUpdated = Date()
            if copy != playbackState { playbackState = copy }

        case .shuffleChanged:
            guard let data = message.extractData(),
                  let shuffle = (data["shuffle"] as? Bool) ?? (data["isShuffled"] as? Bool) else { return }
            didReceivePlayback()
            var copy = playbackState
            copy.isShuffled = shuffle
            copy.lastUpdated = Date()
            if copy != playbackState { playbackState = copy }

        case .volumeChanged:
            guard let data = message.extractData(),
                  let volume = (data["volume"] as? Double) ?? (data["volume"] as? Int).map(Double.init) else { return }
            didReceivePlayback()
            var copy = playbackState
            copy.volume = volume / 100.0
            copy.lastUpdated = Date()
            if copy != playbackState { playbackState = copy }
        }
    }
    
    private func didReceivePlayback() {
        reconnectDelay = configuration.reconnectDelay.lowerBound
        if updateTimer != nil { stopPeriodicUpdates() }
    }

    private func disconnected(connection id: UInt64) {
        guard id == connectionID, webSocketClient != nil else { return }
        webSocketClient = nil
        guard isActive() else { return }
        startPeriodicUpdates()
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil, isActive() else { return }
        let delay = reconnectDelay
        reconnectDelay = min(delay * 2, configuration.reconnectDelay.upperBound)
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            await self.initializeIfAppActive()
        }
    }

    private func startPeriodicUpdates() {
        guard updateTimer == nil, isActive() else { return }
        let timer = Timer(timeInterval: configuration.updateInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.updatePlaybackInfo()
            }
        }
        timer.tolerance = min(0.5, configuration.updateInterval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }
    
    @MainActor
    private func stopPeriodicUpdates() {
        updateTimer?.invalidate()
        updateTimer = nil
    }

    func pollPlaybackState() async {
        if !isActive() {
            return
        }
        
        await fetchRepeatMode()
        await fetchShuffleState()
        await updatePlaybackInfo()
    }
    
    private func sendCommand(
        endpoint: String,
        method: String = "POST",
        body: (any Codable & Sendable)? = nil,
        refresh: Bool = true
    ) async {
        do {
            let token = try await authManager.authenticate()
            
            let data = try await httpClient.sendCommand(
                endpoint: endpoint,
                method: method,
                body: body,
                token: token
            )
            // Lightweight endpoint-specific parsing
            if endpoint == "/shuffle" {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let shuffleState = json["state"] as? Bool {
                    playbackState.isShuffled = shuffleState
                } else if method == "POST" {
                    // A successful toggle can have an empty response, but a
                    // read-only GET cannot imply that shuffle has changed.
                    playbackState.isShuffled = !playbackState.isShuffled
                }
            } else if endpoint == "/repeat-mode" {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let mode = json["mode"] as? String { updateRepeatMode(mode) }
                }
            }  else if endpoint == "/switch-repeat" {
                // Find next repeat mode
                let nextMode: RepeatMode
                switch playbackState.repeatMode {
                case .off: nextMode = .all
                case .all: nextMode = .one
                case .one: nextMode = .off
                }
                playbackState.repeatMode = nextMode
            } else if refresh && webSocketClient == nil {
                try? await Task.sleep(for: .milliseconds(100))
                await updatePlaybackInfo()
            }
        } catch YouTubeMusicError.authenticationRequired {
            await authManager.invalidateToken()
        } catch {
            print("[YouTubeMusicController] Command failed: \(error)")
        }
    }
    
    private func updatePlaybackState(with response: PlaybackResponse) {
        var newState = playbackState
        
        newState.isPlaying = !response.isPaused

        if let title = response.title {
            newState.title = title
        }

        if let artist = response.artist {
            newState.artist = artist
        }

        if let album = response.album {
            newState.album = album
        }

        if let elapsed = response.elapsedSeconds {
            newState.currentTime = elapsed
        }

        if let duration = response.songDuration {
            newState.duration = duration
        }

        newState.lastUpdated = Date()
        
        if let shuffled = response.isShuffled {
            newState.isShuffled = shuffled
        }
        
        if let mode = response.repeatMode {
            switch mode {
            case 0: newState.repeatMode = .off
            case 1: newState.repeatMode = .all
            case 2: newState.repeatMode = .one
            default: break
            }
        }

        if let volume = response.volume {
            newState.volume = volume / 100.0
        }

        let trackChanged = newState.title != playbackState.title || newState.artist != playbackState.artist
        let image = response.imageSrc.flatMap { URL(string: $0) }
        let nextURL = image ?? (trackChanged ? nil : artworkURL)
        if trackChanged { newState.isFavorite = false }
        if nextURL != artworkURL { newState.artwork = nil }
        if newState != playbackState { playbackState = newState }

        guard nextURL != artworkURL else { return }
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        artworkURL = nextURL
        guard let url = nextURL else { return }
        artworkFetchTask = Task { [weak self] in
            do {
                let data = try await ImageService.shared.fetchImageData(from: url)
                guard !Task.isCancelled, let self, self.artworkURL == url else { return }
                self.playbackState.artwork = data
            } catch {
                if !Task.isCancelled, self?.artworkURL == url { self?.artworkURL = nil }
            }
        }
    }

    private func resetPlaybackState() {
        playbackRequest = nil
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        artworkURL = nil
        let empty = PlaybackState(bundleIdentifier: configuration.bundleIdentifier)
        if playbackState != empty { playbackState = empty }
    }

    private func launchApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: configuration.bundleIdentifier) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

     private func updateRepeatMode(_ mode: String) {
        var target: RepeatMode? = nil
        switch mode {
            case "NONE": target = .off
            case "ALL": target = .all
            case "ONE": target = .one
            default: break
        }
        if let target, target != playbackState.repeatMode { playbackState.repeatMode = target }
    }
    
}
