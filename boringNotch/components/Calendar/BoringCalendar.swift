//
//  BoringCalendar.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 08/09/24.
//

import Defaults
import EventKit
import SwiftUI

// === CALENDAR_WHEEL_MATH_BEGIN ===
struct Config: Equatable {
    //    var count: Int = 10  // 3 days past + today + 7 days future
    var past: Int = 7
    var future: Int = 14
    var steps: Int = 1  // Each step is one day
    var spacing: CGFloat = 0
    var showsText: Bool = true
    var offset: Int = 3  // Half of the seven visible dates
}

enum CalendarWheelMath {
    static func totalDateItems(config: Config) -> Int {
        let range = config.past + config.future
        let step = max(config.steps, 1)
        return Int(ceil(Double(range) / Double(step))) + 1
    }

    static func index(
        for date: Date,
        config: Config,
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> Int {
        let spacerNum = config.offset
        let dayStart = calendar.startOfDay(for: today)
        let startDate = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -config.past, to: dayStart) ?? dayStart)
        let target = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startDate, to: target).day ?? 0
        let count = totalDateItems(config: config)
        let stepIndex = max(0, min(days / max(config.steps, 1), count - 1))
        return spacerNum + stepIndex
    }

    static func date(
        for index: Int,
        config: Config,
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> Date? {
        let spacerNum = config.offset
        let count = totalDateItems(config: config)
        guard (spacerNum..<(spacerNum + count)).contains(index) else { return nil }
        let dayStart = calendar.startOfDay(for: today)
        let startDate = calendar.date(byAdding: .day, value: -config.past, to: dayStart) ?? dayStart
        let stepIndex = index - spacerNum
        return calendar.date(byAdding: .day, value: stepIndex * max(config.steps, 1), to: startDate)
    }

    /// Prevents programmatic scroll animations from feeding intermediate days back into selectedDate.
    struct ScrollSync: Equatable {
        private(set) var programmaticTarget: Int?

        mutating func beginProgrammatic(to index: Int, current: Int?) -> Bool {
            guard current != index else {
                programmaticTarget = nil
                return false
            }
            programmaticTarget = index
            return true
        }

        mutating func cancelProgrammatic() {
            programmaticTarget = nil
        }

        /// Returns the index that should update selectedDate, or nil while settling a programmatic scroll.
        mutating func resolveScrollChange(_ newValue: Int?) -> Int? {
            if let target = programmaticTarget {
                if newValue == target {
                    programmaticTarget = nil
                }
                return nil
            }
            return newValue
        }

        mutating func shouldAnimateParentUpdate(to targetIndex: Int, currentScrollPosition: Int?) -> Bool {
            if programmaticTarget == targetIndex { return false }
            return beginProgrammatic(to: targetIndex, current: currentScrollPosition)
        }
    }
}
// === CALENDAR_WHEEL_MATH_END ===

private struct WheelUserScrollCancelModifier: ViewModifier {
    let onUserScrollStart: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollPhaseChange { _, newPhase in
                if newPhase == .interacting {
                    onUserScrollStart()
                }
            }
        } else {
            content
        }
    }
}

struct WheelPicker: View {
    @EnvironmentObject var vm: BoringViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selectedDate: Date
    @State private var scrollPosition: Int?
    @State private var haptics: Bool = false
    @State private var scrollSync = CalendarWheelMath.ScrollSync()
    @State private var unlockTask: Task<Void, Never>?
    @State private var unlockTaskID: UUID?
    @State private var isMounted: Bool = false
    @State private var hoveredIndex: Int?
    let config: Config
    var rowHeight: CGFloat = 50
    let referenceContext: WheelReferenceContext
    let isReferenceCurrent: () -> Bool

    private var referenceDay: Date { referenceContext.day }
    private var referenceCalendar: Calendar { referenceContext.calendar }

    private var isActiveWheel: Bool {
        isMounted && isReferenceCurrent()
    }

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "E"
        return formatter
    }()

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: config.spacing) {
                let spacerNum = config.offset
                let dateCount = CalendarWheelMath.totalDateItems(config: config)
                let totalItems = dateCount + 2 * spacerNum
                ForEach(0..<totalItems, id: \.self) { index in
                    Group {
                        if let date = CalendarWheelMath.date(for: index, config: config, today: referenceDay, calendar: referenceCalendar) {
                            let isSelected = referenceCalendar.isDate(date, inSameDayAs: selectedDate)
                            dateButton(date: date, isSelected: isSelected, index: index) {
                                guard isActiveWheel else { return }
                                let normalized = referenceCalendar.startOfDay(for: date)
                                if !referenceCalendar.isDate(normalized, inSameDayAs: selectedDate) {
                                    selectedDate = normalized
                                }
                                scroll(to: index, animated: true)
                                if Defaults[.enableHaptics] {
                                    haptics.toggle()
                                }
                            }
                        } else {
                            // Leading/trailing spacers sized to match a date cell
                            Color.clear
                                .frame(height: rowHeight)
                        }
                    }
                    .containerRelativeFrame(.horizontal, count: 7, spacing: config.spacing)
                    .id(index)
                }
            }
            .frame(height: rowHeight)
            .scrollTargetLayout()
        }
        .scrollIndicators(.never)
        .reservesHorizontalNotchScrolling()
        .scrollPosition(id: $scrollPosition, anchor: .center)
        .scrollTargetBehavior(.viewAligned)  // Ensures scroll view snaps the centered view
        .modifier(WheelUserScrollCancelModifier {
            guard isActiveWheel else { return }
            cancelUnlockTask()
            scrollSync.cancelProgrammatic()
        })
        .sensoryFeedback(.alignment, trigger: haptics)
        .onChange(of: scrollPosition) { _, newValue in
            guard isActiveWheel else { return }
            guard let resolved = scrollSync.resolveScrollChange(newValue) else {
                if scrollSync.programmaticTarget == nil {
                    cancelUnlockTask()
                }
                return
            }
            handleScrollChange(newValue: resolved, config: config)
        }
        .onAppear {
            guard isReferenceCurrent() else {
                isMounted = false
                cancelUnlockTask()
                scrollSync.cancelProgrammatic()
                return
            }
            isMounted = true
            let target = CalendarWheelMath.index(for: selectedDate, config: config, today: referenceDay, calendar: referenceCalendar)
            scroll(to: target, animated: false)
        }
        .onDisappear {
            isMounted = false
            hoveredIndex = nil
            cancelUnlockTask()
            scrollSync.cancelProgrammatic()
        }
        // When parent updates the bound selectedDate (e.g., "回到今天" or midnight rollover), center the wheel on it
        .onChange(of: selectedDate) { _, newValue in
            guard isActiveWheel else { return }
            let targetIndex = CalendarWheelMath.index(for: newValue, config: config, today: referenceDay, calendar: referenceCalendar)
            if scrollSync.shouldAnimateParentUpdate(to: targetIndex, currentScrollPosition: scrollPosition) {
                performScroll(to: targetIndex, animated: true)
            }
        }
    }

    private func dateButton(
        date: Date, isSelected: Bool, index: Int, onClick: @escaping () -> Void
    ) -> some View {
        let isToday = referenceCalendar.isDate(date, inSameDayAs: referenceDay)
        let isHovered = hoveredIndex == index
        let isDark = colorScheme == .dark
        let pill = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button(action: onClick) {
            VStack(spacing: rowHeight < 45 ? 1 : 6) {
                dayText(date: dateToString(for: date), isToday: isToday, isSelected: isSelected)
                dateCircle(date: date, isToday: isToday, isSelected: isSelected)
            }
            .padding(.vertical, rowHeight < 45 ? 2 : 4)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                isSelected
                    ? (isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.86))
                    : (isHovered ? Color.primary.opacity(isDark ? 0.11 : 0.08) : Color.clear),
                in: pill
            )
            .overlay {
                if isSelected {
                    pill.strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [.white.opacity(0.32), .white.opacity(0.08)]
                                : [.white.opacity(0.24), .black.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
                }
            }
            .contentShape(pill)
        }
        .buttonStyle(NotchControlStyle())
        .onHover { hovering in
            guard isActiveWheel else { return }
            hoveredIndex = hovering ? index : (hoveredIndex == index ? nil : hoveredIndex)
        }
    }

    private func dayText(date: String, isToday: Bool, isSelected: Bool) -> some View {
        let isDark = colorScheme == .dark
        let selectedInk = isDark ? Color.black.opacity(0.88) : Color.white.opacity(0.95)
        return Text(date)
            .harborFont(10, weight: isSelected || isToday ? .semibold : .medium)
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(isSelected ? selectedInk : (isToday ? Color.primary.opacity(0.88) : Color.secondary))
    }

    private func dateCircle(date: Date, isToday: Bool, isSelected: Bool) -> some View {
        let isDark = colorScheme == .dark
        let selectedInk = isDark ? Color.black.opacity(0.88) : Color.white.opacity(0.95)
        let size: CGFloat = rowHeight < 45 ? 18 : 20
        return ZStack {
            Circle()
                .fill(isToday && !isSelected ? Color.primary.opacity(isDark ? 0.22 : 0.13) : .clear)
                .frame(width: size, height: size)
            Text("\(date.date)")
                .harborFont(rowHeight < 45 ? 12 : 12.5, weight: isSelected || isToday ? .semibold : .medium)
                .monospacedDigit()
                .foregroundStyle(isSelected ? selectedInk : (isToday ? Color.primary : Color.secondary))
        }
    }

    private func cancelUnlockTask() {
        unlockTask?.cancel()
        unlockTask = nil
        unlockTaskID = nil
    }

    private func scroll(to index: Int, animated: Bool) {
        guard isActiveWheel else { return }
        guard scrollSync.beginProgrammatic(to: index, current: scrollPosition) else {
            cancelUnlockTask()
            return
        }
        performScroll(to: index, animated: animated)
    }

    private func performScroll(to index: Int, animated: Bool) {
        guard isActiveWheel else {
            cancelUnlockTask()
            return
        }
        cancelUnlockTask()
        if animated && !reduceMotion {
            withAnimation(HarborMotion.snappy) {
                scrollPosition = index
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition = index
            }
        }
        let fallbackMs: Int = (animated && !reduceMotion) ? 450 : 180
        let taskID = UUID()
        unlockTaskID = taskID
        unlockTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(fallbackMs))
            } catch {
                return
            }
            guard !Task.isCancelled, unlockTaskID == taskID, isActiveWheel else { return }
            unlockTask = nil
            unlockTaskID = nil
            scrollSync.cancelProgrammatic()
        }
    }

    func handleScrollChange(newValue: Int?, config: Config) {
        guard isActiveWheel,
              let newIndex = newValue,
              let date = CalendarWheelMath.date(for: newIndex, config: config, today: referenceDay, calendar: referenceCalendar) else { return }
        let normalized = referenceCalendar.startOfDay(for: date)
        if !referenceCalendar.isDate(normalized, inSameDayAs: selectedDate) {
            selectedDate = normalized
            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
        }
    }

    private func dateToString(for date: Date) -> String {
        Self.weekdayFormatter.string(from: date)
    }
}

struct CalendarView: View {
    @HarborAccent private var harborAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var calendarManager = CalendarManager.shared
    @State private var selectedDate: Date

    init() {
        _selectedDate = State(initialValue: Calendar.current.startOfDay(for: CalendarManager.shared.currentWeekStartDate))
    }

    var body: some View {
        let selectedDay = Calendar.current.startOfDay(for: selectedDate)
        let referenceContext = calendarManager.wheelReferenceContext
        let isLoadingDay = calendarManager.isLoading && calendarManager.loadedAnchorDate != selectedDay
        VStack(spacing: 2) {
            HStack(alignment: .center, spacing: 6) {
                let viewingToday = Calendar.current.isDateInToday(selectedDay)
                Button {
                    let today = Calendar.current.startOfDay(for: Date())
                    guard !Calendar.current.isDate(selectedDay, inSameDayAs: today) else { return }
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                        selectedDate = today
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(selectedDay.formatted(.dateTime.month(.abbreviated))).notchReadableText()
                            .harborFont(12.5, weight: .semibold)
                            .foregroundStyle(.primary)
                        HStack(spacing: 3) {
                            Text(selectedDay.formatted(.dateTime.year())).notchReadableText()
                                .harborFont(10, weight: .medium)
                                .monospacedDigit()
                                .foregroundStyle(Color.primary.opacity(0.84))
                            if !viewingToday {
                                Text("· 今").notchReadableText()
                                    .harborFont(9.5, weight: .semibold)
                                    .foregroundStyle(harborAccent)
                            }
                        }
                    }
                    .frame(minWidth: 42, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(viewingToday ? "当前为今天" : "点击快速回到今天")
                .fixedSize(horizontal: true, vertical: false)

                WheelPicker(
                    selectedDate: $selectedDate,
                    config: Config(),
                    rowHeight: 38,
                    referenceContext: referenceContext,
                    isReferenceCurrent: { calendarManager.isCurrentWheelReferenceContext(referenceContext) }
                )
                .id(referenceContext.epoch)
                .mask {
                        HStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 10)
                            Rectangle().fill(.black)
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 10)
                        }
                    }
                    .frame(height: 38)
                if calendarManager.hasCalendarAccess {
                    Menu {
                        Button("刷新系统日历来源") { Task { await calendarManager.refreshCalendarSources() } }
                        if calendarManager.selectedEventCalendarCount < calendarManager.eventCalendars.count {
                            Button("显示全部日历") { Task { await calendarManager.selectAllCalendars() } }
                        }
                    } label: {
                        let available = calendarManager.eventCalendars.count
                        let shown = calendarManager.selectedEventCalendarCount
                        HarborLabel("\(shown)/\(available)", systemImage: "calendar.badge.checkmark")
                            .notchReadableText()
                            .harborFont(9, weight: .semibold).monospacedDigit()
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(shown < available ? Color.primary : Color.primary.opacity(0.86))
                    }
                    .fixedSize()
                    .menuStyle(.borderlessButton)
                    .help("已启用 \(calendarManager.selectedEventCalendarCount) 个，共 \(calendarManager.eventCalendars.count) 个系统日历")
                }
            }
            .padding(.horizontal, 8)
            if !calendarManager.hasCalendarAccess {
                CalendarConnectionView()
            } else if calendarManager.isLoading && calendarManager.events.isEmpty {
                ProgressView("正在读取日程…").controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 35)
            } else if calendarManager.eventCalendars.isEmpty || !calendarManager.hasSelectedEventCalendar {
                VStack(spacing: 6) {
                    Text(calendarManager.eventCalendars.isEmpty ? "系统没有返回可读日历" : "当前没有选中任何日历")
                        .font(.subheadline)
                    Button(calendarManager.eventCalendars.isEmpty ? "重新读取" : "显示所有日历") {
                        if calendarManager.eventCalendars.isEmpty {
                            Task { await calendarManager.refreshCalendarSources() }
                        } else {
                            Task { await calendarManager.selectAllCalendars() }
                        }
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    if !calendarManager.events.isEmpty {
                        EventListView(events: calendarManager.events, days: calendarManager.agendaDays, compact: true, isLoadingDay: isLoadingDay)
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                EventListView(events: calendarManager.events, days: calendarManager.agendaDays, compact: true, isLoadingDay: isLoadingDay)
            }
        }
        .listRowBackground(Color.clear)
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: calendarManager.currentDay) { _, day in
            if calendarManager.currentWeekStartDate == day { selectedDate = day }
        }
        .task(id: selectedDay) {
            if calendarManager.currentWeekStartDate != selectedDay {
                do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            }
            await calendarManager.updateCurrentDate(selectedDay)
        }
    }

}

private struct CalendarConnectionView: View {
    @ObservedObject private var manager = CalendarManager.shared
    @State private var checking = false
    var body: some View {
        VStack(spacing: 4) {
            Text(manager.calendarConnectionError ?? (manager.calendarAuthorizationStatus == .restricted
                 ? "系统限制了日历访问" : "查看今天和明天的日程需要日历完整访问权限"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 5) {
                if manager.calendarAuthorizationStatus == .notDetermined || manager.calendarAuthorizationStatus == .writeOnly {
                    Button(checking ? "正在申请…" : "连接系统日历") {
                        checking = true
                        Task {
                            await manager.checkCalendarAuthorization()
                            checking = false
                        }
                    }
                    .disabled(checking)
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                }
                Button("打开日历权限设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("重新读取") { Task { await manager.reloadCalendarAndReminderLists() } }
            }
            .buttonStyle(HarborSystemButtonStyle(.bordered))
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .task {
            while !Task.isCancelled && !manager.hasCalendarAccess {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if EKEventStore.authorizationStatus(for: .event) != manager.calendarAuthorizationStatus {
                    await manager.reloadCalendarAndReminderLists()
                }
            }
        }
    }
}

struct EmptyEventsView: View {
    @Environment(\.usesSharedGlassShell) private var usesSharedGlassShell
    let selectedDate: Date
    var includesTomorrow = false
    var hasFilteredEvents = false

    var body: some View {
        HarborEmptyState(
            symbol: "calendar.badge.checkmark",
            title: hasFilteredEvents ? "当前筛选隐藏了日程" : includesTomorrow ? "今天和明天暂无日程" : "当天暂无日程",
            message: hasFilteredEvents ? "可在设置中调整全天事件与已完成提醒" : "新日程会自动出现在这里",
            tint: usesSharedGlassShell ? Color.primary.opacity(0.75) : nil
        )
    }
}

struct EventListView: View {
    @Environment(\.openURL) private var openURL
    @ObservedObject private var calendarManager = CalendarManager.shared
    let events: [EventModel]
    var days: [Date] = []
    var compact = false
    var isLoadingDay = false
    @Default(.hideAllDayEvents) private var hideAllDayEvents
    @Default(.hideCompletedReminders) private var hideCompletedReminders
    @Default(.autoScrollToNextEvent) private var autoScrollToNextEvent
    @Default(.showFullEventTitles) private var showFullEventTitles
    @State private var hoveredRowID: String?


    static func filteredEvents(events: [EventModel], hideAllDay: Bool, hideCompleted: Bool) -> [EventModel] {
        guard hideAllDay || hideCompleted else { return events }
        return events.filter { event in
            if hideAllDay && event.isAllDay { return false }
            if hideCompleted, case .reminder(true) = event.type { return false }
            return true
        }
    }

    private func scrollToRelevantEvent(_ filteredEvents: [EventModel], proxy: ScrollViewProxy) {
        guard autoScrollToNextEvent else { return }
        let now = Date()
        // Determine a single target using preferred search order:
        // 1) first non-all-day upcoming/in-progress event
        // 2) first all-day event
        // 3) last event (fallback)
        let target: EventModel?
        if days.count == 1, !Calendar.current.isDateInToday(days[0]) {
            target = filteredEvents.first
        } else {
            let nonAllDayUpcoming = filteredEvents.first(where: { !$0.isAllDay && $0.end > now })
            let firstAllDay = filteredEvents.first(where: { $0.isAllDay })
            let lastEvent = filteredEvents.last
            target = nonAllDayUpcoming ?? firstAllDay ?? lastEvent
        }
        guard let target else { return }

        Task { @MainActor in
            withTransaction(Transaction(animation: nil)) {
                proxy.scrollTo(rowID(target, day: days.count > 1 ? max(Calendar.current.startOfDay(for: target.start), days[0]) : nil), anchor: .top)
            }
        }
    }

    var body: some View {
        let filteredEvents = Self.filteredEvents(events: events, hideAllDay: hideAllDayEvents, hideCompleted: hideCompletedReminders)
        ScrollViewReader { proxy in
            HStack(alignment: .top, spacing: 16) {
                if days.isEmpty {
                    agendaList(filteredEvents, day: nil)
                }
                ForEach(days, id: \.self) { day in
                    VStack(alignment: .leading, spacing: compact ? 2 : 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(Calendar.current.isDateInToday(day) ? "今天" : Calendar.current.isDateInTomorrow(day) ? "明天" : day.formatted(.dateTime.weekday(.wide)))
                                .notchReadableText()
                                .harborFont(12, weight: .semibold)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Text(day.formatted(.dateTime.month(.twoDigits).day(.twoDigits)))
                                .notchReadableText()
                                .font(.caption)
                                .foregroundStyle(Color.primary.opacity(0.82))
                        }
                        .padding(.horizontal, 8)

                        let dayEvents = filteredEvents.filter {
                            AgendaDateRange.overlaps(start: $0.start, end: $0.end, day: day)
                        }
                        if dayEvents.isEmpty {
                            Text(isLoadingDay ? "正在读取日程…" : (events.isEmpty ? "暂无日程" : "当前没有可显示的日程"))
                                .notchReadableText()
                                .font(.caption)
                                .foregroundStyle(Color.primary.opacity(0.80))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .padding(.horizontal, 8).padding(.top, compact ? 2 : 8)
                        } else {
                            agendaList(dayEvents, day: days.count > 1 ? day : nil)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .onAppear {
                scrollToRelevantEvent(filteredEvents, proxy: proxy)
            }
            .onChange(of: autoScrollToNextEvent) { _, enabled in
                if enabled { scrollToRelevantEvent(filteredEvents, proxy: proxy) }
            }
            .onChange(of: filteredEvents) { _, _ in
                scrollToRelevantEvent(filteredEvents, proxy: proxy)
            }
            .onChange(of: days) { _, _ in
                scrollToRelevantEvent(filteredEvents, proxy: proxy)
            }
        }
    }

    private func agendaList(_ events: [EventModel], day: Date?) -> some View {
        List {
            ForEach(events, id: \.agendaOccurrenceID) { event in selectableRow(event, day: day) }
        }
        .listStyle(.plain)
        .harborAnimation(HarborMotion.snappy, value: events.map(\.agendaOccurrenceID))
        .scrollIndicators(.never)
        .scrollContentBackground(.hidden)
        .background(Color.clear)
    }

    private func rowID(_ event: EventModel, day: Date?) -> String {
        day.map { "\($0.timeIntervalSince1970)-\(event.agendaOccurrenceID)" } ?? event.agendaOccurrenceID
    }

    private func selectableRow(_ event: EventModel, day: Date?) -> some View {
        let id = rowID(event, day: day)
        let isHovered = hoveredRowID == id
        let calendarColor = Color(event.calendar.color)
        let isLive = !event.isAllDay && !event.type.isReminder && event.eventStatus == .inProgress
        let isEndedToday = !event.isAllDay && event.eventStatus == .ended && Calendar.current.isDateInToday(event.start)
        return Button {
            if let url = event.calendarAppURL() { openURL(url) }
        } label: {
            Group {
                if compact {
                    let rowInk = isEndedToday ? Color.primary.opacity(0.82) : Color.primary
                    HStack(spacing: 4) {
                        Circle()
                            .fill(calendarColor.opacity(isEndedToday ? 0.80 : 1.0))
                            .frame(width: isLive ? 5 : 4, height: isLive ? 5 : 4)
                        Text(event.title)
                            .font(.caption.weight(isEndedToday ? .regular : .medium))
                            .foregroundStyle(rowInk)
                            .notchReadableText()
                            .lineLimit(showFullEventTitles ? nil : 1)
                            .fixedSize(horizontal: false, vertical: showFullEventTitles)
                        Spacer(minLength: 3)
                        if isLive {
                            Text("进行中")
                                .harborFont(8.5, weight: .semibold)
                                .foregroundStyle(calendarColor)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(calendarColor.opacity(0.16), in: Capsule())
                        } else if event.isAllDay {
                            Text("全天")
                                .font(.caption2)
                                .foregroundStyle(Color.primary.opacity(0.82))
                                .notchReadableText()
                        } else {
                            Text(event.start, style: .time)
                                .font(.caption2.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(rowInk)
                                .notchReadableText()
                        }
                    }
                    .frame(minHeight: 19)
                } else {
                    eventRow(event, isLive: isLive, isEndedToday: isEndedToday)
                }
            }
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.08) : (isLive ? calendarColor.opacity(0.10) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .id(id)
        .buttonStyle(NotchControlStyle())
        .onHover { hovering in
            hoveredRowID = hovering ? id : (hoveredRowID == id ? nil : hoveredRowID)
        }
        .listRowInsets(EdgeInsets(top: compact ? 0 : 2, leading: 3, bottom: compact ? 0 : 2, trailing: 3))
        .listRowSeparator(.automatic)
        .listRowSeparatorTint(.gray.opacity(0.2))
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func eventRow(_ event: EventModel, isLive: Bool, isEndedToday: Bool) -> some View {
        if event.type.isReminder {
            let isCompleted: Bool = {
                if case .reminder(let completed) = event.type { return completed }
                return false
            }()
            HStack(spacing: 8) {
                ReminderToggle(
                    isOn: Binding(
                        get: { isCompleted },
                        set: { newValue in
                            Task {
                                await calendarManager.setReminderCompleted(
                                    reminderID: event.id, completed: newValue
                                )
                            }
                        }
                    ),
                    color: Color(event.calendar.color)
                )
                .opacity(1.0)  // Ensure the toggle is always fully opaque
                HStack {
                    Text(event.title).notchReadableText()
                        .font(.callout)
                        .strikethrough(isCompleted, color: .secondary)
                        .foregroundColor(.primary)
                        .lineLimit(showFullEventTitles ? nil : 1)
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) {
                        if event.isAllDay {
                            Text("全天")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                        } else {
                            Text(event.start, style: .time).notchReadableText()
                                .foregroundColor(.primary)
                                .font(.caption)
                                .monospacedDigit()
                        }
                    }
                }
                .opacity(
                    isCompleted
                        ? 0.4
                        : event.start < Date.now && Calendar.current.isDateInToday(event.start)
                            ? 0.6 : 1.0
                )
            }
            .padding(.vertical, 4)
        } else {
            let calendarColor = Color(event.calendar.color)
            HStack(alignment: .top, spacing: 5) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(calendarColor)
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(event.title).notchReadableText()
                            .font(.callout)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                            .lineLimit(showFullEventTitles ? nil : 2)
                        if isLive {
                            Text("进行中")
                                .harborFont(9, weight: .semibold)
                                .foregroundStyle(calendarColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(calendarColor.opacity(0.16), in: Capsule())
                                .fixedSize()
                        }
                    }

                    if let location = event.location, !location.isEmpty {
                        Text(location)
                            .font(.caption)
                            .foregroundColor(Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    if event.isAllDay {
                        Text("全天")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    } else {
                        Text(event.start, style: .time).notchReadableText()
                            .foregroundColor(.primary)
                            .monospacedDigit()
                        Text(event.end, style: .time)
                            .foregroundColor(Color.secondary)
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .frame(minWidth: 44, alignment: .trailing)
            }
            .padding(.vertical, 3)
            .opacity(isEndedToday ? 0.58 : 1.0)
        }
    }
}

struct ReminderToggle: View {
    @Binding var isOn: Bool
    var color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: {
            isOn.toggle()
        }) {
            ZStack {
                // Outer ring
                Circle()
                    .strokeBorder(color, lineWidth: 2)
                    .frame(width: 14, height: 14)
                // Inner fill
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .scaleEffect(isOn || reduceMotion ? 1 : 0.25)
                    .opacity(isOn ? 1 : 0)
                    .animation(reduceMotion ? nil : HarborMotion.bouncy, value: isOn)
                Circle()
                    .fill(Color.black.opacity(0.001))
                    .frame(width: 14, height: 14)
            }
        }
        .buttonStyle(NotchControlStyle())
        .padding(0)
        .accessibilityLabel(isOn ? "Mark as incomplete" : "Mark as complete")
    }
}

#Preview {
    CalendarView()
        .frame(width: 215, height: 130)
        .background(.black)
        .environmentObject(BoringViewModel())
}
