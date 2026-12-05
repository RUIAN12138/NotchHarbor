//
//  MenuFacePane.swift
//  Notch Harbor
//
//  Redesigned Liquid Glass Face ID pane: live optical viewfinder with dynamic
//  corner brackets, translucent HUD status readout, and a step-by-step lock
//  screen unlock checklist.
//

import AVFoundation
import SwiftUI

struct MenuFacePane: View {
    @State private var model = FaceGlanceModel.shared
    @State private var host = GlanceUnlockHost.shared
    @State private var password = ""
    @State private var showPasswordField = false
    @Environment(\.colorScheme) private var colorScheme

    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    private var accentColor: Color {
        if host.isEnrolling { return palette.blue }
        if let score = model.reading.score, score >= 72, host.enrolledCount > 0 {
            return palette.emerald
        }
        if model.reading.faces > 0 && !model.reading.tooFar {
            return palette.primary
        }
        return palette.tertiary
    }

    private var statusBadgeColor: Color {
        if host.isEnrolling { return palette.blue }
        if model.isScanning { return palette.emerald }
        return palette.tertiary
    }

    private var statusBadgeTitle: String {
        if host.isEnrolling { return "正在录入" }
        if model.isScanning { return "实时检测中" }
        return "已停止"
    }

    var body: some View {
        VStack(spacing: 9) {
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

    // MARK: - 1. Face ID Optical Viewfinder Card

    private var cameraCard: some View {
        let previewHeight: CGFloat = showPasswordField ? 172 : 212
        let reticleSize: CGFloat = showPasswordField ? 96 : 112
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                LucideIcon(glyph: .scanFace, size: 13.5, strokeWidth: 1.8)
                    .foregroundStyle(accentColor)
                Text("面容识别")
                    .harborFont(12.5, weight: .semibold)
                    .foregroundStyle(palette.primary)

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusBadgeColor)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: statusBadgeColor.opacity(0.65), radius: 3)
                    Text(statusBadgeTitle)
                        .harborFont(9.5, weight: .semibold)
                        .foregroundStyle(palette.primary.opacity(0.86))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(palette.subtleFill)
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                )
            }

            // Live Camera Viewfinder with Optical Corner Brackets & Floating Glass HUD
            ZStack {
                GlancePreviewRepresentable(session: model.camera.session)
                    .frame(maxWidth: .infinity)
                    .frame(height: previewHeight)

                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.18), location: 0),
                        .init(color: .clear, location: 0.28),
                        .init(color: .clear, location: 0.65),
                        .init(color: .black.opacity(0.55), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)

                FaceReticleOverlay(color: host.isEnrolling ? palette.blue : ((model.reading.score ?? 0) >= 72 && host.enrolledCount > 0 ? palette.emerald : .white.opacity(0.88)),
                                   active: model.reading.faces > 0 || host.isEnrolling)
                    .frame(width: reticleSize, height: reticleSize)
                    .offset(y: -8)
                    .allowsHitTesting(false)

                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        HStack(spacing: 4.5) {
                            LucideIcon(glyph: model.reading.faces > 0 ? .scan : .eyeOff, size: 10.5, strokeWidth: 1.8)
                                .foregroundStyle(.white.opacity(0.92))
                            Text(model.reading.message)
                                .harborFont(10, weight: .semibold)
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.7))

                        Spacer(minLength: 4)

                        if host.enrolledCount > 0, let score = model.reading.score {
                            Text("匹配 \(score)%")
                                .harborFont(10, weight: .bold, design: .rounded)
                                .monospacedDigit()
                                .foregroundStyle(score >= 72 ? Color(red: 0.18, green: 0.96, blue: 0.52) : .white.opacity(0.90))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.45), in: Capsule())
                                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.7))
                        }
                    }
                    .padding(8)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: previewHeight)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.9)
            )

            if host.isEnrolling {
                enrollmentProgressBar
            } else {
                similarityMeter
            }

            HStack(spacing: 7) {
                Button {
                    Task { await host.enrollFace() }
                } label: {
                    HStack(spacing: 5) {
                        LucideIcon(glyph: .scanFace, size: 12, strokeWidth: 1.85)
                        Text(host.enrolledCount == 0 ? "录入面容" : "重新录入")
                            .harborFont(11, weight: .semibold)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 29)
                    .background(
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [palette.blue, palette.blue.opacity(0.82)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.8))
                    )
                }
                .buttonStyle(HarborJellyButtonStyle())
                .disabled(!model.isScanning || host.isEnrolling)

                if host.enrolledCount > 0 {
                    Button {
                        host.forgetFaces()
                    } label: {
                        Text("清除")
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(palette.secondary)
                            .padding(.horizontal, 10)
                            .frame(height: 29)
                            .background(
                                Capsule()
                                    .fill(palette.subtleFill)
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                            )
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                }

                Spacer(minLength: 4)

                HStack(spacing: 3.5) {
                    LucideIcon(glyph: .shieldCheck, size: 10.5, strokeWidth: 1.75)
                        .foregroundStyle(palette.tertiary)
                    Text(privacyNote)
                        .harborFont(9, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .padding(11)
        .harborLiquidGlassCard(radius: 14, emphasized: true)
    }

    private var enrollmentProgressBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("正在采集面容特征，请正视镜头…")
                    .harborFont(10, weight: .medium)
                    .foregroundStyle(palette.primary)
                Spacer()
                Text("\(Int(host.enrollProgress * 100))%")
                    .harborFont(10.5, weight: .bold, design: .rounded)
                    .monospacedDigit()
                    .foregroundStyle(palette.blue)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.trackFill)
                    Capsule()
                        .fill(LinearGradient(colors: [palette.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * CGFloat(min(1, max(0, host.enrollProgress)))))
                }
            }
            .frame(height: 5)
        }
    }

    private var similarityMeter: some View {
        let enrolled = host.enrolledCount > 0
        let score = enrolled ? model.reading.score : nil
        let fraction = Double(score ?? 0) / 100.0
        let matched = (score ?? 0) >= 72

        return HStack(spacing: 8) {
            Text(enrolled ? "实时相似度" : "未录入面容")
                .harborFont(10, weight: .medium)
                .foregroundStyle(palette.secondary)
                .frame(width: 56, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.trackFill)
                    if score != nil, fraction > 0.01 {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: matched
                                        ? [palette.emerald, palette.emeraldBright]
                                        : [palette.blue, palette.blue.opacity(0.75)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(5, geo.size.width * CGFloat(min(1, max(0, fraction)))))
                    }
                }
            }
            .frame(height: 5)

            Text(score.map { "\($0)%" } ?? "—")
                .harborFont(10.5, weight: .bold, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(matched ? palette.emerald : (score == nil ? palette.tertiary : palette.primary))
                .frame(width: 32, alignment: .trailing)
        }
    }

    // MARK: - 2. Lock-Screen Face Unlock Card

    private var unlockCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                HarborMorphToggleIcon(
                    isActive: host.canUnlockNow,
                    from: HarborMorphToggleIcon.lockOutline,
                    to: HarborMorphToggleIcon.unlockOutline,
                    size: 13,
                    strokeWidth: 1.8
                )
                .foregroundStyle(host.canUnlockNow ? palette.emerald : palette.secondary)
                Text("锁屏人脸解锁")
                    .harborFont(12, weight: .semibold)
                    .foregroundStyle(palette.primary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { host.isEnabled },
                    set: { host.isEnabled = $0 }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                setupTile(
                    glyph: .fingerprint,
                    title: "Touch ID",
                    subtitle: host.isSessionUnlocked ? "已验证" : "点击验证",
                    completed: host.isSessionUnlocked
                ) {
                    Task { await host.authorizeSession() }
                }

                setupTile(
                    glyph: .keyRound,
                    title: "开机密码",
                    subtitle: host.hasPassword ? "已加密" : "点击保存",
                    completed: host.hasPassword
                ) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showPasswordField.toggle()
                    }
                }

                setupTile(
                    glyph: .accessibility,
                    title: "辅助功能",
                    subtitle: host.accessibilityGranted ? "已授权" : "前往开启",
                    completed: host.accessibilityGranted
                ) {
                    host.requestAccessibility()
                }
            }

            if showPasswordField {
                HStack(spacing: 6) {
                    SecureField("输入 macOS 开机登录密码", text: $password)
                        .textFieldStyle(.plain)
                        .harborFont(10.5, weight: .regular)
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(palette.subtleFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.8)
                                )
                        )

                    Button("加密保存") {
                        let value = password
                        password = ""
                        withAnimation(.easeOut(duration: 0.14)) {
                            showPasswordField = false
                        }
                        Task { await host.savePassword(value) }
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                    .harborFont(10.5, weight: .semibold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.emerald)
                    )
                }
                .transition(.opacity)
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(host.canUnlockNow ? palette.emerald : palette.amber)
                    .frame(width: 5.5, height: 5.5)
                Text(host.statusLine.isEmpty ? host.readiness : host.statusLine)
                    .harborFont(10, weight: .medium)
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(11)
        .harborLiquidGlassCard(radius: 14)
    }

    private func setupTile(
        glyph: LucideGlyph,
        title: String,
        subtitle: String,
        completed: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    LucideIcon(glyph: glyph, size: 12, strokeWidth: 1.75)
                        .foregroundStyle(completed ? palette.emerald : palette.secondary)
                    Spacer(minLength: 0)
                    LucideIcon(glyph: completed ? .checkCircle2 : .circleDashed, size: 11.5, strokeWidth: 1.75)
                        .foregroundStyle(completed ? palette.emerald : palette.tertiary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .harborFont(10.5, weight: .semibold)
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .harborFont(9, weight: .medium)
                        .foregroundStyle(completed ? palette.emerald : palette.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(completed ? palette.emerald.opacity(0.11) : palette.subtleFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                completed ? palette.emerald.opacity(0.32) : palette.hairline,
                                lineWidth: 0.8
                            )
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HarborJellyButtonStyle())
    }

    private var privacyNote: String {
        if host.isStoreLocked { return "需 Touch ID 解锁" }
        if host.enrolledCount == 0 { return "仅本地处理" }
        return "已录入 \(host.enrolledCount) 人"
    }
}

/// Face ID 风格四角光学取景框
private struct FaceReticleOverlay: View {
    let color: Color
    let active: Bool

    var body: some View {
        Canvas { context, size in
            let cornerLength: CGFloat = 18
            let radius: CGFloat = 10
            let inset: CGFloat = 2
            let minX = inset
            let minY = inset
            let maxX = size.width - inset
            let maxY = size.height - inset

            var path = Path()
            // Top-left
            path.move(to: CGPoint(x: minX, y: minY + cornerLength))
            path.addLine(to: CGPoint(x: minX, y: minY + radius))
            path.addQuadCurve(to: CGPoint(x: minX + radius, y: minY), control: CGPoint(x: minX, y: minY))
            path.addLine(to: CGPoint(x: minX + cornerLength, y: minY))

            // Top-right
            path.move(to: CGPoint(x: maxX - cornerLength, y: minY))
            path.addLine(to: CGPoint(x: maxX - radius, y: minY))
            path.addQuadCurve(to: CGPoint(x: maxX, y: minY + radius), control: CGPoint(x: maxX, y: minY))
            path.addLine(to: CGPoint(x: maxX, y: minY + cornerLength))

            // Bottom-right
            path.move(to: CGPoint(x: maxX, y: maxY - cornerLength))
            path.addLine(to: CGPoint(x: maxX, y: maxY - radius))
            path.addQuadCurve(to: CGPoint(x: maxX - radius, y: maxY), control: CGPoint(x: maxX, y: maxY))
            path.addLine(to: CGPoint(x: maxX - cornerLength, y: maxY))

            // Bottom-left
            path.move(to: CGPoint(x: minX + cornerLength, y: maxY))
            path.addLine(to: CGPoint(x: minX + radius, y: maxY))
            path.addQuadCurve(to: CGPoint(x: minX, y: maxY - radius), control: CGPoint(x: minX, y: maxY))
            path.addLine(to: CGPoint(x: minX, y: maxY - cornerLength))

            if active {
                context.drawLayer { glow in
                    glow.addFilter(.blur(radius: 4))
                    glow.stroke(path, with: .color(color.opacity(0.45)),
                                style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round))
                }
            }
            context.stroke(
                path,
                with: .color(color),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
            )
        }
        .animation(.easeOut(duration: 0.2), value: active)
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
