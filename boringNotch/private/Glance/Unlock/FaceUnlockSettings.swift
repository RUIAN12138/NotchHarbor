//
//  FaceUnlockSettings.swift
//  Notch Harbor
//
//  The subset of Glance's settings the vendored unlock path actually reads.
//  Every property writes through to UserDefaults on change, so there is no
//  explicit save step — same shape as the upstream file, different keys so an
//  installed Glance and Notch Harbor can't stomp on each other.
//

import Foundation
import Observation

enum UnlockAnimationStyle: String, CaseIterable, Identifiable {
    case none
    case minimal
    case original

    var id: String { rawValue }
}

enum UnlockTrigger: String, CaseIterable, Identifiable {
    case onWake
    case onLock
    case onSpace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onWake: "唤醒后"
        case .onLock: "锁屏时"
        case .onSpace: "锁屏按空格"
        }
    }
}

@Observable
@MainActor
final class FaceUnlockSettings {
    static let shared = FaceUnlockSettings()

    private enum Key {
        static let enabled = "faceUnlock.enabled"
        static let threshold = "faceUnlock.threshold"
        static let liveness = "faceUnlock.liveness"
        static let livenessMode = "faceUnlock.livenessMode"
        static let minWidth = "faceUnlock.minimumFaceWidth"
        static let style = "faceUnlock.style"
        static let showsAnimation = "faceUnlock.showsAnimation"
        static let triggers = "faceUnlock.triggers"
        static let retryOnHover = "faceUnlock.retryOnHover"
        static let detectionSeconds = "faceUnlock.detectionSeconds"
        static let autoRetry = "faceUnlock.autoRetry"
        static let haptics = "faceUnlock.haptics"
        static let displayID = "faceUnlock.preferredDisplayID"
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    static let faceDetectionRange = 3...10

    var isFaceUnlockEnabled: Bool {
        didSet { defaults.set(isFaceUnlockEnabled, forKey: Key.enabled) }
    }
    var matchThreshold: Float {
        didSet { defaults.set(matchThreshold, forKey: Key.threshold) }
    }
    var livenessChecksEnabled: Bool {
        didSet { defaults.set(livenessChecksEnabled, forKey: Key.liveness) }
    }
    var livenessMode: GlanceLivenessMode {
        didSet { defaults.set(livenessMode.rawValue, forKey: Key.livenessMode) }
    }
    var minimumFaceWidth: Float {
        didSet {
            defaults.set(minimumFaceWidth, forKey: Key.minWidth)
            GlanceRecognition.minimumProminentFaceWidth = minimumFaceWidth
        }
    }
    var unlockAnimationStyle: UnlockAnimationStyle {
        didSet { defaults.set(unlockAnimationStyle.rawValue, forKey: Key.style) }
    }
    var showUnlockAnimation: Bool {
        didSet { defaults.set(showUnlockAnimation, forKey: Key.showsAnimation) }
    }
    var effectiveUnlockAnimationStyle: UnlockAnimationStyle {
        showUnlockAnimation ? unlockAnimationStyle : .none
    }
    var unlockTriggers: Set<UnlockTrigger> {
        didSet {
            if unlockTriggers.isEmpty {
                unlockTriggers = oldValue.isEmpty ? Set(UnlockTrigger.allCases) : oldValue
            }
            defaults.set(unlockTriggers.map(\.rawValue), forKey: Key.triggers)
        }
    }
    var retryOnHover: Bool {
        didSet { defaults.set(retryOnHover, forKey: Key.retryOnHover) }
    }
    var faceDetectionSeconds: Int {
        didSet {
            let clamped = min(max(faceDetectionSeconds, Self.faceDetectionRange.lowerBound),
                              Self.faceDetectionRange.upperBound)
            guard clamped == faceDetectionSeconds else {
                faceDetectionSeconds = clamped
                return
            }
            defaults.set(faceDetectionSeconds, forKey: Key.detectionSeconds)
        }
    }
    var autoRetryOnce: Bool {
        didSet { defaults.set(autoRetryOnce, forKey: Key.autoRetry) }
    }
    var hapticFeedbackEnabled: Bool {
        didSet { defaults.set(hapticFeedbackEnabled, forKey: Key.haptics) }
    }
    var preferredDisplayID: String? {
        didSet { defaults.set(preferredDisplayID, forKey: Key.displayID) }
    }

    private init() {
        // Off until the face is enrolled and a password is stored here; the
        // upstream app ships it on because its onboarding already did both.
        isFaceUnlockEnabled = defaults.object(forKey: Key.enabled) as? Bool ?? false
        matchThreshold = defaults.object(forKey: Key.threshold) as? Float ?? 0.66
        livenessChecksEnabled = defaults.object(forKey: Key.liveness) as? Bool ?? true
        livenessMode = defaults.string(forKey: Key.livenessMode)
            .flatMap(GlanceLivenessMode.init(rawValue:)) ?? .light
        minimumFaceWidth = defaults.object(forKey: Key.minWidth) as? Float ?? 0.21
        unlockAnimationStyle = defaults.string(forKey: Key.style)
            .flatMap(UnlockAnimationStyle.init(rawValue:)) ?? .original
        showUnlockAnimation = defaults.object(forKey: Key.showsAnimation) as? Bool ?? true
        let storedTriggers = (defaults.array(forKey: Key.triggers) as? [String])?
            .compactMap(UnlockTrigger.init(rawValue:))
        unlockTriggers = storedTriggers.map(Set.init).flatMap { $0.isEmpty ? nil : $0 } ?? [.onWake, .onLock]
        retryOnHover = defaults.object(forKey: Key.retryOnHover) as? Bool ?? true
        faceDetectionSeconds = (defaults.object(forKey: Key.detectionSeconds) as? Int)
            .map { min(max($0, Self.faceDetectionRange.lowerBound), Self.faceDetectionRange.upperBound) } ?? 5
        autoRetryOnce = defaults.object(forKey: Key.autoRetry) as? Bool ?? false
        hapticFeedbackEnabled = defaults.object(forKey: Key.haptics) as? Bool ?? true
        preferredDisplayID = defaults.string(forKey: Key.displayID)
        GlanceRecognition.minimumProminentFaceWidth = minimumFaceWidth
    }
}
