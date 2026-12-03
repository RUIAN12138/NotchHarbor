//
//  GlanceUnlockHost.swift
//  Notch Harbor
//
//  App-side owner of the vendored unlock path: one shared coordinator, the
//  Touch-ID credential session it needs, and a capture loop that enrolls the
//  face into the encrypted identity store the coordinator actually matches
//  against. Everything the face pane touches goes through here.
//

import Foundation
import Observation
import LocalAuthentication
import AVFoundation
import AppKit
import os

@Observable
@MainActor
final class GlanceUnlockHost {
    static let shared = GlanceUnlockHost()

    let credentials = FaceUnlockCredentials()
    let coordinator: GlanceUnlockCoordinator

    private(set) var isEnrolling = false
    private(set) var enrollProgress: Double = 0
    private(set) var statusLine = ""
    private let log = Logger(subsystem: "com.notchharbor.app", category: "face.unlock")

    private init() {
        coordinator = GlanceUnlockCoordinator(pocController: credentials)
    }

    // MARK: - Read-through state

    var isEnabled: Bool {
        get { coordinator.isEnabled }
        set {
            coordinator.isEnabled = newValue
            statusLine = newValue ? "已开启，锁屏时会看到镜头" : "已关闭"
        }
    }

    var enrolledCount: Int { GlanceEnrollmentStore.shared.activeIdentities.count }
    var isStoreLocked: Bool { GlanceEnrollmentStore.shared.isLocked }
    var hasPassword: Bool { credentials.hasStoredPassword }
    var isSessionUnlocked: Bool { credentials.isSessionUnlocked }
    var accessibilityGranted: Bool { credentials.accessibilityGranted }

    /// What still stands between the user and a working lock-screen unlock,
    /// in the order the steps have to happen. Shown whenever no action has
    /// reported its own message yet.
    var readiness: String {
        guard isEnabled else { return hasPassword ? "已配置，打开上面的开关启用" : "先保存开机密码，再打开上面的开关" }
        guard hasPassword else { return "还差一步：保存开机密码" }
        if isStoreLocked || !isSessionUnlocked { return "已就绪，点 Touch ID 验证后锁屏即可用" }
        guard enrolledCount > 0 else { return "还差一步：录入面容" }
        guard accessibilityGranted else { return "还差一步：授权辅助功能" }
        return "已就绪，锁屏即可用"
    }

    var canUnlockNow: Bool {
        isEnabled && hasPassword && isSessionUnlocked && accessibilityGranted && enrolledCount > 0
    }

    /// Called once at launch so a stored preference re-arms itself.
    func start() {
        GlanceEnrollmentStore.shared.reloadIfUnlocked()
        credentials.refreshCredentialStatus()
        credentials.refreshAccessibilityStatus()
        _ = coordinator.isEnabled
        if CommandLine.arguments.contains("--glance-credential-probe") {
            Task { await self.runCredentialProbe() }
        }
        if CommandLine.arguments.contains("--glance-overlay-probe") {
            Task { await self.runOverlayProbe() }
        }
    }

    /// Debug-only: exercises Touch ID → save → read → delete end to end, so the
    /// credential chain can be verified without typing into the pane.
    func runCredentialProbe() async {
        await authorizeSession()
        guard credentials.isSessionUnlocked else {
            log.info("credential probe: session not unlocked")
            return
        }
        await savePassword("probe-password-123")
        let saved = credentials.hasStoredPassword
        var readBack = "none"
        do {
            var bytes = try GlanceCredentials.readPassword()
            readBack = "len=\(bytes.count)"
            bytes.resetBytes(in: 0..<bytes.count)
        } catch {
            readBack = "err \(error.localizedDescription)"
        }
        try? GlanceCredentials.deletePassword()
        log.info("credential probe saved=\(saved, privacy: .public) read=\(readBack, privacy: .public) cleared=\(!self.credentials.hasStoredPassword, privacy: .public)")
    }

    /// Debug-only: renders the notch overlay's idle → success animation without
    /// locking the screen, then logs the panel's level so the chain
    /// (window → SkyLight space → media layer) can be verified headlessly.
    func runOverlayProbe() async {
        GlanceOverlayController.shared.present()
        try? await Task.sleep(for: .seconds(2.2))
        GlanceOverlayController.shared.finish(success: true)
        try? await Task.sleep(for: .seconds(1.6))
        let level = GlanceOverlayController.shared.debugPanelLevel
        let visible = GlanceOverlayController.shared.debugPanelVisible
        let phase = String(describing: GlanceOverlayController.shared.phase)
        log.info("overlay probe level=\(level, privacy: .public) visible=\(visible, privacy: .public) phase=\(phase, privacy: .public) scan=\(GlanceScanDebug.status, privacy: .public)")
        statusLine = "overlay probe done level=\(level)"
        GlanceOverlayController.shared.dismissImmediately()
    }

    // MARK: - Touch ID session

    func authorizeSession() async {
        log.info("authorizeSession tapped sessionUnlocked=\(GlanceCredentials.isSessionUnlocked, privacy: .public)")
        await credentials.unlockSession()
        log.info("authorizeSession finished unlocked=\(GlanceCredentials.isSessionUnlocked, privacy: .public) err=\(self.credentials.sessionError ?? "none", privacy: .public)")
        GlanceEnrollmentStore.shared.reloadIfUnlocked()
        statusLine = credentials.isSessionUnlocked ? "已通过 Touch ID 验证" : (credentials.sessionError ?? "未验证")
        log.info("session unlock unlocked=\(self.credentials.isSessionUnlocked, privacy: .public) error=\(self.credentials.sessionError ?? "none", privacy: .public)")
    }

    func lockSession() {
        credentials.lockSession()
        statusLine = "会话已锁定"
    }

    // MARK: - Password

    func savePassword(_ plaintext: String) async {
        log.info("savePassword tapped len=\(plaintext.count, privacy: .public)")
        credentials.passwordInput = plaintext
        await credentials.savePassword()
        statusLine = credentials.hasStoredPassword ? "密码已加密保存" : credentials.statusMessage
    }

    // MARK: - Enrollment

    /// Captures `frameCount` samples and commits them as one identity, replacing any earlier capture of the same name.
    func enrollFace(name: String = "本人", frameCount: Int = 12) async {
        log.info("enrollFace tapped sessionUnlocked=\(GlanceCredentials.isSessionUnlocked, privacy: .public)")
        guard !isEnrolling else { return }
        guard GlanceCredentials.isSessionUnlocked else {
            statusLine = "先点一下 Touch ID 验证，才能把面容写进加密库"
            return
        }
        isEnrolling = true
        enrollProgress = 0
        defer { isEnrolling = false }

        await coordinator.camera.start()
        defer { coordinator.camera.stop() }

        var samples: [FaceSample] = []
        var lastFrameID: UInt64?
        let deadline = Date().addingTimeInterval(20)
        let pipeline = coordinator.pipeline

        while samples.count < frameCount, Date() < deadline, !Task.isCancelled {
            guard let frame = coordinator.camera.currentFrame, frame.id != lastFrameID else {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            lastFrameID = frame.id
            // Bypasses the prominence filter so a slightly distant face reads as a usable sample rather than "nobody there".
            guard let faces = try? GlanceFaceDetector.detectFaces(in: frame.image),
                  let face = GlanceRecognition.largestFace(in: faces),
                  let result = try? pipeline.recognize(face, in: frame.image) else {
                enrollProgress = Double(samples.count) / Double(frameCount) * 0.9
                continue
            }
            samples.append(FaceSample(embedding: result.embedding, pose: nil, capturedAt: Date(), quality: result.quality))
            enrollProgress = Double(samples.count) / Double(frameCount)
        }

        guard !samples.isEmpty else {
            statusLine = "没采集到可用画面，检查相机权限后再试"
            return
        }

        do {
            let existing = GlanceEnrollmentStore.shared.identities.first { $0.name == name }?.id
            try GlanceEnrollmentStore.shared.commitEnrollment(
                replacing: existing,
                name: name,
                samples: samples,
                embedder: pipeline.embedder
            )
            enrollProgress = 1
            statusLine = "已录入 \(samples.count) 帧"
        } catch {
            statusLine = "录入失败：\(error.localizedDescription)"
        }
    }

    func forgetFaces() {
        GlanceEnrollmentStore.shared.deleteAll()
        statusLine = "已清除面容"
    }

    // MARK: - Permissions

    func requestAccessibility() {
        log.info("requestAccessibility tapped")
        credentials.requestAccessibility()
        credentials.refreshAccessibilityStatus()
    }
}
