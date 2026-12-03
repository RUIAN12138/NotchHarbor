//
//  FaceUnlockCredentials.swift
//  glance
//
//  Orchestration for credential storage: wires GlanceCredentials to
//  GlanceKeystroke and exposes session/password status for Settings.
//

import Foundation
import Observation

@Observable
@MainActor
final class FaceUnlockCredentials {
    var accessibilityGranted: Bool = GlanceKeystroke.isAccessibilityTrusted()

    var hasStoredPassword: Bool = GlanceCredentials.hasStoredPassword()
    var isSessionUnlocked: Bool = GlanceCredentials.isSessionUnlocked
    var sessionError: String? = nil

    /// Bound to the setup SecureField. Cleared immediately after a successful save.
    var passwordInput: String = ""

    var statusMessage: String = "Idle"

    func refreshAccessibilityStatus() {
        accessibilityGranted = GlanceKeystroke.isAccessibilityTrusted()
    }

    func requestAccessibility() {
        GlanceKeystroke.promptForAccessibility()
    }

    func refreshCredentialStatus() {
        hasStoredPassword = GlanceCredentials.hasStoredPassword()
        isSessionUnlocked = GlanceCredentials.isSessionUnlocked
    }

    // MARK: - Session (Touch ID gate)

    /// Must succeed before `savePassword()` or `injectStoredPassword()` will do anything.
    func unlockSession() async {
        sessionError = nil
        do {
            try await GlanceCredentials.unlockSession(reason: "验证身份以使用面容解锁")
            isSessionUnlocked = true
        } catch {
            isSessionUnlocked = false
            sessionError = error.localizedDescription
        }
    }

    func lockSession() {
        GlanceCredentials.lockSession()
        isSessionUnlocked = false
    }

    // MARK: - Setup flow

    /// Encrypts and stores `passwordInput`. Requires the session to already
    /// be unlocked (Touch ID happens in `unlockSession()`, not here).
    func savePassword() async {
        guard !passwordInput.isEmpty else {
            statusMessage = "Enter a password first."
            return
        }
        let plaintext = passwordInput
        passwordInput = ""

        do {
            try await Task.detached(priority: .userInitiated) {
                guard var bytes = plaintext.data(using: .utf8) else {
                    throw GlanceCredentialError.emptyPassword
                }
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try GlanceCredentials.savePassword(bytes)
            }.value
            statusMessage = "Password saved and encrypted."
            hasStoredPassword = true
        } catch {
            statusMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    /// Clears both Keychain items and refreshes the cached flags so the pane
    /// stops advertising a password that no longer exists.
    func deletePassword() async {
        do {
            try GlanceCredentials.deletePassword()
            statusMessage = "密码已删除"
        } catch {
            statusMessage = "删除失败：\(error.localizedDescription)"
        }
        refreshCredentialStatus()
    }

    // MARK: - Injection

    /// Reads + decrypts + injects the stored password, zeroing the plaintext
    /// buffer before returning. When `requireAuthoritativeLock` is true (the
    /// auto-trigger path), refuses to inject unless the CGSession dictionary
    /// confirms the screen is actually locked.
    func injectStoredPassword(requireAuthoritativeLock: Bool = false) async {
        guard GlanceKeystroke.isAccessibilityTrusted() else {
            statusMessage = "Accessibility not granted — open System Settings and enable glance."
            return
        }
        guard GlanceCredentials.isSessionUnlocked else {
            statusMessage = "Session locked — authenticate with Touch ID first."
            return
        }

        if requireAuthoritativeLock {
            guard GlanceLockMonitor.isScreenActuallyLocked() else {
                statusMessage = "Skipped: CGSession reports screen is not actually locked."
                return
            }
        }

        statusMessage = "Injecting…"
        do {
            try await Task.detached(priority: .userInitiated) {
                var bytes = try GlanceCredentials.readPassword()
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try GlanceKeystroke.typeAndReturn(bytes)
            }.value
            statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
        }
    }
}
