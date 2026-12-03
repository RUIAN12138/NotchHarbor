//
//  MenuFacePane.swift
//  Notch Harbor
//
//  The notch's face pane: a live camera strip, what the detector currently
//  sees, and one button to remember the face in front of it.
//

import AVFoundation
import SwiftUI

struct MenuFacePane: View {
    @State private var model = FaceGlanceModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                HarborLabel("面容", systemImage: "faceid")
                    .harborFont(12, weight: .semibold)
                Spacer()
                Text(model.isScanning ? "使用中" : "已停止")
                    .harborFont(8, weight: .medium)
                    .foregroundStyle(.tertiary)
            }

            ZStack(alignment: .bottomLeading) {
                GlancePreviewRepresentable(session: model.camera.session)
                    .frame(width: 254, height: 118)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(0.07), lineWidth: 1))

                Text(model.reading.message)
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
                    .padding(7)
            }
            .frame(width: 254, height: 118)

            scoreLine

            HStack(spacing: 6) {
                if let progress = model.enrollmentProgress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(height: 3)
                    Text("\(Int(progress * 100))%")
                        .harborFont(9, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Button(model.profile == nil ? "录入面容" : "重新录入") { model.enroll() }
                        .buttonStyle(NotchControlStyle())
                        .harborFont(10, weight: .semibold)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .disabled(!model.isScanning)

                    if model.profile != nil {
                        Button("清除") { model.forgetProfile() }
                            .buttonStyle(NotchControlStyle())
                            .harborFont(10, weight: .medium)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(privacyNote)
                        .harborFont(8, weight: .medium)
                        .foregroundStyle(.quaternary)
                        .lineLimit(1)
                }
            }
        }
        .padding(8)
        .harborMenuCard()
        .onAppear { model.startSoon() }
        .onDisappear { model.stop() }
        .accessibilityElement(children: .contain)
    }

    /// The similarity is a printed number, not a promised truth: the built-in
    /// feature print is a thin signal between people, so the reading is shown
    /// alongside the verdict instead of being hidden behind it.
    @ViewBuilder
    private var scoreLine: some View {
        HStack(spacing: 6) {
            Text(model.profile == nil ? "未录入" : "相似度")
                .harborFont(9, weight: .medium)
                .foregroundStyle(.secondary)
            if let score = model.reading.score, model.profile != nil {
                ProgressView(value: Double(score), total: 100)
                    .progressViewStyle(.linear)
                    .frame(height: 3)
                Text("\(score)")
                    .harborFont(9.5, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            } else {
                ProgressView(value: 0, total: 100)
                    .progressViewStyle(.linear)
                    .frame(height: 3)
                Text("—")
                    .harborFont(9.5, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var privacyNote: String {
        model.profile == nil ? "画面只在内存里处理" : "已记住 \(model.profile?.sampleCount ?? 0) 帧，仅在本次运行有效"
    }
}

/// `AVCaptureVideoPreviewLayer` draws straight from the capture session, so the
/// preview costs no SwiftUI invalidation per frame.
private struct GlancePreviewRepresentable: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> GlancePreviewNSView {
        let view = GlancePreviewNSView()
        view.attach(session)
        return view
    }

    func updateNSView(_ nsView: GlancePreviewNSView, context: Context) {
        nsView.attach(session)
    }
}

final class GlancePreviewNSView: NSView {
    private var previewLayer: AVCaptureVideoPreviewLayer?

    func attach(_ session: AVCaptureSession) {
        if let previewLayer, previewLayer.session === session { return }
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = bounds
        if let connection = preview.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        layer?.addSublayer(preview)
        previewLayer = preview
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }
}
