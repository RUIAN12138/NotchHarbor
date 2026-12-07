//
//  HarborMorphLiveIcon.swift
//  boringNotch
//
//  The SwiftUI `Shape` version of the morph redraws the whole notch subtree on
//  every frame. Measured on this machine a single round trip cost 40% CPU — the
//  notch window is large enough that the invalidated surface, not the 18-point
//  path, is what hurts. A `CAShapeLayer` only re-renders its own backing store,
//  so the same maths runs at a fraction of the price and the mark can actually
//  idle-breathe.
//

import SwiftUI
import QuartzCore

struct HarborMorphLiveIcon: NSViewRepresentable {
    var glyph: HarborMorphGlyph
    var tint: Color = .white
    var lineWidth: CGFloat = 1.3
    /// Breathes toward a neighbouring outline every few seconds. The trip stops
    /// at 42% of the way, so the icon never reads as a different tool.
    var ambient: Bool = true
    /// Increment on click to play a crisp morphicons spring pulse animation.
    var pulse: Int = 0

    func makeNSView(context: Context) -> HarborMorphLayerView {
        let view = HarborMorphLayerView()
        view.lineWidth = lineWidth
        view.strokeColor = NSColor(tint)
        view.ambient = ambient
        view.setGlyph(glyph, animated: false)
        view.syncPulseToken(pulse)
        return view
    }

    func updateNSView(_ view: HarborMorphLayerView, context: Context) {
        view.lineWidth = lineWidth
        view.strokeColor = NSColor(tint)
        view.ambient = ambient
        view.setGlyph(glyph, animated: true)
        view.triggerClickPulse(pulse)
    }
}

final class HarborMorphLayerView: NSView {
    private let glyphLayer = CAShapeLayer()
    private var pair: (from: HarborMorphGlyph, to: HarborMorphGlyph) = (.terminal, .terminal)
    private var progress: CGFloat = 1
    private var lastPulseToken: Int = 0

    /// Lucide / morphicons 24×24 paths use a top-left origin; flip AppKit's
    /// Y-up coordinate space so every glyph renders right-side up.
    override var isFlipped: Bool { true }

    private var link: CADisplayLink?
    private var animStart: CFTimeInterval = 0
    private var animDuration: CFTimeInterval = 0
    private var animFrom: CGFloat = 0
    private var animTo: CGFloat = 0
    private var animCurve: (Double) -> CGFloat = { $0 }
    private var completion: (() -> Void)?

    private var ambientTimer: Timer?

    var ambient: Bool = true {
        didSet {
            guard ambient != oldValue else { return }
            scheduleAmbient()
        }
    }
    // `updateNSView` fires on every SwiftUI pass of the notch, so comparing
    // first matters: an unconditional redraw would rebuild the path at 60fps
    // for the whole time the island is on screen.
    var lineWidth: CGFloat = 1.3 {
        didSet {
            guard lineWidth != oldValue else { return }
            glyphLayer.lineWidth = lineWidth
            redraw()
        }
    }
    var strokeColor: NSColor = .white {
        didSet {
            guard strokeColor != oldValue else { return }
            glyphLayer.strokeColor = strokeColor.cgColor
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        glyphLayer.fillColor = nil
        glyphLayer.lineWidth = lineWidth
        glyphLayer.lineCap = .round
        glyphLayer.lineJoin = .round
        glyphLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(glyphLayer)
    }

    /// The mark lives inside a SwiftUI button; the layer must never eat the click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        glyphLayer.frame = bounds
        redraw()
    }

    /// The notch can be dragged onto an external 1x display; without this the
    /// layer keeps the built-in screen's scale and the outline turns soft.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glyphLayer.contentsScale = window?.backingScaleFactor ?? 2
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            teardown()
        } else {
            scheduleAmbient()
        }
    }

    // MARK: - Shape

    func setGlyph(_ next: HarborMorphGlyph, animated: Bool) {
        guard next != pair.to else { return }
        if animated, progress >= 1 {
            // Start from the outline currently on screen, which after a settle
            // is the old target.
            pair = (pair.to, next)
            progress = 0
            redraw()
            animate(from: 0, to: 1, duration: 0.46, curve: Self.spring
            ) { [weak self] in
                self?.scheduleAmbient()
            }
        } else {
            stopAnimation()
            pair = (next, next)
            progress = 1
            redraw()
            scheduleAmbient()
        }
    }

    func syncPulseToken(_ token: Int) {
        lastPulseToken = token
    }

    func triggerClickPulse(_ token: Int) {
        guard token != lastPulseToken else { return }
        lastPulseToken = token
        let base = pair.to
        guard let neighbour = HarborMorphGlyph.neighbour(of: base) else { return }
        stopAnimation()
        pair = (base, neighbour)
        progress = 0
        redraw()
        animate(from: 0, to: 0.56, duration: 0.16, curve: Self.easeOut) { [weak self] in
            guard let self else { return }
            self.animate(from: 0.56, to: 0, duration: 0.28, curve: Self.spring) { [weak self] in
                guard let self else { return }
                self.pair = (base, base)
                self.progress = 1
                self.redraw()
            }
        }
    }

    private func redraw() {
        guard bounds.width > 2, bounds.height > 2 else { return }
        let inset = lineWidth / 2 + 0.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let clamped = max(-0.15, min(1.25, progress))
        let shape = HarborMorphShape(progress: clamped,
                                     from: HarborMorphGlyphs.outlines[pair.from] ?? [],
                                     to: HarborMorphGlyphs.outlines[pair.to] ?? [])
        glyphLayer.path = shape.path(in: rect).cgPath
    }

    // MARK: - Animation

    private func animate(from: CGFloat,
                         to: CGFloat,
                         duration: CFTimeInterval,
                         curve: @escaping (Double) -> CGFloat,
                         completion: (() -> Void)? = nil) {
        animFrom = from
        animTo = to
        animDuration = duration
        animCurve = curve
        self.completion = completion
        animStart = CACurrentMediaTime()

        if link == nil {
            let newLink = displayLink(target: self, selector: #selector(tick))
            // 30 fps is plenty for a shape this small, and keeps the wake-ups low.
            newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 30, preferred: 30)
            newLink.add(to: .main, forMode: .common)
            link = newLink
        }
    }

    @objc private func tick() {
        let elapsed = CACurrentMediaTime() - animStart
        let t = animDuration > 0 ? min(1, elapsed / animDuration) : 1
        progress = animFrom + (animTo - animFrom) * animCurve(t)
        redraw()
        guard t >= 1 else { return }
        progress = animTo
        redraw()
        stopAnimation()
        let done = completion
        completion = nil
        done?()
    }

    private func stopAnimation() {
        link?.invalidate()
        link = nil
    }

    private func teardown() {
        stopAnimation()
        ambientTimer?.invalidate()
        ambientTimer = nil
    }

    /// Settles over ~1s with a slight overshoot, close enough to the spring the
    /// SwiftUI version used without needing a per-frame SwiftUI update.
    private static func spring(_ t: Double) -> CGFloat {
        CGFloat(1 - exp(-5.2 * t) * cos(6.2 * t))
    }

    private static func easeOut(_ t: Double) -> CGFloat {
        CGFloat(1 - pow(1 - t, 3))
    }

    // MARK: - Ambient breathing

    private func scheduleAmbient() {
        ambientTimer?.invalidate()
        ambientTimer = nil
        guard ambient, window != nil else { return }
        guard window?.occlusionState.contains(.visible) ?? true else { return }
        let gap = Double.random(in: 12...18)
        let timer = Timer(timeInterval: gap, repeats: false) { [weak self] _ in
            self?.breathe()
            self?.scheduleAmbient()
        }
        RunLoop.main.add(timer, forMode: .common)
        ambientTimer = timer
    }

    private func breathe() {
        guard progress >= 1, link == nil,
              let neighbour = HarborMorphGlyph.neighbour(of: pair.from) else { return }
        pair = (pair.from, neighbour)
        progress = 0
        animate(from: 0, to: 0.42, duration: 0.5, curve: Self.easeOut) { [weak self] in
            guard let self else { return }
            self.animate(from: 0.42, to: 0, duration: 0.5, curve: Self.easeOut) { [weak self] in
                guard let self else { return }
                self.pair = (self.pair.from, self.pair.from)
                self.redraw()
            }
        }
    }
}
