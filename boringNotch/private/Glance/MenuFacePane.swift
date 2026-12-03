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
    @State private var host = GlanceUnlockHost.shared
    @State private var password = ""
    @State private var showPasswordField = false

    var body: some View {
        VStack(spacing: 8) {
            cameraCard
            unlockCard
        }
        .onAppear {
            model.startSoon()
            host.start()
        }
        .onDisappear { model.stop() }
        .accessibilityElement(children: .contain)
    }

    private var cameraCard: some View {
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
                if host.isEnrolling {
                    ProgressView(value: host.enrollProgress)
                        .progressViewStyle(.linear)
                        .frame(height: 3)
                    Text("\(Int(host.enrollProgress * 100))%")
                        .harborFont(9, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Button(host.enrolledCount == 0 ? "录入面容" : "重新录入") {
                        Task { await host.enrollFace() }
                    }
                        .buttonStyle(NotchControlStyle())
                        .harborFont(10, weight: .semibold)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .disabled(!model.isScanning || host.isEnrolling)

                    if host.enrolledCount > 0 {
                        Button("清除") { host.forgetFaces() }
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
    }

    /// Everything the lock-screen path needs: a Touch ID session, the login
    /// password to type, and the switch that arms the notch while locked.
    private var unlockCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("锁屏人脸解锁")
                    .harborFont(10.5, weight: .semibold)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { host.isEnabled },
                    set: { host.isEnabled = $0 }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            HStack(spacing: 6) {
                Button(host.isSessionUnlocked ? "已通过 Touch ID" : "Touch ID 验证") {
                    Task { await host.authorizeSession() }
                }
                .buttonStyle(NotchControlStyle())
                .harborFont(9.5, weight: .medium)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Button(host.hasPassword ? "更换密码" : "保存密码") {
                    showPasswordField.toggle()
                }
                .buttonStyle(NotchControlStyle())
                .harborFont(9.5, weight: .medium)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Spacer(minLength: 0)

                Button("辅助功能") { host.requestAccessibility() }
                    .buttonStyle(NotchControlStyle())
                    .harborFont(9, weight: .regular)
                    .foregroundStyle(host.accessibilityGranted ? .secondary : .primary)
            }

            if showPasswordField {
                HStack(spacing: 6) {
                    SecureField("开机登录密码", text: $password)
                        .textFieldStyle(.plain)
                        .harborFont(10, weight: .regular)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Button("加密保存") {
                        let value = password
                        password = ""
                        showPasswordField = false
                        Task { await host.savePassword(value) }
                    }
                    .buttonStyle(NotchControlStyle())
                    .harborFont(9.5, weight: .semibold)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            Text(host.statusLine.isEmpty ? host.readiness : host.statusLine)
                .harborFont(8.5, weight: .medium)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .harborMenuCard()
    }

    /// The similarity is a printed number, not a promised truth: the built-in
    /// feature print is a thin signal between people, so the reading is shown
    /// alongside the verdict instead of being hidden behind it.
    @ViewBuilder
    private var scoreLine: some View {
        HStack(spacing: 6) {
            Text(host.enrolledCount == 0 ? "未录入" : "相似度")
                .harborFont(9, weight: .medium)
                .foregroundStyle(.secondary)
            if let score = model.reading.score, host.enrolledCount > 0 {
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
        // Locked first: the encrypted store can't be read yet, so counting now
        // would claim "nothing enrolled" for a face that is already stored.
        if host.isStoreLocked { return "已录入，先 Touch ID 验证才能读取" }
        if !host.accessibilityGranted { return "缺少辅助功能权限，无法代输密码" }
        if host.enrolledCount == 0 { return "画面只在内存里处理" }
        return "已录入 \(host.enrolledCount) 人，密码已加密"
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
