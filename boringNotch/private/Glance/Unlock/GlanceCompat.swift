//
//  GlanceCompat.swift
//  Notch Harbor
//
//  Name bridge between the vendored Glance unlock sources (which still speak
//  upstream type names) and the prefixed types already living in this folder.
//  Pure aliases plus two small shims — no behaviour change, so the ported
//  logic stays byte-identical to upstream.
//

import SwiftUI
import AppKit

// MARK: - Engine types

typealias CameraManager = GlanceCamera
typealias CameraFrame = GlanceCameraFrame
typealias FaceDetector = GlanceFaceDetector
typealias DetectedFace = GlanceDetectedFace
typealias FaceAligner = GlanceFaceAligner
typealias AlignmentTier = GlanceAlignmentTier
typealias FaceEmbedder = GlanceFaceEmbedder
typealias FaceEmbedderError = GlanceEmbedderError
typealias FaceRecognitionPipeline = GlanceRecognition
typealias FaceRecognitionResult = GlanceRecognitionResult
typealias FaceRecognitionPipelineError = GlanceRecognitionError

// MARK: - Liveness types

typealias LivenessAnalyzer = GlanceLivenessAnalyzer
typealias LivenessFrame = GlanceLivenessFrame
typealias LivenessCue = GlanceLivenessCue
typealias LivenessMode = GlanceLivenessMode
typealias LivenessTuning = GlanceLivenessTuning
typealias LivenessSnapshot = GlanceLivenessSnapshot
typealias LivenessDecision = GlanceLivenessDecision
typealias LivenessFeatureExtractor = GlanceLivenessFeatureExtractor
typealias LivenessEvaluator = GlanceLivenessEvaluator
typealias LivenessScoring = GlanceLivenessScoring
typealias LandmarkGeometry = GlanceLandmarkGeometry
typealias LandmarkPoint = GlanceLandmarkPoint
typealias LandmarkRegion = GlanceLandmarkRegion

// MARK: - Credential / unlock types

typealias KeychainManager = GlanceKeychain
typealias KeychainError = GlanceKeychainError
typealias SecureCredentialManager = GlanceCredentials
typealias SecureCredentialError = GlanceCredentialError
typealias SecureFaceStore = GlanceFaceStore
typealias FaceEnrollmentStore = GlanceEnrollmentStore
typealias KeystrokeInjector = GlanceKeystroke
typealias KeystrokeError = GlanceKeystrokeError
typealias LockMonitor = GlanceLockMonitor
typealias LockEventKind = GlanceLockEvent
typealias SpaceKeyMonitor = GlanceSpaceKeyMonitor

// MARK: - Identity scoring shim

nonisolated struct ScoredIdentity {
    let identity: FaceIdentity
    /// Similarity against the identity's averaged template.
    let centroidSimilarity: Float
    /// Similarity against the single closest individual sample.
    let maxSampleSimilarity: Float
}

extension GlanceRecognition {
    nonisolated func score(_ embedding: [Float], against identities: [FaceIdentity]) -> [ScoredIdentity] {
        identities.compactMap { identity in
            guard let template = identity.template, !identity.samples.isEmpty else { return nil }
            let centroidSim = FaceEmbedding.cosineSimilarity(embedding, template)
            let maxSim = identity.samples
                .map { FaceEmbedding.cosineSimilarity(embedding, $0.embedding) }
                .max() ?? centroidSim
            return ScoredIdentity(identity: identity, centroidSimilarity: centroidSim, maxSampleSimilarity: maxSim)
        }.sorted { $0.centroidSimilarity > $1.centroidSimilarity }
    }

    /// Shared by every caller that scores identities so tuning stays consistent. No runner-up margin check:
    /// the same person can be enrolled multiple times under different appearances, so two of their own
    /// profiles legitimately score close together — a margin check can't tell that apart from two different people.
    nonisolated func bestMatch(in scored: [ScoredIdentity], threshold: Float) -> ScoredIdentity? {
        guard let first = scored.first, !first.identity.isStale(comparedTo: embedder) else { return nil }
        guard first.centroidSimilarity >= threshold, first.maxSampleSimilarity >= threshold else { return nil }
        return first
    }
}

// MARK: - Design tokens used by the minimal (pill) unlock style

enum GlanceTheme {
    static let textPrimary = Color.white
}

// MARK: - Onboarding placeholders
//
// The ported overlay keeps its `.onboarding` branch for structural fidelity with
// upstream, but Notch Harbor has no first-run flow yet, so those entry points
// are inert.

@Observable
@MainActor
final class OnboardingController {
    var panelSize: CGSize = .zero
    var panelBottomRadius: CGFloat = 0
}

enum OnboardingMetrics {
    static let maxPanelWidth: CGFloat = 0
    /// No onboarding panel exists here, so every style reports zero — the
    /// notch/pill sizes alone drive the panel.
    static func maxPanelHeight(for style: GlancePanelStyle) -> CGFloat { 0 }
}

struct OnboardingNotchView: View {
    let controller: OnboardingController
    var body: some View { EmptyView() }
}
