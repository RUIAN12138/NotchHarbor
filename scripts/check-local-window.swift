import AppKit
import CoreGraphics

// Window Server can hide all application windows while the session is
// locked. Let the installer distinguish this from an actual launch failure.
if CommandLine.arguments.dropFirst().first == "--session-state" {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    print((session?["CGSSessionScreenIsLocked"] as? Bool) == true ? "locked" : "unlocked")
    exit(EXIT_SUCCESS)
}

let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
let id = Bundle(url: path)?.bundleIdentifier
let verifyQuietLaunch = CommandLine.arguments.contains("--quiet-launch")
let deadline = Date().addingTimeInterval(18)
var quietSince: Date?
while Date() < deadline {
    let matches = NSRunningApplication.runningApplications(withBundleIdentifier: id ?? "")
    if matches.count == 1, let app = matches.first, app.isFinishedLaunching,
       app.bundleURL?.resolvingSymlinksInPath() == path {
        if !verifyQuietLaunch {
            print(app.processIdentifier)
            exit(EXIT_SUCCESS)
        }
        let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        let ownedWindows = windows.compactMap { window -> (layer: Int, rect: CGRect, onScreen: Bool)? in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier,
                  let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let onScreen = (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
            return (layer, rect, onScreen)
        }
        // The panel resizes with its content. Match its top-centred placement,
        // allowing for the small Window Server inset while the screen is locked.
        let screens = NSScreen.screens.compactMap { screen -> (frame: CGRect, visible: CGRect)? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let frame = CGDisplayBounds(id.uint32Value)
            // The rail uses visibleFrame, excluding the menu bar and macOS Dock.
            // Window Server reports positions from the top of each display.
            let visible = screen.visibleFrame
            return (frame, CGRect(x: frame.minX + (visible.minX - screen.frame.minX),
                                  y: frame.minY + (screen.frame.maxY - visible.maxY),
                                  width: visible.width, height: visible.height))
        }
        let notchReady = ownedWindows.contains { window in
            window.layer > 0 && window.rect.width > 0 && window.rect.height > 0
                && screens.contains { screen in
                    abs(window.rect.midX - screen.frame.midX) < 12 && abs(window.rect.minY - screen.frame.minY) < 12
                }
        }
        // The app has two presentation modes: the notch panel sits top-centred,
        // while the floating dock hugs a screen edge. Accept either, otherwise
        // installing in floating-dock mode always times out.
        let dockReady = ownedWindows.contains { window in
            window.layer == NSWindow.Level.floating.rawValue && window.rect.width >= 200 && window.rect.height >= 200
                && screens.contains { screen in
                    let area = screen.visible
                    return area.intersects(window.rect) && (
                        abs(window.rect.maxX - area.maxX) < 48 || abs(window.rect.minX - area.minX) < 48
                        || abs(window.rect.maxY - area.maxY) < 48 || abs(window.rect.minY - area.minY) < 48
                    )
                }
        }
        let panelReady = notchReady || dockReady
        let settingsVisible = ownedWindows.contains {
            $0.onScreen && $0.layer == 0 && $0.rect.width >= 640 && $0.rect.height >= 450
        }
        if panelReady && !settingsVisible {
            let now = Date()
            if let quietSince, now.timeIntervalSince(quietSince) >= 0.55 {
                print(app.processIdentifier)
                exit(EXIT_SUCCESS)
            }
            quietSince = quietSince ?? now
        } else {
            quietSince = nil
        }
    } else {
        quietSince = nil
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
}

fputs(verifyQuietLaunch ? "Notch Harbor did not start with an island or floating-dock panel and closed settings.\n"
                        : "Notch Harbor did not finish launching.\n", stderr)
exit(EXIT_FAILURE)
