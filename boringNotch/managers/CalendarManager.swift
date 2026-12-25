//
//  CalendarManager.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 08/09/24.
//

import Defaults
import EventKit
import OSLog
import SwiftUI

/// One immutable calendar-wheel coordinate system. Even if the original
/// day/calendar returns, a superseded wheel must not regain callback authority.
struct WheelReferenceContext: Equatable {
    let day: Date
    let calendar: Calendar
    let epoch: UUID

    init(now: Date, calendar: Calendar) {
        self.day = calendar.startOfDay(for: now)
        self.calendar = calendar
        self.epoch = UUID()
    }

    func updated(now: Date, calendar: Calendar) -> Self {
        let nextDay = calendar.startOfDay(for: now)
        guard nextDay != day || calendar != self.calendar else { return self }
        return Self(now: now, calendar: calendar)
    }
}

// MARK: - CalendarManager

@MainActor
class CalendarManager: ObservableObject {
    static let shared = CalendarManager()

    @Published private(set) var currentDay: Date
    @Published private(set) var wheelReferenceContext: WheelReferenceContext
    // @Published notifies in willSet. Invalidate old callback authority before
    // any of the related observable fields are changed.
    private var liveWheelReferenceContext: WheelReferenceContext
    @Published var currentWeekStartDate: Date
    @Published private(set) var loadedAnchorDate: Date?
    @Published var events: [EventModel] = []
    @Published private(set) var todaySummaryEvents: [EventModel] = []
    @Published var allCalendars: [CalendarModel] = []
    @Published var eventCalendars: [CalendarModel] = []
    @Published var reminderLists: [CalendarModel] = []
    @Published var calendarAuthorizationStatus: EKAuthorizationStatus = .notDetermined
    @Published var reminderAuthorizationStatus: EKAuthorizationStatus = .notDetermined
    @Published private(set) var calendarConnectionError: String?
    @Published private var selectedCalendars: [CalendarModel] = []
    private let calendarService = CalendarService()
    private let logger = Logger(subsystem: "com.notchharbor.app", category: "CalendarSync")

    @Published private(set) var isLoading = false
    private var sourceGeneration = 0
    private var queryGeneration = 0
    // A date change may supersede a refresh after the source list changes.
    // Keep this dirty until a winning query covers today's sidebar summary.
    private var needsTodaySummary = true
    private var agendaAlertTask: Task<Void, Never>?
    private var alertPreferenceTask: Task<Void, Never>?
    private var agendaAlertEvents: [EventModel] = []
    @Published private(set) var deliveredAgendaEvents: [String: EventModel] = [:]
    private var storeRefreshTask: Task<Void, Never>?
    private static let deliveredAlertKey = "notchDeliveredCalendarAlerts"
    private var shownAgendaAlerts = UserDefaults.standard.dictionary(forKey: deliveredAlertKey) as? [String: Double] ?? [:]
    private var wakeObserver: NSObjectProtocol?
    private var refreshObservers: [NSObjectProtocol] = []
    var hasCalendarAccess: Bool { calendarAuthorizationStatus == .fullAccess }
    var selectedEventCalendarCount: Int {
        guard !eventCalendars.isEmpty else { return 0 }
        switch Defaults[.calendarSelectionState] {
        case .all: return eventCalendars.count
        case .selected(let ids): return eventCalendars.reduce(0) { $0 + (ids.contains($1.id) ? 1 : 0) }
        }
    }
    var hasSelectedEventCalendar: Bool {
        guard !eventCalendars.isEmpty else { return false }
        switch Defaults[.calendarSelectionState] {
        case .all: return true
        case .selected(let ids): return eventCalendars.contains { ids.contains($0.id) }
        }
    }
    var agendaDays: [Date] { AgendaDateRange.days(anchor: currentWeekStartDate) }
    private var eventStoreChangedObserver: NSObjectProtocol?

    private init() {
        let context = WheelReferenceContext(now: Date(), calendar: .current)
        self.currentDay = context.day
        self.currentWeekStartDate = context.day
        self.wheelReferenceContext = context
        self.liveWheelReferenceContext = context
        setupEventStoreChangedObserver()
        for name in [NSApplication.didBecomeActiveNotification, Notification.Name.NSCalendarDayChanged,
                     NSNotification.Name.NSSystemTimeZoneDidChange] {
            refreshObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.reloadCalendarAndReminderLists() }
            })
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.reloadCalendarAndReminderLists() }
        }
        alertPreferenceTask = Task { [weak self] in
            for await _ in Defaults.updates(.notchCalendarAlerts, .notchCalendarAlertLeadMinutes, initial: false) {
                guard let self else { return }
                if Defaults[.notchCalendarAlerts] {
                    // Re-enable after a disabled launch, or change the lead while a query is in flight.
                    self.agendaAlertTask?.cancel()
                    await self.updateEvents()
                } else {
                    self.agendaAlertEvents = []
                    self.scheduleAgendaAlerts()
                }
            }
        }
        Task {
            await reloadCalendarAndReminderLists()
        }
    }

    deinit {
        storeRefreshTask?.cancel()
        alertPreferenceTask?.cancel()
        agendaAlertTask?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        refreshObservers.forEach(NotificationCenter.default.removeObserver)
        if let observer = eventStoreChangedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setupEventStoreChangedObserver() {
        eventStoreChangedObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // EventKit can post a burst while several calendars sync together.
            Task { @MainActor [weak self] in
                self?.storeRefreshTask?.cancel()
                self?.storeRefreshTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                    await self?.reloadCalendarAndReminderLists()
                }
            }
        }
    }

    /// The published context is not by itself sufficient during the
    /// synchronous willSet notifications of a new reference.
    func isCurrentWheelReferenceContext(_ context: WheelReferenceContext) -> Bool {
        context == liveWheelReferenceContext && context == wheelReferenceContext
    }

    private func updateWheelReferenceContext(now: Date, calendar: Calendar) {
        let next = liveWheelReferenceContext.updated(now: now, calendar: calendar)
        guard next != liveWheelReferenceContext else { return }
        // This method has no await and the only caller is the main-actor async
        // reload. No nested reload can run during its synchronous publications.
        liveWheelReferenceContext = next
        let today = next.day
        if today != currentDay {
            if currentWeekStartDate == currentDay { currentWeekStartDate = today }
            currentDay = today
        }
        wheelReferenceContext = next
    }

    @MainActor
    func reloadCalendarAndReminderLists() async {
        // Existing refresh events already refresh the local day/calendar.
        updateWheelReferenceContext(now: Date(), calendar: .current)
        sourceGeneration += 1
        let generation = sourceGeneration
        let calendarStatus = EKEventStore.authorizationStatus(for: .event)
        let reminderStatus = EKEventStore.authorizationStatus(for: .reminder)
        if calendarAuthorizationStatus != calendarStatus { calendarAuthorizationStatus = calendarStatus }
        if reminderAuthorizationStatus != reminderStatus { reminderAuthorizationStatus = reminderStatus }
        let all = await calendarService.calendars()
        guard generation == sourceGeneration else { return }
        if allCalendars != all {
            eventCalendars = all.filter { !$0.isReminder }
            reminderLists = all.filter { $0.isReminder }
            allCalendars = all
        }
        updateSelectedCalendars()
        logger.notice("Calendar access \(self.calendarAuthorizationStatus.rawValue, privacy: .public), sources \(self.eventCalendars.count, privacy: .public), selected \(self.selectedCalendars.filter { !$0.isReminder }.count, privacy: .public)")
        await updateEvents(refreshTodaySummary: true)
    }

    func checkCalendarAuthorization() async {
        calendarConnectionError = nil
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .notDetermined || status == .writeOnly {
            do {
                _ = try await calendarService.requestAccess(to: .event)
            } catch {
                calendarConnectionError = "系统未能完成日历授权，请在系统设置中检查 Notch Harbor 的日历权限。"
            }
        }
        await reloadCalendarAndReminderLists()
    }

    func checkReminderAuthorization() async {
        if EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
            _ = try? await calendarService.requestAccess(to: .reminder)
        }
        await reloadCalendarAndReminderLists()
    }

    func updateSelectedCalendars() {
        let next: [CalendarModel]
        switch Defaults[.calendarSelectionState] {
        case .all: next = allCalendars
        case .selected(let identifiers): next = allCalendars.filter { identifiers.contains($0.id) }
        }
        guard selectedCalendars != next else { return }
        selectedCalendars = next
        needsTodaySummary = true
        // Remove disabled sources before the replacement query returns.
        let ids = Set(next.map(\.id))
        if todaySummaryEvents.contains(where: { !ids.contains($0.calendar.id) }) {
            todaySummaryEvents.removeAll { !ids.contains($0.calendar.id) }
        }
        if agendaAlertEvents.contains(where: { !ids.contains($0.calendar.id) }) {
            agendaAlertEvents.removeAll { !ids.contains($0.calendar.id) }
            scheduleAgendaAlerts()
        }
    }

    func selectAllCalendars() async {
        Defaults[.calendarSelectionState] = .all
        await reloadCalendarAndReminderLists()
    }

    func getCalendarSelected(_ calendar: CalendarModel) -> Bool {
        switch Defaults[.calendarSelectionState] {
        case .all:
            return true
        case .selected(let identifiers):
            return identifiers.contains(calendar.id)
        }
    }

    func setCalendarSelected(_ calendar: CalendarModel, isSelected: Bool) async {
        guard getCalendarSelected(calendar) != isSelected else { return }
        let hidesKnownCalendar = !isSelected && allCalendars.contains { $0.id == calendar.id }
        var selectionState = Defaults[.calendarSelectionState]

        switch selectionState {
        case .all:
            if !isSelected {
                let identifiers = Set(allCalendars.map { $0.id }).subtracting([calendar.id])
                selectionState = .selected(identifiers)
            }

        case .selected(var identifiers):
            if isSelected {
                identifiers.insert(calendar.id)
            } else {
                identifiers.remove(calendar.id)
            }

            selectionState =
                allCalendars.allSatisfy { identifiers.contains($0.id) } ? .all : .selected(identifiers)
        }

        Defaults[.calendarSelectionState] = selectionState
        updateSelectedCalendars()
        // Hide an explicitly deselected source immediately, even while the
        // replacement EventKit query is still waiting for reminders.
        if hidesKnownCalendar, !selectedCalendars.contains(where: { $0.id == calendar.id }) {
            let remaining = events.filter { $0.calendar.id != calendar.id }
            if remaining.count != events.count { events = remaining }
        }
        await updateEvents()
    }

    static func startOfDay(_ date: Date) -> Date {
        return Calendar.current.startOfDay(for: date)
    }

    func refreshCalendarSources() async {
        calendarService.refreshSources(force: true)
        await reloadCalendarAndReminderLists()
    }

    func updateCurrentDate(_ date: Date) async {
        let target = Calendar.current.startOfDay(for: date)
        if currentWeekStartDate == target && loadedAnchorDate == target && !isLoading {
            return
        }
        currentWeekStartDate = target
        if hasCalendarAccess && !allCalendars.isEmpty {
            await updateEvents(refreshTodaySummary: false)
        } else {
            calendarService.refreshSources()
            await reloadCalendarAndReminderLists()
        }
    }

    private func updateEvents(refreshTodaySummary: Bool = false) async {
        queryGeneration += 1
        let generation = queryGeneration
        if !isLoading && loadedAnchorDate != currentWeekStartDate { isLoading = true }
        if refreshTodaySummary { needsTodaySummary = true }
        let now = Date()
        let anchor = currentWeekStartDate
        let visible = anchor..<AgendaDateRange.end(anchor: anchor, now: now)
        let todayStart = Calendar.current.startOfDay(for: now)
        let todayWindow = todayStart..<(Calendar.current.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart)
        let needsSeparateToday = needsTodaySummary && !(visible.lowerBound <= todayWindow.lowerBound && visible.upperBound >= todayWindow.upperBound)
        let alerts = Defaults[.notchCalendarAlerts] ? AgendaAlertLead.queryWindow(now: now) : nil
        let ids = selectedCalendars.map(\.id)
        // The alert horizon always covers "now". Merge it with the whole
        // local day before adding the selected day, including when it is tomorrow.
        let auxiliary = needsSeparateToday
            ? min(todayStart, alerts?.lowerBound ?? todayStart)..<max(todayWindow.upperBound, alerts?.upperBound ?? todayWindow.upperBound)
            : alerts
        let windows = AgendaDateRange.queryWindows(visible: visible, alerts: auxiliary)
        var fetched: [EventModel] = []
        if !ids.isEmpty {
            for window in windows {
                let batch = await calendarService.events(
                    from: window.lowerBound, to: window.upperBound, calendars: ids)
                guard generation == queryGeneration else { return }
                fetched.append(contentsOf: batch)
            }
        }

        var seen = Set<String>()
        let unique = fetched.filter { seen.insert($0.agendaOccurrenceID).inserted }
        let displayed = unique.filter {
            AgendaDateRange.intersects(start: $0.start, end: $0.end, window: visible)
        }.sorted { $0.start == $1.start ? $0.agendaOccurrenceID < $1.agendaOccurrenceID : $0.start < $1.start }
        if events != displayed { events = displayed }
        if needsSeparateToday || (visible.lowerBound <= todayWindow.lowerBound && visible.upperBound >= todayWindow.upperBound) {
            let todayItems: [EventModel]
            if visible.lowerBound <= todayWindow.lowerBound && visible.upperBound >= todayWindow.upperBound {
                // Today's items are already sorted within the larger displayed window.
                todayItems = displayed.filter {
                    AgendaDateRange.intersects(start: $0.start, end: $0.end, window: todayWindow)
                }
            } else {
                todayItems = unique.filter {
                AgendaDateRange.intersects(start: $0.start, end: $0.end, window: todayWindow)
            }.sorted { $0.start == $1.start ? $0.agendaOccurrenceID < $1.agendaOccurrenceID : $0.start < $1.start }
            }
            if todaySummaryEvents != todayItems { todaySummaryEvents = todayItems }
            needsTodaySummary = false
        }
        if loadedAnchorDate != anchor { loadedAnchorDate = anchor }
        if isLoading { isLoading = false }
        if let alerts, Defaults[.notchCalendarAlerts] {
            agendaAlertEvents = unique.filter { alerts.contains($0.start) }
        } else {
            agendaAlertEvents = []
        }
        scheduleAgendaAlerts()
    }

    private func scheduleAgendaAlerts() {
        agendaAlertTask?.cancel()
        agendaAlertTask = nil
        guard Defaults[.notchCalendarAlerts] else {
            if !deliveredAgendaEvents.isEmpty { deliveredAgendaEvents.removeAll() }
            UnifiedActivities.shared.retainCalendarAlerts([])
            return
        }
        let now = Date()
        let leads = Defaults[.notchCalendarAlertLeadMinutes].compactMap(AgendaAlertLead.init(rawValue:))
            .filter { $0 != .atTime }
        var reminderIDs = Set<String>()
        var active: [String: EventModel] = [:]
        let upcoming = agendaAlertEvents.flatMap { (event) -> [(event: EventModel, time: Date, id: String)] in
            guard !event.isAllDay else { return [] }
            let offsets: [AgendaAlertLead]
            switch event.type {
            case .event(let status) where status != .declined && hasCalendarAccess: offsets = leads
            case .reminder(let completed) where !completed && reminderAuthorizationStatus == .fullAccess: offsets = [.atTime]
            default: return []
            }
            return offsets.compactMap { lead in
                let time = lead.triggerTime(for: event.start)
                let id = lead.deliveryID(calendarID: event.calendar.id, eventID: event.id, start: event.start)
                guard AgendaAlertLead.isTimely(time, now: now),
                      reminderIDs.insert(id).inserted else { return nil }
                if shownAgendaAlerts[id] != nil {
                    if deliveredAgendaEvents["agenda:" + id] != nil { active["agenda:" + id] = event }
                    return nil
                }
                return (event, time, id)
            }
        }.sorted { $0.time < $1.time }

        shownAgendaAlerts = shownAgendaAlerts.filter { $0.value > now.timeIntervalSince1970 }
        if deliveredAgendaEvents != active { deliveredAgendaEvents = active }
        UnifiedActivities.shared.retainCalendarAlerts(Set(active.keys))
        guard !upcoming.isEmpty else { return }
        agendaAlertTask = Task { @MainActor [weak self] in
            for alert in upcoming {
                let delay = alert.time.timeIntervalSinceNow
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled, let self, Defaults[.notchCalendarAlerts] else { return }
                guard AgendaAlertLead.isTimely(alert.time, now: .now),
                      alert.time <= Date(), self.shownAgendaAlerts[alert.id] == nil else { continue }
                self.shownAgendaAlerts[alert.id] = alert.event.start.addingTimeInterval(3_600).timeIntervalSince1970
                UserDefaults.standard.set(self.shownAgendaAlerts, forKey: Self.deliveredAlertKey)
                self.deliveredAgendaEvents["agenda:" + alert.id] = alert.event
                UnifiedActivities.shared.showCalendarAlert(id: alert.id, title: alert.event.title, date: alert.event.start)
            }
        }
    }

    func setReminderCompleted(reminderID: String, completed: Bool) async {
        await calendarService.setReminderCompleted(reminderID: reminderID, completed: completed)
        await updateEvents(refreshTodaySummary: true)
    }
}

// === AGENDA_DATE_RANGE_BEGIN ===
/// Calendar arithmetic keeps today/tomorrow correct across DST and local zones.
enum AgendaDateRange {
    static func days(anchor: Date, now: Date = Date(), calendar: Calendar = .current) -> [Date] {
        let start = calendar.startOfDay(for: anchor)
        let count = calendar.isDate(start, inSameDayAs: now) ? 2 : 1
        return (0..<count).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }
    static func end(anchor: Date, now: Date = Date(), calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: anchor)
        return calendar.date(byAdding: .day, value: days(anchor: anchor, now: now, calendar: calendar).count, to: start) ?? start
    }
    static func occurrenceKey(calendarID: String, eventID: String, start: Date, end: Date) -> String {
        "\(calendarID.utf8.count):\(calendarID)\(eventID.utf8.count):\(eventID):\(start.timeIntervalSinceReferenceDate):\(end.timeIntervalSinceReferenceDate)"
    }
    /// Use one EventKit pass for overlapping ranges. Browsing another month
    /// must never expand the reminder query to every day in between.
    static func queryWindows(visible: Range<Date>, alerts: Range<Date>?) -> [Range<Date>] {
        guard let alerts else { return [visible] }
        guard visible.overlaps(alerts) else { return [visible, alerts] }
        return [min(visible.lowerBound, alerts.lowerBound)..<max(visible.upperBound, alerts.upperBound)]
    }

    static func intersects(start: Date, end: Date, window: Range<Date>) -> Bool {
        start < window.upperBound && (end > window.lowerBound || (start == end && start >= window.lowerBound))
    }

    static func overlaps(start: Date, end: Date, day: Date, calendar: Calendar = .current) -> Bool {
        let lower = calendar.startOfDay(for: day)
        guard let upper = calendar.date(byAdding: .day, value: 1, to: lower) else { return false }
        return intersects(start: start, end: end, window: lower..<upper)
    }
}
enum AgendaAlertLead: Int, CaseIterable {
    case atTime = 0, tenMinutes = 10, halfHour = 30, oneDay = 1440

    func triggerTime(for start: Date, calendar: Calendar = .current) -> Date {
        if self == .oneDay,
           let previousDay = calendar.date(byAdding: .day, value: -1, to: start) { return previousDay }
        return start.addingTimeInterval(Double(-rawValue * 60))
    }

    func deliveryID(calendarID: String, eventID: String, start: Date) -> String {
        AgendaDateRange.occurrenceKey(calendarID: calendarID, eventID: eventID, start: start, end: start)
            + ":" + String(rawValue)
    }

    static func queryWindow(now: Date, calendar: Calendar = .current) -> Range<Date> {
        let start = now.addingTimeInterval(-120)
        let end = calendar.date(byAdding: .day, value: 2, to: now) ?? now.addingTimeInterval(172_800)
        return start..<end
    }

    static func isTimely(_ scheduled: Date, now: Date) -> Bool {
        now.timeIntervalSince(scheduled) <= 120
    }
}
// === AGENDA_DATE_RANGE_END ===
