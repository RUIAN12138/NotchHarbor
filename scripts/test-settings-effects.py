#!/usr/bin/env python3
"""Run production settings, timers and shelf logic in isolation on macOS.

Use the app's pinned Defaults checkout. No normal preference domain, general
pasteboard, real EventKit store, permission request, or visible window is used.
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "boringNotch"
SHELF = APP / "components/Shelf"
SETTINGS = (APP / "components/Settings/SettingsView.swift").read_text()
CONSTANTS = (APP / "models/Constants.swift").read_text()
MUSIC = (APP / "managers/MusicManager.swift").read_text()
CALENDAR = (APP / "components/Calendar/BoringCalendar.swift").read_text()


def section(src, start, end):
    pos = src.index(start)
    return src[pos:src.index(end, pos + len(start))]


def production_types():
    return (section(SETTINGS, "enum HarborLoginItem {", "private struct HarborLoginItemControls:")
            + section(CONSTANTS, "enum HarborPresentationMode:", "enum HarborFloatingDockEdge:")
            + section(CONSTANTS, "enum HarborGlassTarget:", "enum HarborAppearance:"))


def isolated_keys(swift):
    declarations = dict(re.findall(r"^    static let (\w+) = (Key<.+?\(.+\))\s*$",
                                   CONSTANTS, re.M))
    for name in ["notchHeightMode", "nonNotchHeightMode"]:
        block = section(CONSTANTS, f"    static let {name} = ", "\n    )") + ")"
        declarations[name] = " ".join(block.split(" = ", 1)[1].split())
    declarations["mediaController"] = declarations["mediaController"].replace(
        "default: defaultMediaController", "default: .nowPlaying")
    keys = sorted(set(re.findall(r"\.(\w+)", swift)).intersection(declarations))
    assert keys
    lines = [f"    static let {k} = {declarations[k][:-1]}, suite: testSuite)" for k in keys]
    return "extension Defaults.Keys {\n" + "\n".join(lines) + "\n}\n"


def appearance():
    optics = section(SETTINGS, "    private func activePreset(", "    private func edgeSymbol(")
    props = section(SETTINGS.split("struct Appearance: View {", 1)[1], "    @Default(.notchGlassPreset) private var glassPreset",
                    "    @Default(.desktopRefractionEnabled) private var desktopRefractionEnabled")
    bindings = "\n".join(x for x in props.splitlines()
                         if "@Default(" in x and re.search(r"\b" + x.split()[-1] + r"\b", optics))
    lyrics = section((APP / "components/Notch/NotchHomeView.swift").read_text(),
                     "struct DesktopLyricsGlassSurface:", "private struct DesktopLyricsView:")
    for prop in ["Frost", "Readability", "EdgeHighlight", "Transparency", "Borderless"]:
        assert f"active{prop}Binding(for: glassTarget)" in SETTINGS, prop
        assert f"@Default(.lyricsGlass{prop})" in lyrics, prop
    assert "HarborGlassTarget.separateLyricsOpticsIfNeeded()" in (APP / "boringNotchApp.swift").read_text()
    return (APP / "extensions/Color+AccentColor.swift").read_text() + r"""
@MainActor struct AppearanceProbe: View {
    @HarborAccent private var accent
    static var rendered: Color?
    static var installed: Self?
    var body: some View {
        Self.installed = self
        Self.rendered = accent
        return Text("Probe").foregroundStyle(accent)
    }
""" + bindings + "\n" + optics + r"""
    func exercise() {
        typealias Target = HarborGlassTarget
        precondition(Target.active("floatingDock", mode: .notch) == .notch)
        precondition(Target.active("notch", mode: .floatingDock) == .floatingDock)
        precondition(Target.active("desktopLyrics", mode: .floatingDock) == .desktopLyrics)
        precondition(Target.floatingDock.pickerTarget == .notch)
        Defaults[.desktopRefractionEnabled] = true
        activeTransparencyBinding(for: .floatingDock).wrappedValue = 0.38
        precondition(Defaults[.siriGlassTransparency] == 0.38 && Defaults[.dockGlassTransparency] == 0.38)
        activeFrostBinding(for: .notch).wrappedValue = 0.48
        activeReadabilityBinding(for: .floatingDock).wrappedValue = 0.63
        activeEdgeHighlightBinding(for: .notch).wrappedValue = 0.72
        Target.separateLyricsOpticsIfNeeded()
        precondition(Defaults[.lyricsGlassFrost] == 0.48 && Defaults[.lyricsGlassReadability] == 0.63)
        precondition(Defaults[.lyricsGlassEdgeHighlight] == 0.72)
        activeBorderlessBinding(for: .desktopLyrics).wrappedValue = true
        activeFrostBinding(for: .desktopLyrics).wrappedValue = 0.84
        activeReadabilityBinding(for: .desktopLyrics).wrappedValue = 0.30
        activeEdgeHighlightBinding(for: .desktopLyrics).wrappedValue = 0.12
        activeTransparencyBinding(for: .desktopLyrics).wrappedValue = 0.44
        precondition(Defaults[.lyricsGlassBorderless] && !Defaults[.notchGlassBorderless])
        precondition(Defaults[.liquidGlassFrost] == 0.48 && Defaults[.liquidGlassReadability] == 0.63)
        precondition(Defaults[.notchEdgeHighlight] == 0.72 && Defaults[.siriGlassTransparency] == 0.38)
        applyGlassPreset(.pureBlack, to: .notch)
        precondition(activePreset(for: .floatingDock) == .pureBlack && Defaults[.dockGlassBorderless])
        applyGlassPreset(.clearFlow, to: .floatingDock)
        precondition(!Defaults[.notchGlassBorderless] && !Defaults[.dockGlassBorderless])
        restoreGlassDefaults(for: .notch)
        Target.separateLyricsOpticsIfNeeded()
        precondition(Defaults[.lyricsGlassFrost] == 0.84 && Defaults[.lyricsGlassReadability] == 0.30)
        precondition(Defaults[.lyricsGlassTransparency] == 0.44 && Defaults[.lyricsGlassEdgeHighlight] == 0.12)
        applyGlassPreset(.siriFade, to: .floatingDock)
        restoreGlassDefaults(for: .desktopLyrics)
        precondition(activePreset(for: .notch) == .siriFade && Defaults[.notchEdgeHighlight] == 0.72)
        precondition(Defaults[.lyricsGlassEdgeHighlight] == 0.85 && Defaults[.lyricsGlassFrost] == 0.24)
        precondition(Defaults[.desktopRefractionEnabled])
        print("PASS mounted SwiftUI glass controls, migration, isolation, reset, capture preference")
    }
}
"""


def live_preferences():
    app = (APP / "boringNotchApp.swift").read_text()
    mode = section((APP / "enums/generic.swift").read_text(), "enum WindowHeightMode:", "enum SliderColorEnum:")
    media = section(CONSTANTS, "enum MediaControllerType:", "// Sneak peek styles")
    geometry = section(app, "    private func observeNotchGeometry()", "    private func cleanupDragDetectors()")
    observer = section(MUSIC, "    private func observeMediaPreference()", "        controllerCancellables.removeAll()")
    assert "mediaControllerChanged" not in SETTINGS
    assert "enableGestures = true" not in SETTINGS and ".disabled(!openNotchOnHover)" not in SETTINGS
    return mode + media + r"""
extension Notification.Name { static let notchHeightChanged = Notification.Name("TestGeometry") }
@MainActor final class PreferenceProbe {
    private var displayPreferences = Set<AnyCancellable>()
    private var cancellables = Set<AnyCancellable>()
    var configuredMediaSource: MediaControllerType?
    var applyNewMediaSource = false
    var pinnedSourceID: String? = "old"
    var resolutions = 0
    var sizes = [CGFloat]()
    var isFloatingDockMode = false
    func adjustWindowPosition() { sizes.append(Defaults[.notchHeight]) }
""" + geometry + observer + r"""
        resolutions += 1
    }
    func exercise() {
        observeNotchGeometry()
        observeMediaPreference()
        precondition(configuredMediaSource == .nowPlaying && resolutions == 1)
        Defaults[.mediaController] = .spotify
        spin { configuredMediaSource == .spotify && pinnedSourceID == nil && applyNewMediaSource }
        Defaults[.mediaController] = .spotify
        settle()
        precondition(resolutions == 2 && sizes.isEmpty)
        Defaults[.mediaController] = .appleMusic
        spin { resolutions == 3 }
        Defaults[.notchHeightMode] = .custom
        for value in 15...45 { Defaults[.notchHeight] = CGFloat(value) }
        spin { sizes.last == 45 }
        precondition(sizes.count < 31)
        func check(_ update: () -> Void) {
            let prior = sizes.count
            update()
            spin { sizes.count > prior }
        }
        check { Defaults[.nonNotchHeightMode] = .custom }
        check { Defaults[.nonNotchHeight] = 27 }
        check { Defaults[.largerPanel] = true }
        check { Defaults[.musicPageExtraHeight] = 40 }
        settle()
        isFloatingDockMode = true
        let count = sizes.count
        Defaults[.notchHeight] = 25
        settle()
        precondition(sizes.count == count)
        print("PASS source rebind, same-value suppression, geometry coalescing, both displays and dock isolation")
    }
}
"""


def playback_and_calendar():
    observer = section(MUSIC, "        Defaults.publisher(.waitInterval", "\n\n")
    needs = section(MUSIC, "    private var needsLyrics:", "\n")
    idle = section(MUSIC, "    private func updateIdleState(state:", "    private var workItem:")
    event_filter = section(CALENDAR, "    static func filteredEvents(", "    private func scrollToRelevantEvent")
    return r"""
enum HarborMotion { static let smooth = 1 }
func harborAnimate(_ speed: Int, _ closure: () -> Void) { closure() }

@MainActor final class MusicProbe {
    var isPlaying = false, isPlayerIdle = true, isMusicWingVisible = false, isDesktopLyricsVisible = false
    var pausedAt: ContinuousClock.Instant?
    var debounceIdleTask: Task<Void, Never>?
    var cancellables = Set<AnyCancellable>()
    init() {
""" + observer + "\n    }\n" + needs + "\n" + idle + r"""
    func exercise() {
        precondition(Defaults[.enableLyrics] && needsLyrics)
        Defaults[.enableLyrics] = false
        precondition(!needsLyrics)
        isDesktopLyricsVisible = true
        precondition(needsLyrics && !Defaults[.enableLyrics])
        isDesktopLyricsVisible = false
        precondition(!needsLyrics)
        updateIdleState(state: true)
        updateIdleState(state: false)
        precondition(!isPlayerIdle && isMusicWingVisible)
        pausedAt = .now.advanced(by: .seconds(-10))
        Defaults[.waitInterval] = 5
        spin { self.isPlayerIdle }
        precondition(!isMusicWingVisible && pausedAt == nil)
        updateIdleState(state: true)
        updateIdleState(state: false)
        let original = pausedAt
        let oldTask = debounceIdleTask
        Defaults[.waitInterval] = 20
        spin { oldTask?.isCancelled == true }
        precondition(original == pausedAt && !isPlayerIdle)
        isPlaying = true
        updateIdleState(state: true)
        Defaults[.waitInterval] = 0
        settle()
        precondition(!isPlayerIdle && debounceIdleTask == nil)
        isPlaying = false
        updateIdleState(state: false)
        precondition(isPlayerIdle)
        print("PASS lyrics independently available, live pause timeout adjustment and cancellation")
    }
}
struct EventModel {
    enum Kind { case event, reminder(Bool) }
    let type: Kind
    let isAllDay: Bool
}
enum CalendarProbe {
""" + event_filter + r"""
    static func exercise() {
        let events = [EventModel(type:.event, isAllDay:true), EventModel(type:.event, isAllDay:false),
                      EventModel(type:.reminder(true), isAllDay:false), EventModel(type:.reminder(false), isAllDay:false)]
        for hide in [false, true] {
            for done in [false, true] {
                let result = filteredEvents(events: events, hideAllDay:hide, hideCompleted:done)
                precondition(result.count == 4 - (hide ? 1 : 0) - (done ? 1 : 0))
                precondition(!hide || !result.contains(where: \.isAllDay))
                if done { for event in result { if case .reminder(true) = event.type { fatalError() } } }
            }
        }
        print("PASS calendar and reminder filters")
    }
}
"""



def shelf():
    bookmarks = (SHELF / "Models/Bookmark.swift").read_text()
    item = (SHELF / "Models/ShelfItem.swift").read_text()
    model = (SHELF / "ViewModels/ShelfStateViewModel.swift").read_text()
    bridge = (SHELF / "Services/ClipboardShelfBridge.swift").read_text()
    assert "NSPasteboard.general" in bridge
    identity = section(item, "extension ShelfItem {\n    var identityKey", "// MARK: - Private helpers")
    return (section(bookmarks, "struct Bookmark:", "    static func update(") + "\n}\n"
            + section(item, "enum ShelfItemKind:", "    var displayName:") + r"""
    var displayName: String { "Fixture" }
    func cleanupStoredData() { fatalError("expiry must not delete data") }
}
@MainActor final class ShelfPersistenceService {
    static let shared = ShelfPersistenceService()
    var writes = 0
    func load() -> [ShelfItem] { [] }
    func save(_ items: [ShelfItem]) { writes += 1 }
}
@MainActor final class ClipboardHistoryStore {
    static let shared = ClipboardHistoryStore()
    @Published var isPaused = false
}
@MainActor let testBoard = NSPasteboard(name: NSPasteboard.Name(suiteID))
""" + identity + section(model, "struct ShelfDepositEvent:", "    func remove(_ item:") + "\n}\n"
            + bridge.replace("NSPasteboard.general", "testBoard") + r"""
extension ClipboardShelfBridge {
    func exercise() throws {
        let shelf = ShelfStateViewModel.shared
        let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("example.txt")
        try Data("fixture".utf8).write(to: file)
        defer { stop(); testBoard.releaseGlobally() }
        func copy() {
            testBoard.clearContents()
            precondition(testBoard.writeObjects([file as NSURL]))
        }
        let old = Date().addingTimeInterval(-90)
        let stale = Date().addingTimeInterval(-602)
        func staged(_ text: String, at stamp: Date) -> ShelfItem {
            ShelfItem(kind: .text(string: text), stagedAt: stamp)
        }
        shelf.add([staged("old", at: stale), staged("recent", at: old)], announceDeposit: false)
        Defaults[.clipboardShelfEnabled] = false
        start()
        start()
        spin { shelf.items.count == 1 }
        precondition(expiryTimer != nil && pollTimer == nil)
        copy()
        Defaults[.clipboardShelfEnabled] = true
        spin { self.pollTimer != nil }
        poll()
        precondition(bookmarkTask == nil && !shelf.hasFileItems)
        ClipboardHistoryStore.shared.isPaused = true
        spin { self.pollTimer == nil }
        copy()
        ClipboardHistoryStore.shared.isPaused = false
        spin { self.pollTimer != nil }
        poll()
        precondition(bookmarkTask == nil)
        copy()
        poll()
        spin { shelf.hasFileItems }
        precondition(shelf.stagedItems.count == 2 && shelf.lastDepositEvent == nil)
        let fileRecord = shelf.stagedItems.first { if case .file = $0.kind { return true }; return false }!
        let promoted = ShelfItem(kind: fileRecord.kind)
        shelf.add([promoted])
        precondition(shelf.lastDepositEvent?.alreadyPresentOnly == true)
        precondition(shelf.stagedItems.count == 1)
        shelf.add([fileRecord], announceDeposit: false)
        precondition(shelf.stagedItems.count == 1 && shelf.items.count == 2)
        let fresh = Date()
        shelf.add([staged("recent", at: fresh), staged("early", at: old), staged("early2", at: old)])
        settle()
        let before = ShelfPersistenceService.shared.writes
        Defaults[.clipboardShelfLifetimeMinutes] = 1
        spin { shelf.items.count == 2 }
        precondition(ShelfPersistenceService.shared.writes == before + 1)
        precondition(shelf.stagedItems.first?.stagedAt == fresh && shelf.hasFileItems)
        Defaults[.boringShelf] = false
        spin { self.pollTimer == nil }
        Defaults[.boringShelf] = true
        spin { self.pollTimer != nil }
        copy()
        poll()
        stop()
        let writes = ShelfPersistenceService.shared.writes
        settle()
        precondition(pollTimer == nil && expiryTimer == nil && bookmarkTask == nil)
        precondition(ShelfPersistenceService.shared.writes == writes)
        precondition(FileManager.default.fileExists(atPath: file.path))
        print("PASS private pasteboard staging, privacy pause, startup expiry, lifetime change, duplicates and stop")
    }
}
""")


PREAMBLE = r"""
import SwiftUI
import Combine
import AppKit
import Defaults

let suiteID = "test.notchharbor.settings." + UUID().uuidString
let testSuite = UserDefaults(suiteName: suiteID)!
@MainActor func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06)) }
@MainActor func spin(_ condition: () -> Bool, line: UInt = #line) {
    let timeout = Date(timeIntervalSinceNow: 3)
    while !condition() && Date() < timeout { settle() }
    precondition(condition(), "timeout at test line \(line)")
}
"""
ENTRY = r"""
@main struct Test {
    @MainActor static func main() throws {
        defer { testSuite.removePersistentDomain(forName: suiteID) }
        let login = ["probe", "--background-login"]
        precondition(!HarborLoginItem.usesManagedLogin(preferences: testSuite))
        precondition(HarborLoginItem.acceptsLaunch(arguments: login, preferences: testSuite))
        precondition(HarborLoginItem.usesManagedLogin(preferences: testSuite))
        testSuite.set(false, forKey: HarborLoginItem.managedKey)
        precondition(!HarborLoginItem.acceptsLaunch(arguments: login, preferences: testSuite))
        precondition(HarborLoginItem.acceptsLaunch(arguments: ["probe"], preferences: testSuite))
        testSuite.set(true, forKey: HarborLoginItem.managedKey)
        precondition(HarborLoginItem.acceptsLaunch(arguments: login, preferences: testSuite))
        print("PASS login source detection, disabled login, manual open and re-enable")
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AppearanceProbe())
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 44),
                            styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host  // Mount SwiftUI without ordering a window on screen.
        defer { panel.contentView = nil }
        _ = host.fittingSize
        settle()  // Defaults starts its async observation on the main actor.
        spin { AppearanceProbe.installed != nil }
        withExtendedLifetime(host) { AppearanceProbe.installed!.exercise() }
        let sample = NSColor(srgbRed: 0.15, green: 0.5, blue: 0.9, alpha: 1)
        let data = try NSKeyedArchiver.archivedData(withRootObject: sample, requiringSecureCoding: true)
        Defaults[.customAccentColorData] = data
        Defaults[.useCustomAccentColor] = true
        let restored = HarborAccent.decode(data)!
        precondition(abs(restored.redComponent - sample.redComponent) < 0.001)
        spin { host.layoutSubtreeIfNeeded(); _ = host.fittingSize; return AppearanceProbe.rendered == Color(nsColor: restored) }
        precondition(HarborAccent.decode(data) === HarborAccent.decode(data))
        Defaults[.useCustomAccentColor] = false
        spin { host.layoutSubtreeIfNeeded(); _ = host.fittingSize; return AppearanceProbe.rendered == .accentColor }
        print("PASS live custom accent, cached decode and system restore")
        PreferenceProbe().exercise()
        MusicProbe().exercise()
        CalendarProbe.exercise()
        try ClipboardShelfBridge.shared.exercise()
    }
}
"""


def calendar_schedule():
    """Exercise the actual manager with fake sources. Never open the system event store."""
    manager = (APP / "managers/CalendarManager.swift").read_text()
    manager = manager.replace("UserDefaults.standard", "testSuite").replace(
        "EKEventStore.authorizationStatus(for:", "CalendarService.status(for:")
    types = section(CONSTANTS, "enum CalendarSelectionState:", "enum HideNotchOption:")
    models = section((APP / "models/EventModel.swift").read_text(), "struct EventModel:", "enum EventStatus:")
    models += "\nstruct Participant: Hashable {}\nenum Priority: Equatable { case low }\n"
    models += (APP / "models/CalendarModel.swift").read_text()
    code = types + models + r"""
@MainActor final class UnifiedActivities {
    static let shared = UnifiedActivities()
    var active = Set<String>()
    var notifications:[String] = []
    func retainCalendarAlerts(_ ids: Set<String>) { active.formIntersection(ids) }
    func showCalendarAlert(id: String, title: String,date: Date) { notifications.append(title); active.insert("agenda:"+id) }
}
@MainActor final class CalendarService {
    static let eventsCalendar = CalendarModel(id:"e",account:"a",title:"events",color:.blue,isSubscribed:false,isReminder:false)
    static let reminders = CalendarModel(id:"r",account:"a",title:"reminders",color:.red,isSubscribed:false,isReminder:true)
    static var fixtures:[EventModel] = []
    static var calls:[Range<Date>] = []
    static func status(for:EKEntityType)->EKAuthorizationStatus { .fullAccess }
    func requestAccess(to:EKEntityType) async throws -> Bool { fatalError("must not request") }
    func calendars() async -> [CalendarModel] { [Self.eventsCalendar,Self.reminders] }
    func events(from start: Date,to end: Date, calendars ids:[String]) async ->[EventModel] {
        Self.calls.append(start..<end)
        return Self.fixtures.filter { ids.contains($0.calendar.id) && AgendaDateRange.intersects(start:$0.start,end:$0.end,window:start..<end) }
    }
    func refreshSources(force:Bool=false) {}
    func setReminderCompleted(reminderID:String,completed:Bool) async {}
}
""" + manager + r"""
@main struct VerifyCalendar {
    @MainActor static func main() {
        defer { testSuite.removePersistentDomain(forName:suiteID) }
        let base = Date().addingTimeInterval(-8)
        func event(_ id:String,_ lead:Double,_ type:EventType = .event(.accepted), allDay:Bool=false)->EventModel {
            let time=base.addingTimeInterval(lead)
            let reminder: Bool = { if case .reminder = type { return true }; return false }()
            return EventModel(id:id,start:time,end:time.addingTimeInterval(reminder ? 0 : 3600),
                title:id, location:nil,notes:nil,url:nil,isAllDay:allDay,type:type,
                calendar:reminder ? CalendarService.reminders : CalendarService.eventsCalendar,participants:[],timeZone:nil,hasRecurrenceRules:false,priority:nil)
        }
        let now = Calendar.current.startOfDay(for: Date())
        Defaults[.notchCalendarAlerts] = false
        Defaults[.notchCalendarAlertLeadMinutes] = [10,10,1440,30]
        let dayOffset=Calendar.current.date(byAdding:.day,value:1,to:base)!.timeIntervalSince(base)
        let ten = event("ten",600)
        CalendarService.fixtures = [
           ten,ten,event("half",1800),event("day",dayOffset), event("pending",0,.reminder(completed:false)),
           event("no",0,.reminder(completed:true)), event("declined",600,.event(.declined)),
           event("all-day",600,allDay:true), event("not-due",900), event("old",470)]
        let manager = CalendarManager.shared
        let hub = UnifiedActivities.shared
        spin { !manager.events.isEmpty }
        precondition(CalendarService.calls.count==1)
        precondition(manager.events.filter{$0.id=="ten"}.count==1)
        precondition(hub.notifications.isEmpty)
        Defaults[.notchCalendarAlerts] = true
        spin { hub.notifications.count == 4 }
        precondition(Set(hub.notifications) == ["ten","half","day","pending"])
        precondition(hub.active.count == 4 && manager.deliveredAgendaEvents.count == 4)
        precondition(CalendarService.calls.count==2)
        Task { await manager.updateCurrentDate(now.addingTimeInterval(86400*30)) }
        spin { manager.events.isEmpty }
        precondition(CalendarService.calls.count == 4 && hub.active.count==4)
        precondition(!CalendarService.calls.contains { $0.upperBound.timeIntervalSince($0.lowerBound) > 86400*4 })
        Defaults[.notchCalendarAlertLeadMinutes] = []
        spin { hub.active.count == 1 }
        precondition(manager.deliveredAgendaEvents.values.first?.id == "pending")
        Defaults[.notchCalendarAlerts] = false
        spin { hub.active.isEmpty }
        Defaults[.notchCalendarAlertLeadMinutes] = [10]
        Defaults[.notchCalendarAlerts] = true
        settle()
        precondition(hub.notifications.count == 4 && hub.active.isEmpty)
        // Test a far-away date, then change the source selection while still there.
        CalendarService.fixtures = [event("today",now.addingTimeInterval(3600*12).timeIntervalSince(base),allDay:true)]
        var done = false
        Task { await manager.reloadCalendarAndReminderLists(); done = true }
        spin { done }
        precondition(manager.todaySummaryEvents.count == 1 && manager.events.isEmpty)
        done = false
        Task { await manager.setCalendarSelected(CalendarService.eventsCalendar, isSelected:false); done = true }
        spin { done }
        precondition(manager.todaySummaryEvents.isEmpty && manager.selectedEventCalendarCount == 0)
        done = false
        Task { await manager.setCalendarSelected(CalendarService.eventsCalendar, isSelected:true); done = true }
        spin { done }
        precondition(manager.todaySummaryEvents.count == 1)
        // A removed, stale ID must not silently turn an explicit subset into "all".
        Defaults[.calendarSelectionState] = .selected(["removed"])
        done = false
        Task { await manager.setCalendarSelected(CalendarService.eventsCalendar,isSelected:true); done = true }
        spin { done }
        precondition(!manager.getCalendarSelected(CalendarService.reminders))
        let n = CalendarService.calls.count
        for _ in 0..<15 { NotificationCenter.default.post(name:.EKEventStoreChanged, object:nil) }
        spin { CalendarService.calls.count > n }
        settle()
        precondition(CalendarService.calls.count == n+2)
        precondition(hub.notifications.count==4)
        let tomorrow = Calendar.current.date(byAdding:.day,value:1,to:now)!
        done = false
        Task { await manager.updateCurrentDate(tomorrow); done = true }
        spin { done }
        let beforeReload = CalendarService.calls.count
        var published = 0
        let token = manager.objectWillChange.sink { published += 1 }
        done = false
        Task { await manager.reloadCalendarAndReminderLists(); done = true }
        spin { done }
        precondition(CalendarService.calls.count == beforeReload + 1)
        withExtendedLifetime(token) { precondition(published == 0, "unchanged refresh invalidated the panel") }
        print("PASS live scheduler with fixture store, 3 leads, reminders, source changes, remote date, no redundant invalidations")
    }
}
"""
    assert "UserDefaults.standard" not in code and "EKEventStore.authorizationStatus" not in code
    return PREAMBLE + isolated_keys(code) + code


def menu_settings():
    """Exercise the real status-item subscriptions with in-memory metric sources."""
    app = (APP / "boringNotchApp.swift").read_text()
    scope = section(app,'        Defaults.publisher(keys: [','        if UserDefaults.standard.string(forKey: HarborMenuMetric.key)')
    scope = scope.replace('.key),','.key, suite: testSuite),').replace('enabledKey),','enabledKey, suite: testSuite),').replace('showsNameKey)','showsNameKey, suite: testSuite)')
    logic = section(app,'    private func releaseUnusedSources(keeping mode:', '    @objc private func toggle()').replace('UserDefaults.standard','testSuite')
    code = PREAMBLE + r"""
@MainActor final class MockStatus {
    var button: MockStatus? { self }
    var count = 0
    var metric = ""
    func receive(_ name: String) { count += 1; metric = name }
}
@MainActor enum HarborMenuMetric: String {
    static let key = "harborMenuMetric"
    case quota, cpu, wave
    static func applyCPU(to button: MockStatus, load: Double?) { button.receive("cpu") }
    static func applyWave(to button: MockStatus, metric: HarborWaveMetric, points:[HarborWavePoint], reading: String) {
        button.receive(metric.rawValue)
    }
}
struct HarborWavePoint { var value: Double; var load: Double { value } }
enum HarborWaveMetric: String {
    static let key = "harborMenuWaveMetric"
    case cpu, gpu, temperature
    func text(_ n:Double?,totalMemory:Int) -> String { "\(n ?? 0)" }
}
@MainActor final class HarborWaveHistory: ObservableObject {
    static let shared = HarborWaveHistory()
    var latest: (memoryTotal:Int, cpu:Int)?
    @Published var series: [HarborWaveMetric:[HarborWavePoint]] = [:]
    var active = 0
    func activate() { active += 1 }
    func deactivate() { active -= 1 }
}
@MainActor final class MenuCPUMonitor: ObservableObject {
    static let shared = MenuCPUMonitor()
    @Published var points:[HarborWavePoint] = []
    var running = false
    func start() { running = true }
    func stop() { running = false }
}
@MainActor final class UnifiedActivities: ObservableObject {
    static let shared = UnifiedActivities()
    @Published var activities:[String] = []
    @Published var agentUsage:[Int] = []
    @Published var autoQuotaProviderID: String? = nil
    var effectiveAutoQuotaSource: String? { autoQuotaProviderID ?? activities.first }
}
enum AgentUsageSelection {
    static let key="agentUsageMenuProvider"
    static func resolve(_ a: [Int], preferred: String, active: String?, apiEnabled: Bool, today:Int?) -> String {
        preferred.isEmpty ? (active ?? "auto") : preferred
    }
}
enum AgentSuggestionAPI { static let enabledKey="agentSuggestionAPIEnabled" }
@MainActor enum AgentUsageStatusLabel {
    static let showsNameKey="agentUsageShowName"
    static func apply(to button:MockStatus,selection:String) { button.receive(selection) }
}
@MainActor final class AgentAPIUsageLedger: ObservableObject {
    static let shared=AgentAPIUsageLedger()
    @Published var today:Int? = nil
}
@MainActor final class Menu {
    var statusItem: MockStatus? = MockStatus()
    var cpuObservation: AnyCancellable?
    var waveObservation: AnyCancellable?
    var quotaObservation: AnyCancellable?
    var observers = Set<AnyCancellable>()
    init() {
""" + scope + "\n        updateLabel()\n    }\n" + logic + r"""
    func tearDown() { releaseUnusedSources(keeping:nil) }
}
@main struct Verify {
    @MainActor static func main() {
        defer { testSuite.removePersistentDomain(forName: suiteID) }
        let probe = Menu(), button=probe.statusItem!
        let wave=HarborWaveHistory.shared, cpu=MenuCPUMonitor.shared
        let hub=UnifiedActivities.shared
        settle()
        precondition(button.metric=="auto")
        let count=button.count
        for i in 0..<300 { testSuite.set(Double(i)/300,forKey:"unrelated") }
        settle()
        precondition(count == button.count)
        hub.activities=["codex"]
        spin { button.metric=="codex" }
        testSuite.set("gemini",forKey:AgentUsageSelection.key)
        spin { button.metric=="gemini" }
        testSuite.set("gpu",forKey:HarborWaveMetric.key)
        for _ in 0..<5 {
            testSuite.set("wave",forKey:HarborMenuMetric.key)
            spin { wave.active == 1 && !cpu.running && button.metric=="gpu" && probe.quotaObservation==nil }
            testSuite.set("cpu",forKey:HarborMenuMetric.key)
            spin { wave.active == 0 && cpu.running && button.metric=="cpu" && probe.waveObservation==nil }
            settle()
            let calls=button.count
            hub.activities = ["other"]
            wave.series = [.gpu:[]]
            settle()
            precondition(button.count == calls)
            testSuite.set("quota",forKey:HarborMenuMetric.key)
            spin { !cpu.running && button.metric=="gemini" && probe.quotaObservation != nil }
        }
        probe.tearDown()
        precondition(wave.active == 0 && !cpu.running && probe.quotaObservation==nil)
        print("PASS menu mode and raw preference changes, 5 repeated wave/CPU/quota cycles, 300 unrelated writes / 0 redraws")
    }
}
"""
    assert "UserDefaults.standard" not in code
    return code


def surface_controls():
    """Exercise the actual preference consumers in an offscreen SwiftUI host and NSPanel."""
    app = (APP / "boringNotchApp.swift").read_text()
    content = (APP / "ContentView.swift").read_text()
    header = (APP / "components/Notch/BoringHeader.swift").read_text()
    home = (APP / "components/Notch/NotchHomeView.swift").read_text()

    def binding(src, key):
        return next(line for line in src.splitlines() if f"@Default(.{key})" in line) + "\n"

    body = (section(CONSTANTS, "enum NotchGlassPreset:", "extension Defaults.Keys {")
            + section(header, "enum HarborToolItem: Hashable {", "\n}") + "\n}\n"
            + section(content, "enum NotchPanelMotion {", "struct NotchPageContent:")
            + r"""
enum HarborMotion { static let snappy = Animation.linear(duration: 0.1) }
enum NotchOpticalSupport { static let isAvailable = true }
struct MusicManager { static let shared = MusicManager(); var bundleIdentifier: String? }
struct Activities { var connectedAirPods: Bool? }
enum Phase { case open, closed }
struct VM { var notchState = Phase.open }
extension NotchPanelMotion {
    static var pair: [Double] { [openResponse, closeResponse] }
}
@MainActor struct SurfaceProbe: View {
    static var rendered: SurfaceProbe?
    let vm = VM()
    let activities = Activities()
    let isHovering = false
    let usesSharedGlassShell = false
    var desktop = false
    var desktopWordPop = false
    var desktopLineCount = 2
    var body: some View {
        Self.rendered = self
        return Text("\(lineCount) \(toolsBarItems(batteryInMenu:false).count) \(shellShadowOpacity)")
    }
""" + binding(content,"enableShadow") + binding(header,"settingsIconInNotch") + binding(header,"showBatteryIndicator")
            + binding(home,"lyricLineCount") + next(l for l in home.splitlines() if "private var lineCount: Int { desktop ?" in l)
            + "\n" + section(header, "    private func toolsBarItems(", "\n    }") + "\n    }\n"
            + section(content,"    private var shellShadowOpacity:", "\n    }") + "\n    }\n"
            + section(app, "    private func applyPanelAppearance(", "    private func isInsidePanel(")
            + r"""
    func matches(_ expected: [HarborToolItem], _ lines: Int, _ shadow: Double) -> Bool {
        toolsBarItems(batteryInMenu:false) == expected && lineCount == lines && shellShadowOpacity == shadow
    }
    func verifyDesktop() {
        var copy = self
        copy.desktop = true
        precondition(copy.lineCount == 2)
        copy.desktopWordPop = true
        precondition(copy.lineCount == 1)
    }
    func verifyAppearance() {
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:24,height:24), styleMask:[.borderless],backing:.buffered,defer:true)
        defer { panel.orderOut(nil) }
        for value in [HarborAppearance.dark,.light,.system,.light,.dark,.system] {
            Defaults[.appAppearance] = value
            applyPanelAppearance(to:panel)
            precondition(!panel.isVisible)
            switch value {
            case .dark: precondition(panel.appearance?.name == .darkAqua && value.colorScheme == .dark)
            case .light: precondition(panel.appearance?.name == .aqua && value.colorScheme == .light)
            case .system: precondition(panel.appearance == nil && value.colorScheme == nil)
            }
        }
        print("PASS 6 appearance changes on actual hidden NSPanel, automatic restored")
    }
}
@main struct Test {
    @MainActor static func main() {
        defer { testSuite.removePersistentDomain(forName: suiteID) }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SurfaceProbe())
        func check(_ tools:[HarborToolItem], _ lines:Int, _ shadow:Double) {
            spin {
                host.layoutSubtreeIfNeeded()
                _ = host.fittingSize
                return SurfaceProbe.rendered?.matches(tools,lines,shadow) == true
            }
        }
        _ = host.fittingSize
        settle()
        check([.battery,.settings],2,0.18)
        Defaults[.showBatteryIndicator] = false
        check([.settings],2,0.18)
        Defaults[.settingsIconInNotch] = false
        Defaults[.lyricLineCount] = 1
        Defaults[.enableShadow] = false
        check([],1,0)
        SurfaceProbe.rendered!.verifyDesktop()
        Defaults[.showBatteryIndicator] = true
        Defaults[.enableShadow] = true
        check([.battery],1,0.18)
        Defaults[.lyricLineCount] = 2
        Defaults[.settingsIconInNotch] = true
        check([.battery,.settings],2,0.18)
        print("PASS actual toolbar selection, shadow visibility, island lyric count and desktop independence")
        SurfaceProbe.rendered!.verifyAppearance()
        let reduced = NotchPanelMotion.spring(reduceMotion:true)
        let initial = NotchPanelMotion.presentation()
        let close = NotchPanelMotion.close()
        for (o,c,a,b) in [(0.18,0.16,0.18,0.16),(0.7,0.62,0.7,0.62),(1,1,0.75,0.75),(-2,-3,0.18,0.16)] {
            Defaults[.notchOpenSpeed] = o
            Defaults[.notchCloseSpeed] = c
            precondition(NotchPanelMotion.pair == [a,b])
            precondition(NotchPanelMotion.spring(reduceMotion:true) == reduced)
            precondition(NotchPanelMotion.presentation() != initial && NotchPanelMotion.close() != close)
        }
        print("PASS open/close response ranges, spring changes and reduce motion fallback")
    }
}
""")
    return PREAMBLE + isolated_keys(body) + body


def gesture_controls():
    """Actual handlers with in-memory events. No NSEvent is posted or synthesized on the desktop."""
    content = (APP / "ContentView.swift").read_text()
    gesture = (APP / "extensions/PanGesture.swift").read_text()
    model = (APP / "models/BoringViewModel.swift").read_text()
    shelf_item = (SHELF / "Views/ShelfItemView.swift").read_text()
    # Only the event and pointer sources, screen geometry, and the visible actions are fixtures.
    monitor = section(gesture, "    @MainActor final class Coordinator:", "        func installMonitor(")
    monitor += section(gesture, "        private func cancelGesture()", "\n}\n\n/// Install inside")
    monitor = monitor.replace("private func handleScroll(_ event: NSEvent)", "func handleScroll(_ event: Scroll)")
    hover = section(content, "    private func handleHover(_ hovering:", "    // MARK: - Gesture Handling")
    gates = section(content, "    private var canStartOpenGesture:", "    /// Everything that follows")
    drag = section(content, "    private func trackFinger(", "    /// A sideways swipe")
    assert ".id(requiresEligibleStart)" in gesture
    assert "isEnabled: { canStartCloseGesture }" in content
    assert section(content, "    private var lateralCloseDrag:", "    private func handleUpGesture(").count("guard canStartCloseGesture") == 2
    assert "if phase == .cancelled || !closeGesturesAllowed" in content
    handlers = (hover + gates + drag).replace("NSEvent.pressedMouseButtons", "mouseButtons")
    handlers = handlers.replace("NSEvent.mouseLocation.y", "mouseY")
    assert "NSEvent.mouse" not in handlers
    mask = section(shelf_item, "        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor", "\n        }")
    ended = section(shelf_item, "        func draggingSession(_ session: NSDraggingSession, endedAt", "\n        }")
    assert mask.count("session:") == 1 and ended.count("session:") == 1
    body = (section(gesture, "enum PanDirection {", "extension View")
            + section(gesture, "struct NotchScrollOwnership {", "private struct ScrollMonitor:")
            + section(CONSTANTS, "enum CollapsedShellStyle:", "enum HarborGlassTarget:")
            + r"""
struct Scroll {
    var phase: NSEvent.Phase
    var scrollingDeltaY: CGFloat
    var scrollingDeltaX: CGFloat = 0
    var hasPreciseScrollingDeltas = true
    var momentumPhase: NSEvent.Phase = []
}
""" + monitor + r"""
enum Phase { case open, closed }
struct Replay { var id = 1 }
enum SystemIslandHoverGeometry { static let agentWingWidth: CGFloat = 40 }
@MainActor final class Interactions {
    var vm: Interactions { self }
    var hoverTask: Task<Void,Never>?
    var isHovering = false, haptics = false, awaitingPointerEntryAfterDeepLink = false
    var pointerWithinHoverArea = true, systemIslandPresentationActive = false, compactAlertPresented = false
    var hideOnClosed = false, nativeIslandOwnsClosedShell = false
    var showsRunningAgent = false, runningAgentVisible = false, usesSystemIslandTrigger = false
    struct Wings { var frame = CGRect.null }
    var runningAgentWings = Wings()
    var cornerRadiusInsets = (opened: NSEdgeInsets(top:16,left:0,bottom:0,right:0),
                              closed: NSEdgeInsets(top:6,left:0,bottom:0,right:0))
    var completionHoverResumeAt = Date.distantPast
    var completionHoverReplay: Replay?
    var notchState = Phase.closed
    var autoCloseHitWidth: CGFloat = 220, expandedHeaderHeight: CGFloat = 32, gestureProgress: CGFloat = 0
    var screenUUID = "fixture"
    var mouseY: CGFloat = 890
    var mouseButtons = 0
    var gesturesEnabled: Bool { Defaults[.enableGestures] }
    var closeGestureEnabled: Bool { Defaults[.closeGestureEnabled] }
    var animationSpring: Animation? { nil }
    func replayableAgentPopup(at: ContinuousClock.Instant) -> Replay? { nil }
    func showCompactAlert(_ value: Replay) { preconditionFailure() }
    func isMouseHovering(width: CGFloat) -> Bool { pointerWithinHoverArea }
    func getScreenFrame(_ id:String) -> CGRect? { .init(x:0,y:0,width:1440,height:900) }
    func openCollapsedTrigger(returnedAt: ContinuousClock.Instant) { doOpen() }
    func doOpen() { notchState = .open }
    func scheduleAutoClose() { isHovering = false }
""" + handlers
            + section(model, "    var splitIslandSpan:", "    var splitIslandFrames:")
            + section(model, "    var expandedShoulderInset:", "    @Published private var compactAlertWidth:")
            + r"""
    func exercise() {
        Defaults[.minimumHoverDuration] = 0.12
        Defaults[.openNotchOnHover] = false
        Defaults[.enableHaptics] = false
        handleHover(true)
        precondition(hoverTask == nil && !haptics)
        Defaults[.openNotchOnHover] = true
        Defaults[.enableHaptics] = true
        handleHover(true)
        precondition(haptics && hoverTask != nil && notchState == .closed)
        Defaults[.openNotchOnHover] = false
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.18))
        precondition(notchState == .closed)
        Defaults[.openNotchOnHover] = true
        handleHover(true)
        mouseButtons = 1
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.18))
        precondition(notchState == .closed)
        mouseButtons = 0
        let start = ContinuousClock.now
        handleHover(true)
        spin { notchState == .open }
        precondition(start.duration(to:.now) >= .milliseconds(115))
        for master in [false,true] {
            Defaults[.enableGestures] = master
            for close in [false,true] {
                Defaults[.closeGestureEnabled] = close
                for compact in [false,true] {
                    compactAlertPresented = compact
                    mouseY = 890
                    precondition(canStartCloseGesture == (master && close))
                    mouseY = 710
                    precondition(canStartCloseGesture == (master && close && compact))
                    systemIslandPresentationActive = true
                    precondition(!canStartCloseGesture)
                    systemIslandPresentationActive = false
                }
            }
        }
        compactAlertPresented = false
        for threshold: CGFloat in [100,200,300] {
            Defaults[.gestureSensitivity] = threshold
            notchState = .closed
            handleDownGesture(translation:threshold - 1,phase:.changed)
            precondition(notchState == .closed && gestureProgress > 0)
            handleDownGesture(translation:0,phase:.cancelled)
            precondition(gestureProgress == 0)
            handleDownGesture(translation:threshold + 1,phase:.changed)
            precondition(notchState == .open)
        }
        print("PASS hover delay, mid-wait opt-out, pressed button, haptics request, both gesture gates, three thresholds")
        Defaults[.splitIslandEnabled] = true
        Defaults[.restingExtension] = 20
        for style in [CollapsedShellStyle.hidden, .notch, .island] {
            Defaults[.collapsedShellStyle] = style
            precondition(splitIslandSpan == (style == .hidden ? 4 : 24))
            nativeIslandOwnsClosedShell = true
            precondition(splitIslandSpan == nil)
            nativeIslandOwnsClosedShell = false
        }
        Defaults[.restingExtension] = 14
        precondition(splitIslandSpan == 18)
        Defaults[.splitIslandEnabled] = false
        precondition(splitIslandSpan == nil)
        Defaults[.cornerRadiusScaling] = true
        precondition(expandedShoulderInset == 16)
        Defaults[.cornerRadiusScaling] = false
        precondition(expandedShoulderInset == 6)
        usesSystemIslandTrigger = true
        precondition(expandedShoulderInset == 0)
        print("PASS collapsed shell styles, side spacing and native island priority, adaptive corners")
    }
}
final class ShelfSelectionModel { static let shared = ShelfSelectionModel(); func endDrag() {} }
final class ShelfStateViewModel {
    static let shared = ShelfStateViewModel()
    var removed = [Int]()
    func remove(_ value:Int) { removed.append(value) }
}
final class Drag {
    var draggedURLs = [URL]()
    var draggedItems = [Int]()
""" + mask.replace("session: NSDraggingSession","session: Int") + "\n        }\n"
            + ended.replace("session: NSDraggingSession","session: Int") + "\n        }\n" + r"""
    func exercise() {
        Defaults[.copyOnDrag] = true
        precondition(draggingSession(0,sourceOperationMaskFor:.outsideApplication) == .copy)
        Defaults[.copyOnDrag] = false
        precondition(draggingSession(0,sourceOperationMaskFor:.outsideApplication).contains(.move))
        for auto in [false,true] {
            Defaults[.autoRemoveShelfItems] = auto
            for op in [NSDragOperation(), .copy, .move] {
                draggedItems = [8,9]
                ShelfStateViewModel.shared.removed = []
                draggingSession(0,endedAt:.zero,operation:op)
                precondition(ShelfStateViewModel.shared.removed == (auto && !op.isEmpty ? [8,9] : []))
                precondition(draggedItems.isEmpty)
            }
        }
        print("PASS copy-only and move flags, success and cancel paths for shelf auto-removal")
    }
}
@main struct Verify {
    @MainActor static func main() {
        defer { testSuite.removePersistentDomain(forName:suiteID) }
        Interactions().exercise()
        Drag().exercise()
        var enabled = true
        var actions = [NSEvent.Phase]()
        let observer = Coordinator(direction:.down, threshold:4, startsWithMomentum:false,
                                   requiresEligibleStart:true, isEnabled:{ enabled },
                                   action:{ _,p in actions.append(p) })
        observer.handleScroll(Scroll(phase:.began,scrollingDeltaY:5))
        observer.handleScroll(Scroll(phase:.cancelled,scrollingDeltaY:200))
        precondition(actions == [.began,.cancelled])
        observer.handleScroll(Scroll(phase:.began,scrollingDeltaY:3))
        observer.handleScroll(Scroll(phase:.began,scrollingDeltaY:2))
        precondition(actions.last == .cancelled)
        observer.handleScroll(Scroll(phase:.changed,scrollingDeltaY:4))
        precondition(actions.last == .began)
        observer.handleScroll(Scroll(phase:.ended,scrollingDeltaY:0))
        let count = actions.count
        precondition(actions.last == .ended)
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.38))
        precondition(actions.count == count)
        observer.handleScroll(Scroll(phase:[],scrollingDeltaY:8))
        enabled = false
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.38))
        precondition(actions.last == .cancelled)
        print("PASS scroll cancellation ignores trailing delta, fresh ownership, exactly one end, opt-out before timeout")
    }
}
""")
    return PREAMBLE + isolated_keys(body) + body


def main():
    work = Path(os.getenv("NOTCH_HARBOR_PACKAGES_DIR", ROOT / ".build/swift-packages"))
    defaults = work / "checkouts/Defaults/Sources/Defaults"
    if not defaults.is_dir():
        raise SystemExit("Resolve the pinned Defaults checkout with scripts/build-local.sh first")
    swift = production_types() + appearance() + live_preferences() + playback_and_calendar() + shelf()
    assert "NSPasteboard.general" not in swift and "UserDefaults.standard" not in swift
    program = PREAMBLE + isolated_keys(swift) + swift + ENTRY
    with tempfile.TemporaryDirectory(prefix="nh-settings-") as temp:
        compiler = ["xcrun", "swiftc", "-swift-version", "5"]
        subprocess.run([*compiler, "-suppress-warnings", "-emit-module", "-emit-library", "-module-name", "Defaults",
                        "-o", "libDefaults.dylib", *map(str, sorted(defaults.glob("*.swift")))],
                       cwd=temp, check=True)
        for name, code in [("Behavior", program), ("Schedule", calendar_schedule()),
                           ("Menu", menu_settings()), ("Surface", surface_controls()),
                           ("Interactions", gesture_controls())]:
            source = Path(temp) / f"{name}.swift"
            source.write_text(code)
            subprocess.run([*compiler, "-parse-as-library", "-I", ".", "-L", ".", "-lDefaults",
                            "-Xlinker", "-rpath", "-Xlinker", "@executable_path",
                            source.name, "-o", name], cwd=temp, check=True)
            subprocess.run([f"./{name}"], cwd=temp, check=True, timeout=30)


if __name__ == "__main__":
    main()
