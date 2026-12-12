//
//  HoverButton.swift
//  boringNotch
//
//  Created by Kraigo on 04.09.2024.
//

import SwiftUI

private struct HarborControlHoverKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

/// True while the enclosing control is actually held down. Glyph animation
/// hangs off the latched pulse below instead, because a click releases long
/// before a move script finishes.
struct HarborControlPressKey: EnvironmentKey {
    static let defaultValue = false
}

/// True from the moment a control is clicked until its glyph move has played
/// out. One click = one full playback at the authored speed.
struct HarborControlClickKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var harborControlHover: Bool? {
        get { self[HarborControlHoverKey.self] }
        set { self[HarborControlHoverKey.self] = newValue }
    }
}

extension EnvironmentValues {
    var harborControlPressed: Bool {
        get { self[HarborControlPressKey.self] }
        set { self[HarborControlPressKey.self] = newValue }
    }

    var harborControlClicking: Bool {
        get { self[HarborControlClickKey.self] }
        set { self[HarborControlClickKey.self] = newValue }
    }
}

/// Turns a momentary press into a fixed-length click pulse.
///
/// `configuration.isPressed` is only true while the mouse is held, roughly
/// 80 ms for a normal click, while the glyph scripts run 0.3–0.7 s. Feeding the
/// press flag straight to the icon cut every move off the instant the button
/// was released. Latching it for the length of the longest script keeps the
/// click honest: the animation starts on the click and always finishes.
struct HarborPressEnvelope<Label: View>: View {
    let pressed: Bool
    private let label: Label
    @State private var clicking = false
    @State private var endTask: Task<Void, Never>?

    /// Longest script is the gear spin (0.62 s) plus its settle frame.
    private static var pulseLength: Int { 700 }

    init(pressed: Bool, @ViewBuilder label: () -> Label) {
        self.pressed = pressed
        self.label = label()
    }

    var body: some View {
        label
            .environment(\.harborControlPressed, pressed)
            .environment(\.harborControlClicking, clicking)
            .onChange(of: pressed) { _, down in
                guard down else { return }
                pulse()
            }
            .onDisappear { endTask?.cancel() }
    }

    private func pulse() {
        endTask?.cancel()
        clicking = true
        endTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.pulseLength))
            guard !Task.isCancelled else { return }
            clicking = false
        }
    }
}

private struct HarborControlIconHover: ViewModifier {
    let illuminates: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointerInside = false
    @State private var playback = 0

    func body(content: Content) -> some View {
        let active = isEnabled && pointerInside
        content
            .overlay {
                if illuminates {
                    GeometryReader { geometry in
                        // Follow the control's own footprint: square icon
                        // buttons read as a circle, wide pills keep their
                        // capsule, larger cards stay gently rounded.
                        let size = geometry.size
                        let shape = RoundedRectangle(cornerRadius: min(12, min(size.width, size.height) * 0.5),
                                                     style: .continuous)
                        // A soft bloom that grows in place instead of a streak
                        // crossing the control: the streak was the part that read
                        // as a flash.
                        shape.fill(.primary.opacity(active ? 0.028 : 0))
                            .overlay {
                                RadialGradient(colors: [.white.opacity(0.085), .white.opacity(0.018), .clear],
                                               center: UnitPoint(x: 0.5, y: 0.22),
                                               startRadius: 0,
                                               endRadius: max(size.width, size.height) * 0.72)
                                    .blendMode(.plusLighter)
                            }
                            .overlay {
                                // Hairline rim light on the top edge only.
                                shape.strokeBorder(
                                    LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.02)],
                                                   startPoint: .top, endPoint: .bottom),
                                    lineWidth: 0.8)
                            }
                            .clipShape(shape)
                            .scaleEffect(active && !reduceMotion ? 1 : 0.94)
                            .opacity(active ? 1 : 0)
                            .animation(reduceMotion ? nil : HarborMotion.snappy, value: active)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .environment(\.harborControlHover, active)
            .onHover { pointerInside = $0 }
            .onChange(of: active) { _, active in
                if illuminates && active && !reduceMotion { playback += 1 }
            }
    }
}

/// Plays a short glyph action on press, never on hover.
/// Every glyph family gets its own recognisable move — a gear turns, a folder
/// hinges, a clip stamps, a bell shakes — instead of one generic nudge. The
/// rhythm is a small script of eased steps, so each family can have its own
/// timing without a second animation engine or a keyframe track per style.
private struct HarborIconMotion: ViewModifier {
    let name: String
    var hovered: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.harborControlClicking) private var clicking
    @State private var phase: Double = 0
    @State private var runID = 0

    private var isGear: Bool { name.hasPrefix("gear") }

    func body(content: Content) -> some View {
        // The resting pose is the glyph itself. Nothing grows, lifts or leans
        // while the pointer merely sits on a control: only the click impulse
        // below produces motion, and it always returns to zero.
        let style = HarborGlyphStyle(name: name)
        let pose = style.pose(reduceMotion ? 0 : phase)
        return content
            .scaleEffect(x: pose.scaleX, y: pose.scaleY, anchor: pose.anchor)
            .rotationEffect(.degrees(pose.rotation))
            .rotation3DEffect(.degrees(pose.flipDegrees), axis: pose.flipAxis,
                              anchor: pose.anchor, perspective: 0.45)
            .offset(x: pose.offset.width, y: pose.offset.height)
            .onChange(of: clicking) { _, active in
                if active { play() }
            }
            // The rim used to be drawn on top of the symbol, which doubled
            // every tooth; the glyph itself already is a gear.
    }

    /// Fires the glyph's move script once per click. Held state has no effect:
    /// a press that starts outside never plays, and holding the button does
    /// not loop the move.
    private func play() {
        guard isEnabled, !reduceMotion else { return }
        let run = runID &+ 1
        runID = run
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { phase = 0 }
        let style = HarborGlyphStyle(name: name)
        Task { @MainActor in
            for step in style.steps {
                guard run == runID else { return }
                withAnimation(step.curve) { phase = step.value }
                try? await Task.sleep(nanoseconds: UInt64(step.hold * 1_000_000_000))
            }
        }
    }

    /// The gear's rim is drawn by hand so it can keep its teeth at any size.
    private var gearRim: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                HarborGearRim()
                    .stroke(.foreground, style: StrokeStyle(lineWidth: side * 0.083, lineJoin: .round))
                    .frame(width: side, height: side)
                Circle()
                    .stroke(.foreground, lineWidth: side * 0.083)
                    .frame(width: side * 0.28, height: side * 0.28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// One move per glyph family. `pose(_:)` maps the 0…1 impulse to concrete
/// transforms, `steps` sets the rhythm, so a bell shakes and a folder hinges
/// without a second animation engine.
private struct HarborGlyphStyle {
    enum Kind: Equatable {
        case spin, hinge, stamp, shake, bounce, sway, tilt, rise, sink, slide(CGFloat), wobble, lift
    }

    struct Step {
        var value: Double
        var hold: Double
        var curve: Animation = HarborMotion.snappy
    }

    let style: Kind

    init(name: String) {
        let glyph = name.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { glyph.contains($0) } }
        switch true {
        case glyph.hasPrefix("gear"), has("arrow.clockwise"), has("arrow.counterclockwise"),
             has("repeat"), has("refresh"), has("arrow.triangle.2"), has("disc"), has("progress"):
            style = .spin
        case has("folder"), has("shelf"), has("archivebox"), has("calendar"), has("book"), has("doc.text"):
            style = .hinge
        case has("clipboard"), has("doc.on.doc"), has("checkmark"), has("square.and.arrow.down"):
            style = .stamp
        case has("trash"), has("bell"), has("lock"), has("shield"), has("exclamationmark"), has("xmark"):
            style = .shake
        case has("music"), has("heart"), has("star"), has("sparkles"), has("play"), has("pause"),
             has("bolt"), glyph == "sun.max", has("sun"), has("brightness"), has("lightbulb"),
             has("flame"), has("thermometer"):
            style = .bounce
        case has("leaf"), has("wind"), has("waveform"), has("speaker"), has("wifi"), has("antenna"), has("fan"):
            style = .sway
        case has("pin"), has("map"), has("location"), has("paperplane"), has("scope"):
            style = .tilt
        case has("arrow.up"), has("chevron.up"):
            style = .rise
        case has("arrow.down"), has("chevron.down"):
            style = .sink
        case has("arrow.left"), has("chevron.left"), has("backward"), has("arrow.uturn.backward"):
            style = .slide(-3.2)
        case has("arrow.right"), has("chevron.right"), has("forward"), has("arrow.uturn.forward"):
            style = .slide(3.2)
        case has("ellipsis"), has("slider"), has("shuffle"), has("line.3"), has("list.bullet"):
            style = .wobble
        default:
            style = .lift
        }
    }

    var steps: [Step] {
        switch style {
        case .spin:
            [Step(value: 1, hold: 0.62, curve: HarborMotion.smooth)]
        case .hinge:
            [Step(value: 1, hold: 0.15, curve: HarborMotion.snappy),
             Step(value: -0.16, hold: 0.12, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.16, curve: HarborMotion.snappy)]
        case .stamp:
            [Step(value: 1, hold: 0.07, curve: HarborMotion.quick),
             Step(value: -0.33, hold: 0.10, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.11, curve: HarborMotion.quick)]
        case .shake:
            [Step(value: 1, hold: 0.055, curve: HarborMotion.quick),
             Step(value: -0.85, hold: 0.055, curve: HarborMotion.quick),
             Step(value: 0.62, hold: 0.055, curve: HarborMotion.quick),
             Step(value: -0.34, hold: 0.055, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.07, curve: HarborMotion.quick)]
        case .bounce:
            [Step(value: 1, hold: 0.11, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.09, curve: HarborMotion.quick),
             Step(value: 0.48, hold: 0.10, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.11, curve: HarborMotion.quick)]
        case .sway:
            [Step(value: 1, hold: 0.16, curve: HarborMotion.snappy),
             Step(value: -0.32, hold: 0.13, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.19, curve: HarborMotion.snappy)]
        case .tilt:
            [Step(value: 1, hold: 0.14, curve: HarborMotion.snappy),
             Step(value: -0.22, hold: 0.10, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.13, curve: HarborMotion.snappy)]
        case .rise, .sink:
            [Step(value: 1, hold: 0.13, curve: HarborMotion.snappy),
             Step(value: 0, hold: 0.15, curve: HarborMotion.snappy)]
        case .slide:
            [Step(value: 1, hold: 0.12, curve: HarborMotion.quick),
             Step(value: -0.2, hold: 0.10, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.11, curve: HarborMotion.quick)]
        case .wobble:
            [Step(value: 1, hold: 0.07, curve: HarborMotion.quick),
             Step(value: -0.55, hold: 0.07, curve: HarborMotion.quick),
             Step(value: 0.32, hold: 0.07, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.08, curve: HarborMotion.quick)]
        case .lift:
            [Step(value: 1, hold: 0.11, curve: HarborMotion.quick),
             Step(value: -0.16, hold: 0.12, curve: HarborMotion.quick),
             Step(value: 0, hold: 0.11, curve: HarborMotion.quick)]
        }
    }

    struct Pose {
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        var rotation: Double = 0
        var offset: CGSize = .zero
        var flipDegrees: Double = 0
        var flipAxis: (x: CGFloat, y: CGFloat, z: CGFloat) = (1, 0, 0)
        var anchor: UnitPoint = .center
    }

    func pose(_ impulse: Double) -> Pose {
        let p = CGFloat(impulse)
        var pose = Pose()
        switch style {
        case .spin:
            pose.rotation = Double(p) * 360
        case .hinge:
            pose.flipDegrees = Double(p) * 27
            pose.anchor = .bottom
            pose.offset.height = p * -0.8
        case .stamp:
            pose.scaleX = 1 + p * 0.16
            pose.scaleY = 1 - p * 0.24
            pose.anchor = .bottom
        case .shake:
            pose.rotation = Double(p) * 8
            pose.offset.width = p * 1.5
        case .bounce:
            pose.offset.height = -p * 5.2
            pose.scaleX = 1 + p * 0.05
            pose.scaleY = 1 - p * 0.03
        case .sway:
            pose.rotation = Double(p) * 15
            pose.offset.width = p * 1.2
        case .tilt:
            pose.rotation = Double(p) * -19
            pose.offset.height = -p * 2.6
        case .rise:
            pose.offset.height = -p * 4.4
            pose.rotation = Double(p) * -9
        case .sink:
            pose.offset.height = p * 3.4
        case .slide(let distance):
            pose.offset.width = p * distance
            pose.scaleX = 1 + p * 0.1
        case .wobble:
            pose.rotation = Double(p) * 10
            pose.offset.width = p * 1.7
        case .lift:
            pose.offset.height = -p * 2.4
            pose.scaleY = 1 + p * 0.12
            pose.scaleX = 1 - p * 0.06
        }
        return pose
    }
}

/// Resting bloom instead of a sweeping streak. The old version sent a bright
/// band across the control on entry, which on a 20 pt glyph read as a flash;
/// this one grows a soft highlight in place and never travels.
private struct HarborShine<S: Shape>: ViewModifier {
    let shape: S
    let active: Bool
    var intensity: Double = 0.26
    var duration: Double = 0.34
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { geometry in
                        let size = geometry.size
                        ZStack {
                            RadialGradient(colors: [.white.opacity(intensity * 0.30),
                                                    .white.opacity(intensity * 0.06),
                                                    .clear],
                                           center: UnitPoint(x: 0.5, y: 0.18),
                                           startRadius: 0,
                                           endRadius: max(size.width, size.height) * 0.78)
                                .blendMode(.plusLighter)
                            shape.stroke(
                                LinearGradient(colors: [.white.opacity(intensity * 0.55),
                                                        .white.opacity(0.02)],
                                               startPoint: .top, endPoint: .bottom),
                                lineWidth: 0.9)
                        }
                        .clipShape(shape)
                        .scaleEffect(active ? 1 : 0.95)
                        .opacity(active ? 1 : 0)
                        .animation(.snappy(duration: duration, extraBounce: 0), value: active)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
            }
    }
}

private struct HarborGearRim: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) * 0.43
        let pitch = 2 * Double.pi / 8
        let tooth: [(Double, CGFloat)] = [(-0.5, 0.75), (-0.31, 0.75), (-0.21, 1),
                                         (0.21, 1), (0.31, 0.75)]
        var outline = Path()
        for index in 0..<8 {
            for (pointIndex, sample) in tooth.enumerated() {
                let angle = pitch * (Double(index) + sample.0) - .pi / 2
                let point = CGPoint(x: rect.midX + cos(angle) * radius * sample.1,
                                    y: rect.midY + sin(angle) * radius * sample.1)
                if index == 0 && pointIndex == 0 { outline.move(to: point) }
                else { outline.addLine(to: point) }
            }
        }
        outline.closeSubpath()
        return outline
    }
}

extension View {
    func harborIconMotion(_ name: String = "", hovered: Bool? = nil) -> some View {
        modifier(HarborIconMotion(name: name, hovered: hovered))
    }

    func harborControlIconHover(illuminates: Bool = false) -> some View {
        modifier(HarborControlIconHover(illuminates: illuminates))
    }

    func harborShine<S: Shape>(shape: S, active: Bool, intensity: Double = 0.26,
                               duration: Double = 0.34) -> some View {
        modifier(HarborShine(shape: shape, active: active, intensity: intensity, duration: duration))
    }

    func harborButtonMotion(pressed: Bool, pressedScale: CGFloat = 0.94) -> some View {
        modifier(HarborButtonMotion(pressed: pressed, pressedScale: pressedScale))
    }
}

private struct HarborButtonMotion: ViewModifier {
    let pressed: Bool
    let pressedScale: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(isEnabled && pressed && !reduceMotion ? pressedScale : 1)
            .brightness(isEnabled && pressed ? -0.10 : 0)
            .animation(reduceMotion ? nil : HarborMotion.bouncy, value: pressed)
            .harborControlIconHover(illuminates: true)
    }
}

/// Preserves the native bezel and activation behavior in forms and sheets.
struct HarborSystemButtonStyle: PrimitiveButtonStyle {
    enum Bezel { case automatic, bordered, prominent, accessory, borderless }
    let bezel: Bezel

    init(_ bezel: Bezel) { self.bezel = bezel }

    func makeBody(configuration: Configuration) -> some View {
        Group {
            switch bezel {
            case .automatic: Button(configuration).buttonStyle(.automatic)
            case .bordered: Button(configuration).buttonStyle(.bordered)
            case .prominent: Button(configuration).buttonStyle(.borderedProminent)
            case .accessory: Button(configuration).buttonStyle(AccessoryBarButtonStyle())
            case .borderless: Button(configuration).buttonStyle(.borderless)
            }
        }
        .harborControlIconHover(illuminates: true)
    }
}

/// Every icon in the app changes shape on hover rather than sliding: the line
/// form swaps for its filled or opened counterpart with the system's symbol
/// replacement transition. Variants are resolved once per name and cached,
/// with a small override table for symbols that have no plain `.fill`.
/// A popover lives in its own window, so its chrome follows the *app* appearance
/// while the notch injects its own darker `colorScheme` into the content. That
/// mismatch is what rendered the battery panel white-on-white. Reading the
/// scheme from the same source the chrome uses keeps text and panel in step.
struct HarborPopoverChrome: ViewModifier {
    /// Only the popover root should paint a surface; content nested inside an
    /// existing popover would otherwise draw a second card on top of it.
    var fillsSurface = false

    private var scheme: ColorScheme {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    private var surface: Color {
        scheme == .dark
            ? Color(red: 0.11, green: 0.11, blue: 0.12)
            : Color(red: 0.98, green: 0.98, blue: 0.99)
    }

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, scheme)
            .background {
                if fillsSurface {
                    // A vibrant popover tints itself with whatever sits behind
                    // it, so a white page washes the panel out. An opaque layer
                    // keeps the background fixed and the text predictable.
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(surface)
                }
            }
    }
}

extension View {
    /// Apply to the root of every `.popover` content view.
    func harborPopoverChrome(fillsSurface: Bool = false) -> some View {
        modifier(HarborPopoverChrome(fillsSurface: fillsSurface))
    }
}

enum HarborSymbolVariant {
    private static var cache: [String: String] = [:]

    private static let overrides: [String: String] = [
        "envelope": "envelope.open",
        "envelope.fill": "envelope.open.fill",
        "tray": "tray.full",
        "calendar": "calendar.badge.checkmark",
        "music.note": "music.note.list",
        "terminal": "terminal.fill",
        "doc.on.clipboard": "doc.on.clipboard.fill",
        "arrow.clockwise": "arrow.triangle.2.circlepath",
        "arrow.counterclockwise": "arrow.triangle.2.circlepath",
        "pin": "pin.fill",
        "pin.fill": "pin.fill",
        "gearshape": "gearshape.fill",
        "gear": "gear",
        "ellipsis": "ellipsis.circle",
        "speaker.wave.2": "speaker.wave.3.fill",
        "speaker.wave.1": "speaker.wave.2.fill",
        "chevron.right": "chevron.right.circle.fill",
        "chevron.left": "chevron.left.circle.fill",
        "xmark": "xmark.circle.fill",
        "trash": "trash.fill",
        "bell": "bell.fill",
        "lock": "lock.fill",
        "play.fill": "pause.fill",
        "pause.fill": "play.fill",
        "backward.fill": "backward.fill",
        "forward.fill": "forward.fill",
        "sun.max": "sun.max.fill",
        "moon": "moon.fill",
        "wifi": "wifi",
        "battery.100": "battery.100",
        "square.and.arrow.up": "square.and.arrow.up.fill",
        "square.and.arrow.down": "square.and.arrow.down.fill",
    ]

    static func hoverName(for name: String) -> String {
        if let cached = cache[name] { return cached }
        let resolved = resolve(name)
        cache[name] = resolved
        return resolved
    }

    private static func resolve(_ name: String) -> String {
        if let override = overrides[name],
           NSImage(systemSymbolName: override, accessibilityDescription: nil) != nil {
            return override
        }
        if name.hasSuffix(".fill") || name.hasSuffix(".circle.fill") { return name }
        let filled = name + ".fill"
        if NSImage(systemSymbolName: filled, accessibilityDescription: nil) != nil { return filled }
        return name
    }
}

struct HarborIcon: View {
    let systemName: String
    /// Kept for call-site compatibility. Hover no longer changes the glyph:
    /// a symbol that swaps as the pointer passes reads as an animation nobody
    /// asked for. The filled variant is now the pressed pose only.
    var hovered: Bool? = nil

    @Environment(\.harborControlClicking) private var clicking
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = clicking
        return Image(systemName: active ? HarborSymbolVariant.hoverName(for: systemName) : systemName)
            .contentTransition(.symbolEffect(.replace))
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: active)
    }
}

func HarborLabel(_ title: LocalizedStringKey, systemImage: String) -> Label<Text, HarborIcon> {
    Label { Text(title) } icon: { HarborIcon(systemName: systemImage) }
}

@_disfavoredOverload
func HarborLabel<S: StringProtocol>(_ title: S, systemImage: String) -> Label<Text, HarborIcon> {
    Label { Text(title) } icon: { HarborIcon(systemName: systemImage) }
}

/// A single selection surface travels behind fixed-width controls.
struct HarborSelectionTrack<Item: Hashable, Indicator: View, ItemView: View>: View {
    let items: [Item]
    let selection: Item
    let height: CGFloat
    let spacing: CGFloat
    @ViewBuilder var indicator: () -> Indicator
    @ViewBuilder var item: (Item) -> ItemView

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let count = CGFloat(items.count)
            let width = max(0, (geometry.size.width - max(0, count - 1) * spacing) / max(1, count))
            ZStack(alignment: .leading) {
                if let index = items.firstIndex(of: selection) {
                    indicator()
                        .frame(width: width, height: height)
                        .offset(x: CGFloat(index) * (width + spacing))
                        .animation(reduceMotion ? nil : HarborMotion.snappy, value: selection)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                HStack(spacing: spacing) {
                    ForEach(items, id: \.self) { option in
                        item(option).frame(width: width, height: height)
                    }
                }
            }
            .frame(height: height)
        }
        .frame(height: height)
    }
}

struct HoverButton: View {
    var icon: String
    var iconColor: Color = .primary;
    var scale: Image.Scale = .medium
    var action: () -> Void
    var contentTransition: ContentTransition = .symbolEffect;

    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        let size = CGFloat(scale == .large ? 40 : 30)

        Button(action: action) {
            Rectangle()
                .fill(.clear)
                .contentShape(Rectangle())
                .frame(width: size, height: size)
                .overlay {
                    Group {
                        if usesSharedGlassShell {
                            NotchControlSurface(
                                shape: Capsule(), emphasized: scale == .large, isHovered: isHovering
                            )
                        } else {
                            Capsule().fill(isHovering ? Color.primary.opacity(0.09) : .clear)
                        }
                    }
                        .frame(width: size, height: size)
                        .overlay {
                            HarborIcon(systemName: icon, hovered: isHovering)
                                .foregroundColor(iconColor)
                                .contentTransition(contentTransition)
                                .font(scale == .large ? .largeTitle : .body)
                                .sharedGlassForeground(opacity: 0.38)
                        }
                }
        }
        .buttonStyle(NotchControlStyle())
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                isHovering = hovering
            }
        }
    }

}
