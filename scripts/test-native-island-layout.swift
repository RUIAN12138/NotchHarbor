import AppKit

@main
struct HarborIslandLayoutMain {
    @MainActor
    static func main() async {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        await NotchHarborLiveActivityWidget.runNativeIslandLayoutAcceptance()
    }
}
