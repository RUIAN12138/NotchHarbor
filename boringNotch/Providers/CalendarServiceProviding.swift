//
//  CalendarServiceProvider.swift
//  Calendr
//
//  Created by Paker on 31/12/20.
//  Original source: Original source: https://github.com/pakerwreah/Calendr
//  Modified by Alexander on 08/06/25
//

import Foundation
@preconcurrency import EventKit

@MainActor
protocol CalendarServiceProviding {
    func requestAccess(to type: EKEntityType) async throws -> Bool
    func calendars() async -> [CalendarModel]
    func events(from start: Date, to end: Date, calendars: [String]) async -> [EventModel]
}

@MainActor
class CalendarService: CalendarServiceProviding {
    private var store = EKEventStore()
    private var storeAuthorization: [EKEntityType: EKAuthorizationStatus] = [:]
    private var lastSourceRefresh = Date.distantPast

    private func refreshStoreAuthorization() {
        let current = Dictionary(uniqueKeysWithValues: [EKEntityType.event, .reminder].map {
            ($0, EKEventStore.authorizationStatus(for: $0))
        })
        if current != storeAuthorization {
            store = EKEventStore()
            storeAuthorization = current
        }
    }
    
    @MainActor
    func requestAccess(to type: EKEntityType) async throws -> Bool {
        if #available(macOS 14.0, *) {
            switch type {
            case .event:
                return try await store.requestFullAccessToEvents()
            case .reminder:
                return try await store.requestFullAccessToReminders()
            @unknown default:
                return false
            }
        } else {
            return try await store.requestAccess(to: type)
        }
    }
    
    private func hasAccess(to entityType: EKEntityType) -> Bool {
        let status = EKEventStore.authorizationStatus(for: entityType)
        if #available(macOS 14.0, *) {
            return status == .fullAccess
        } else {
            return status == .authorized
        }
    }
    
    func refreshSources(force: Bool = false) {
        refreshStoreAuthorization()
        guard hasAccess(to: .event), force || Date().timeIntervalSince(lastSourceRefresh) > 30 else { return }
        lastSourceRefresh = Date()
        store.refreshSourcesIfNecessary()
    }

    private func readableCalendars(for type: EKEntityType) -> [EKCalendar] {
        guard hasAccess(to: type) else { return [] }
        // Delegated and other account sources may expose additional calendars
        // beyond the store's flat list. Query and display the same union.
        let sources = store.sources + store.delegateSources
        let candidates = store.calendars(for: type) + sources.flatMap { Array($0.calendars(for: type)) }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.calendarIdentifier).inserted }
    }

    func calendars() async -> [CalendarModel] {
        refreshStoreAuthorization()
        return [EKEntityType.event, .reminder].flatMap { type -> [CalendarModel] in
            return readableCalendars(for: type).map { CalendarModel(from: $0, entityType: type) }
        }
    }
    
    func events(from start: Date, to end: Date, calendars ids: [String]) async -> [EventModel] {
        refreshStoreAuthorization()
        guard !ids.isEmpty, start < end else { return [] }
        let selected = Set(ids)
        var events: [EventModel] = []
        if hasAccess(to: .event) {
            let calendars = readableCalendars(for: .event).filter { selected.contains($0.calendarIdentifier) }
            if !calendars.isEmpty {
                let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
                events.append(contentsOf: store.events(matching: predicate).compactMap { EventModel(from: $0) })
            }
        }
        if hasAccess(to: .reminder) {
            let calendars = readableCalendars(for: .reminder).filter { selected.contains($0.calendarIdentifier) }
            if !calendars.isEmpty {
                events.append(contentsOf: await fetchReminders(from: start, to: end, calendars: calendars))
            }
        }
        return events.sorted { $0.start < $1.start }
    }
    
    private func fetchReminders(from start: Date, to end: Date, calendars: [EKCalendar]) async -> [EventModel] {
        // Keep one local calendar snapshot for floating due dates and day ends.
        let localCalendar = Calendar.current
        return await withCheckedContinuation { continuation in
            let predicate = store.predicateForReminders(in: calendars)

            store.fetchReminders(matching: predicate) { reminders in
                let eventModels = (reminders ?? []).compactMap { reminder in
                    EventModel(from: reminder, within: start..<end, localCalendar: localCalendar)
                }
                continuation.resume(returning: eventModels)
            }
        }
    }

    func setReminderCompleted(reminderID: String, completed: Bool) async {
        guard let reminder = store.calendarItem(withIdentifier: reminderID) as? EKReminder else { return }
        reminder.isCompleted = completed
        do {
            try store.save(reminder, commit: true)
        } catch {
            print("Failed to update reminder completion: \(error)")
        }
    }
}

/// EventKit reminder components use the Gregorian calendar. A nil component
/// time zone denotes a floating date, interpreted in the user's local zone,
/// not the time zone carried by the component's calendar metadata.
enum ReminderAgendaDate {
    static func resolve(_ components: DateComponents, localCalendar: Calendar) -> Date? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = components.timeZone ?? localCalendar.timeZone
        var normalized = components
        normalized.calendar = gregorian
        normalized.timeZone = gregorian.timeZone
        // Preserve Foundation's established normalization for DST gaps and folds.
        return gregorian.date(from: normalized)
    }
}

// MARK: - Model Extensions

extension CalendarModel {
    init(from calendar: EKCalendar, entityType: EKEntityType) {
        self.init(
            id: calendar.calendarIdentifier,
            account: calendar.accountTitle,
            title: calendar.title,
            color: calendar.color,
            isSubscribed: calendar.isSubscribed || calendar.isDelegate,
            isReminder: entityType == .reminder
        )
    }
}

extension EventModel {
    init?(from event: EKEvent) {
        guard let calendar = event.calendar else { return nil }
        
        self.init(
            id: event.calendarItemIdentifier,
            start: event.startDate,
            end: event.endDate,
            title: event.title ?? "",
            location: event.location,
            notes: event.notes,
            url: event.url,
            isAllDay: event.shouldBeAllDay,
            type: .init(from: event),
            calendar: .init(from: calendar, entityType: .event),
            participants: .init(from: event),
            timeZone: calendar.isSubscribed || calendar.isDelegate ? nil : event.timeZone,
            hasRecurrenceRules: event.hasRecurrenceRules || event.isDetached,
            priority: nil
        )
    }
    
    init?(from reminder: EKReminder, within window: Range<Date>? = nil,
          localCalendar: Calendar = .current) {
        guard let dueDateComponents = reminder.dueDateComponents,
              let date = ReminderAgendaDate.resolve(dueDateComponents, localCalendar: localCalendar),
              window?.contains(date) != false, let calendar = reminder.calendar
        else { return nil }
        
        self.init(
            id: reminder.calendarItemIdentifier,
            start: date,
            end: localCalendar.endOfDay(for: date),
            title: reminder.title ?? "",
            location: reminder.location,
            notes: reminder.notes,
            url: reminder.url,
            isAllDay: dueDateComponents.hour == nil,
            type: .reminder(completed: reminder.isCompleted),
            calendar: .init(from: calendar, entityType: .reminder),
            participants: [],
            timeZone: calendar.isSubscribed || calendar.isDelegate ? nil : reminder.timeZone,
            hasRecurrenceRules: reminder.hasRecurrenceRules,
            priority: .init(from: reminder.priority)
        )
    }
}

extension EventType {
    init(from event: EKEvent) {
        self = event.birthdayContactIdentifier != nil ? .birthday : .event(.init(from: event.currentUser?.participantStatus))
    }
}

extension AttendanceStatus {
    init(from status: EKParticipantStatus?) {
        switch status {
        case .accepted:
            self = .accepted
        case .tentative:
            self = .maybe
        case .declined:
            self = .declined
        case .pending:
            self = .pending
        default:
            self = .unknown
        }
    }
}

extension Array where Element == Participant {
    init(from event: EKEvent) {
        var participants = event.attendees ?? []
        if let organizer = event.organizer, !participants.contains(where: { $0.url == organizer.url }) {
            participants.append(organizer)
        }
        self.init(
            participants.map { .init(from: $0, isOrganizer: $0.url == event.organizer?.url) }
        )
    }
}

extension Participant {
    init(from participant: EKParticipant, isOrganizer: Bool) {
        self.init(
            name: participant.name ?? participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: ""),
            status: .init(from: participant.participantStatus),
            isOrganizer: isOrganizer,
            isCurrentUser: participant.isCurrentUser
        )
    }
}

extension Priority {
    init?(from p: Int) {
        switch p {
        case 1...4:
            self = .high
        case 5:
            self = .medium
        case 6...9:
            self = .low
        default:
            return nil
        }
    }
}

// MARK: - Helper Extensions

private extension EKCalendar {
    var accountTitle: String {
        switch source.sourceType {
        case .local, .subscribed, .birthdays:
            return "Other"
        default:
            return source.title
        }
    }
    
    var isDelegate: Bool {
        if #available(macOS 13.0, *) {
            return source.isDelegate
        } else {
            return false
        }
    }
}

private extension EKEvent {
    var currentUser: EKParticipant? {
        attendees?.first(where: \.isCurrentUser)
    }
    
    var shouldBeAllDay: Bool {
        guard !isAllDay else { return true }
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: startDate)
        let endOfDay = calendar.dateInterval(of: .day, for: endDate)?.end
        return startDate == startOfDay && endDate == endOfDay
    }
}

private extension Calendar {
    func endOfDay(for date: Date) -> Date {
        dateInterval(of: .day, for: date)?.end ?? date
    }
}
