//
//  FaceGlanceModel.swift
//  Notch Harbor
//
//  Drives the vendored Glance face pipeline from inside the notch panel.
//  Round 1: live detection, enrollment and similarity, all in memory. The
//  frames never leave the process and nothing is written to disk.
//

import AVFoundation
import CoreGraphics
import Foundation
import Observation
import os

@MainActor
@Observable
final class FaceGlanceModel {
    struct Reading: Equatable {
        var faces = 0
        var tooFar = false
        var score: Int?
        var quality: Float?
        var message = "未开始"
    }

    struct Profile {
        var template: [Float]
        var sampleCount: Int
        var embedderID: String
    }

    static let shared = FaceGlanceModel()

    let camera = GlanceCamera()
    private let pipeline = GlanceRecognition()

    private(set) var reading = Reading()
    private(set) var profile: Profile?
    private(set) var enrollmentProgress: Double?
    private(set) var isScanning = false

    private var scanTask: Task<Void, Never>?
    private var lastProcessedID: UInt64 = 0
    private var lastLogAt = Date.distantPast
    private let log = Logger(subsystem: "com.notchharbor.app", category: "face")

    /// Anything above this counts as "this is the enrolled person". The
    /// feature print keeps a narrow gap between people, so the number is
    /// deliberately conservative and shown, not hidden.
    private let matchThreshold: Float = 0.72
    private let enrollmentTarget = 12

    private init() {}

    // MARK: - Lifecycle

    func start() async {
        guard scanTask == nil else { return }
        // The page is revisited often; `permission` stays `.granted` while the
        // session itself is stopped, so the decision has to be `isRunning`.
        if !camera.isRunning {
            await camera.start()
        }
        guard camera.permission == .granted else {
            reading = Reading(faces: 0, tooFar: false, score: nil, quality: nil,
                              message: camera.errorMessage ?? "相机不可用")
            log.info("camera unavailable: \(self.camera.errorMessage ?? "-", privacy: .public)")
            return
        }
        log.info("camera started")
        isScanning = true
        scanTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.processLatestFrame()
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
    }

    /// `onAppear` is synchronous; the camera handshake is not.
    func startSoon() {
        Task { await start() }
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        enrollmentProgress = nil
        camera.stop()
        reading = Reading()
    }

    // MARK: - Detection

    private enum FrameOutcome: Sendable {
        case empty
        case tooFar
        case face(embedding: [Float], quality: Float?)
        case failed(String)
    }

    private func processLatestFrame() async {
        guard enrollmentProgress == nil else { return }
        guard let frame = camera.currentFrame else {
            if Date().timeIntervalSince(lastLogAt) >= 3 {
                lastLogAt = Date()
                log.debug("waiting for frames; running=\(self.camera.isRunning, privacy: .public)")
            }
            return
        }
        guard frame.id != lastProcessedID else { return }
        lastProcessedID = frame.id

        let pipeline = self.pipeline
        let image = frame.image
        let outcome = await Task.detached(priority: .userInitiated) { () -> FrameOutcome in
            Self.recognize(image, pipeline: pipeline)
        }.value

        guard !Task.isCancelled else { return }
        if Date().timeIntervalSince(lastLogAt) >= 1 {
            lastLogAt = Date()
            switch outcome {
            case .empty: log.debug("faces 0")
            case .tooFar: log.debug("faces 1 tooFar")
            case .face: log.debug("faces 1 embedded")
            case .failed(let detail): log.debug("face pipeline failed: \(detail, privacy: .public)")
            }
        }
        switch outcome {
        case .empty:
            reading = Reading(faces: 0, tooFar: false, score: nil, quality: nil, message: "没有检测到人脸")
        case .tooFar:
            reading = Reading(faces: 1, tooFar: true, score: nil, quality: nil, message: "稍微靠近一点")
        case .failed(let detail):
            reading = Reading(faces: 0, tooFar: false, score: nil, quality: nil, message: detail)
        case .face(let embedding, let quality):
            let score = profile.map { Int(((FaceEmbedding.cosineSimilarity(embedding, $0.template) + 1) / 2) * 100) }
            let message: String
            if let score {
                let similarity = (FaceEmbedding.cosineSimilarity(embedding, profile!.template) + 1) / 2
                message = similarity >= matchThreshold ? "已认出你" : "不像已录入的人"
            } else {
                message = "检测到人脸，未录入"
            }
            reading = Reading(faces: 1, tooFar: false, score: score, quality: quality, message: message)
        }
    }

    private nonisolated static func recognize(_ image: CGImage, pipeline: GlanceRecognition) -> FrameOutcome {
        do {
            let faces = try GlanceFaceDetector.detectFaces(in: image)
            guard !faces.isEmpty else { return .empty }
            guard let face = GlanceRecognition.largestFace(in: faces) else { return .empty }
            guard face.normalizedBoundingBox.width >= CGFloat(GlanceRecognition.minimumProminentFaceWidth) else {
                return .tooFar
            }
            let result = try pipeline.recognize(face, in: image)
            return .face(embedding: result.embedding, quality: result.quality)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Enrollment

    func enroll() {
        guard enrollmentProgress == nil, isScanning else { return }
        enrollmentProgress = 0
        log.info("enrollment started")

        Task { [weak self] in
            guard let self else { return }
            var samples: [[Float]] = []
            var attempts = 0
            while samples.count < self.enrollmentTarget, attempts < self.enrollmentTarget * 3 {
                attempts += 1
                if let frame = self.camera.currentFrame {
                    let pipeline = self.pipeline
                    let outcome = await Task.detached(priority: .userInitiated) {
                        Self.recognize(frame.image, pipeline: pipeline)
                    }.value
                    if case .face(let embedding, _) = outcome {
                        samples.append(embedding)
                    }
                }
                self.enrollmentProgress = Double(samples.count) / Double(self.enrollmentTarget)
                try? await Task.sleep(for: .milliseconds(160))
            }

            guard let template = FaceEmbedding.average(samples), samples.count >= 6 else {
                self.enrollmentProgress = nil
                self.reading.message = "没看清，请正对屏幕再试一次"
                self.log.info("enrollment failed, \(samples.count, privacy: .public) usable frames")
                return
            }
            self.profile = Profile(template: template,
                                   sampleCount: samples.count,
                                   embedderID: self.pipeline.embedder.modelIdentifier)
            self.enrollmentProgress = nil
            self.reading.message = "已记住你的脸"
            self.log.info("enrolled \(samples.count, privacy: .public) frames")
        }
    }

    func forgetProfile() {
        profile = nil
        reading.score = nil
        reading.message = "已清除录入"
    }
}
