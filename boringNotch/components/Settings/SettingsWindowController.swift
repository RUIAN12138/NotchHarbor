//
//  SettingsWindowController.swift
//  boringNotch
//
//  Created by Alexander on 2025-06-14.
//

import AppKit
import SwiftUI
import Defaults
import Sparkle

@MainActor
final class SettingsPreviewSession: ObservableObject {
    @Published var liveModel: BoringViewModel?
}

private final class AppearanceTransitionCover: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()
    private var previewSession = SettingsPreviewSession()
    private weak var themeCover: AppearanceTransitionCover?
    private var isClosingWindow = false
    private var openToken = 0
    var previewModel: ((NSScreen?) -> BoringViewModel?)?
    private var updaterController: SPUStandardUpdaterController?
    private var screenObserver: NSObjectProtocol?
    
    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }
    
    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 872, height: 726),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        
        super.init(window: window)
        
        setupWindow()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func setUpdaterController(_ controller: SPUStandardUpdaterController?) {
        self.updaterController = controller
        // Recreate the content view with the proper updater controller
        setupWindow()
    }
    
    private func setupWindow() {
        guard let window = window else { return }
        
        window.title = "Notch Harbor 设置"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentMinSize = NSSize(width: 770, height: 510)
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        
        window.collectionBehavior = [.moveToActiveSpace, .participatesInCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        
        // Ensure proper window behavior
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = false
        
        // Configure window to be a standard document-style window
        window.isRestorable = false
        window.identifier = NSUserInterfaceItemIdentifier("BoringNotchSettingsWindow")
        
        // Create the SwiftUI content
        let settingsView = SettingsView(previewSession: previewSession, updaterController: updaterController) { [weak window] language in
            window?.title = language == "en" ? "Notch Harbor Settings" : "Notch Harbor 设置"
        }
        let hostingView = NSHostingView(rootView: settingsView)
        hostingView.sizingOptions = []
        let container = NSView(frame: window.contentView?.bounds ?? .zero)
        container.wantsLayer = true
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
        window.contentView = container
        window.appearance = Defaults[.appAppearance].name.flatMap(NSAppearance.init(named:))
        
        // Handle window closing
        window.delegate = self

        if let existing = screenObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let window = self.window, window.isVisible else { return }
                self.positionWindowForActiveScreen(window, centerIfHidden: false)
                self.refreshPreviewDisplay()
            }
        }
    }

    @MainActor
    private func positionWindowForActiveScreen(_ window: NSWindow, centerIfHidden: Bool) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let targetScreen: NSScreen
        if centerIfHidden {
            targetScreen = NSScreen.screen(containing: NSEvent.mouseLocation) ?? NSScreen.primaryDisplay ?? screens[0]
        } else {
            let currentFrame = window.frame
            let bestVisible = screens.max { lhs, rhs in
                let li = lhs.visibleFrame.intersection(currentFrame)
                let ri = rhs.visibleFrame.intersection(currentFrame)
                return li.width * li.height < ri.width * ri.height
            }
            if let best = bestVisible {
                let overlap = best.visibleFrame.intersection(currentFrame)
                targetScreen = (overlap.width >= 160 && overlap.height >= 120)
                    ? best
                    : (NSScreen.primaryDisplay ?? screens[0])
            } else {
                targetScreen = NSScreen.primaryDisplay ?? screens[0]
            }
        }

        var safe = targetScreen.visibleFrame
        let reportedMenuBar = max(0, targetScreen.frame.maxY - targetScreen.visibleFrame.maxY)
        let unreservedMenuBar = max(0, targetScreen.effectiveMenuBarHeight - reportedMenuBar)
        safe.size.height = max(200, safe.size.height - unreservedMenuBar)

        let margin: CGFloat = 20
        let maxW = max(window.contentMinSize.width, safe.width - margin * 2)
        let maxH = max(window.contentMinSize.height, safe.height - margin * 2)
        let width = min(window.frame.width, maxW)
        let height = min(window.frame.height, maxH)

        let origin: NSPoint
        if centerIfHidden {
            origin = NSPoint(
                x: round(safe.midX - width * 0.5),
                y: round(safe.midY - height * 0.5)
            )
        } else {
            let x = min(max(window.frame.minX, safe.minX + margin), max(safe.minX + margin, safe.maxX - width - margin))
            let y = min(max(window.frame.minY, safe.minY + margin), max(safe.minY + margin, safe.maxY - height - margin))
            origin = NSPoint(x: round(x), y: round(y))
        }

        let nextFrame = NSRect(origin: origin, size: NSSize(width: round(width), height: round(height)))
        if nextFrame != window.frame {
            window.setFrame(nextFrame, display: true)
        }
    }
    
    func switchAppearance(to mode: HarborAppearance, animated: Bool) {
        guard Defaults[.appAppearance] != mode else { return }
        let choices: [NSAppearance.Name] = [.aqua, .darkAqua]
        let previousPalette = window?.effectiveAppearance.bestMatch(from: choices)
        themeCover?.removeFromSuperview()
        themeCover = nil
        let cover = animated ? makeThemeCover() : nil

        Defaults[.appAppearance] = mode
        Self.applyAppearancePreference()

        guard let cover else { return }
        // Let AppKit and SwiftUI resolve the new appearance under the cover.
        DispatchQueue.main.async { [weak self, weak cover] in
            guard let self, let cover, self.themeCover === cover else { return }
            if self.window?.effectiveAppearance.bestMatch(from: choices) == previousPalette {
                cover.removeFromSuperview()
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.24
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                cover.animator().alphaValue = 0
            } completionHandler: { [weak cover] in
                cover?.removeFromSuperview()
            }
        }
    }

    private func makeThemeCover() -> AppearanceTransitionCover? {
        guard let window, window.isVisible, !window.isMiniaturized, let content = window.contentView,
              let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let image = NSImage(size: content.bounds.size)
        image.addRepresentation(bitmap)
        let cover = AppearanceTransitionCover(frame: content.bounds)
        cover.image = image
        cover.imageScaling = .scaleAxesIndependently
        cover.autoresizingMask = [.width, .height]
        cover.setAccessibilityElement(false)
        content.addSubview(cover, positioned: .above, relativeTo: nil)
        themeCover = cover
        return cover
    }

    static func applyAppearancePreference() {
        let name = Defaults[.appAppearance].name
        let target = name.flatMap(NSAppearance.init(named:))
        if NSApp.appearance?.name != name {
            NSApp.appearance = target
        }
        if SettingsWindowController.shared.window?.appearance?.name != name {
            SettingsWindowController.shared.window?.appearance = target
        }
    }

    func showWindow() {
        guard let window else { return }
        isClosingWindow = false
        openToken += 1
        let token = openToken
        NSApp.setActivationPolicy(.regular)
        // Run after the notch panel's non-activating mouse event has finished.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.openToken == token else { return }
            for other in NSApp.windows where other !== window && (
                other.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
                || other.title.contains("设置")
                || other.title.localizedCaseInsensitiveContains("Settings")
            ) {
                other.alphaValue = 0
                other.orderOut(nil)
                other.close()
            }
            if NSApp.isHidden { NSApp.unhide(nil) }
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            let wasHidden = !window.isVisible || window.alphaValue < 0.05
            if !window.isVisible {
                self.positionWindowForActiveScreen(window, centerIfHidden: true)
            } else {
                self.positionWindowForActiveScreen(window, centerIfHidden: false)
            }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if wasHidden && !reduceMotion {
                window.alphaValue = 0
            }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if wasHidden && !reduceMotion {
                if let layer = window.contentView?.layer {
                    let b = window.contentView?.bounds.size ?? window.frame.size
                    let c = CGPoint(x: b.width * 0.5, y: b.height * 0.5)
                    var start = CATransform3DIdentity
                    start = CATransform3DTranslate(start, c.x, c.y, 0)
                    start = CATransform3DScale(start, 0.974, 0.974, 1)
                    start = CATransform3DTranslate(start, -c.x, -c.y, 0)
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.transform = CATransform3DIdentity
                    CATransaction.commit()
                    let spring = CASpringAnimation(keyPath: "transform")
                    spring.fromValue = NSValue(caTransform3D: start)
                    spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                    spring.mass = 1.0
                    spring.stiffness = 340
                    spring.damping = 30
                    spring.duration = spring.settlingDuration
                    layer.add(spring, forKey: "harborSettingsOpenTransform")
                }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.34, 1.0)
                    window.animator().alphaValue = 1.0
                }
            } else {
                window.alphaValue = 1.0
            }
            self.refreshPreviewDisplay()
        }
    }

    private func refreshPreviewDisplay() {
        let model = previewModel?(window?.screen)
        if previewSession.liveModel !== model { previewSession.liveModel = model }
    }

    override func close() {
        guard let window, window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            super.close()
            relinquishFocus()
            return
        }
        dismissAnimated(window)
    }

    fileprivate func dismissAnimated(_ window: NSWindow) {
        guard !isClosingWindow else { return }
        isClosingWindow = true
        let token = openToken
        if let layer = window.contentView?.layer {
            let b = window.contentView?.bounds.size ?? window.frame.size
            let c = CGPoint(x: b.width * 0.5, y: b.height * 0.5)
            var end = CATransform3DIdentity
            end = CATransform3DTranslate(end, c.x, c.y, 0)
            end = CATransform3DScale(end, 0.980, 0.980, 1)
            end = CATransform3DTranslate(end, -c.x, -c.y, 0)
            let from = layer.presentation()?.transform ?? layer.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = end
            CATransaction.commit()
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: from)
            anim.toValue = NSValue(caTransform3D: end)
            anim.duration = 0.16
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.64, 1.0)
            layer.add(anim, forKey: "harborSettingsOpenTransform")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.64, 1.0)
            window.animator().alphaValue = 0.0
        }, completionHandler: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window, self.openToken == token else { return }
                window.contentView?.layer?.removeAnimation(forKey: "harborSettingsOpenTransform")
                window.contentView?.layer?.transform = CATransform3DIdentity
                window.alphaValue = 1.0
                self.isClosingWindow = false
                self.relinquishFocus()
            }
        })
    }

    private func relinquishFocus() {
        themeCover?.removeFromSuperview()
        previewSession.liveModel = nil
        window?.orderOut(nil)

        // Set app back to accessory mode immediately
        NSApp.setActivationPolicy(.accessory)
    }
}

extension SettingsWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isClosingWindow = false
        relinquishFocus()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !sender.isVisible {
            return true
        }
        dismissAnimated(sender)
        return false
    }
    
    func windowDidBecomeKey(_ notification: Notification) {
        // Ensure app is in regular mode when window becomes key
        NSApp.setActivationPolicy(.regular)
        refreshPreviewDisplay()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        if window?.isVisible == true { refreshPreviewDisplay() }
    }
    
    func windowDidResignKey(_ notification: Notification) {
    }
    
}
