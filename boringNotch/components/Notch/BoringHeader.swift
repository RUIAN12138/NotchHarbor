//
//  BoringHeader.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 04/08/24.
//

import AppKit
import Defaults
import SwiftUI

enum NotchPage: Int, CaseIterable, Identifiable {
    case music, shelf, clipboard, agent, calendar

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .music: return "音乐"
        case .shelf: return "文件架"
        case .clipboard: return "剪贴板"
        case .agent: return "Agent 会话"
        case .calendar: return "日历"
        }
    }

    var assetName: String {
        switch self {
        case .music: return "NotchNavMusic"
        case .shelf: return "NotchNavShelf"
        case .clipboard: return "NotchNavClipboard"
        case .agent: return "NotchNavAgent"
        case .calendar: return "NotchNavCalendar"
        }
    }

    var symbolName: String {
        switch self {
        case .music: return "music.note"
        case .shelf: return "tray"
        case .clipboard: return "doc.on.clipboard"
        case .agent: return "terminal"
        case .calendar: return "calendar"
        }
    }

    static func available(shelfEnabled: Bool) -> [Self] {
        let allowed = allCases.filter { page in
            if page == .shelf { return shelfEnabled }
            return true
        }
        let hidden = Set(Defaults[.hiddenNotchPages])
        let visible = allowed.filter { !hidden.contains($0.rawValue) }
        // Never let the rail disappear, and never leave the rail pointing at a
        // page that is no longer in it.
        return visible.isEmpty ? Array(allowed.prefix(1)) : visible
    }

    func neighbor(step: Int, shelfEnabled: Bool) -> Self? {
        let pages = Self.available(shelfEnabled: shelfEnabled)
        guard let index = pages.firstIndex(of: self), (-1...1).contains(step), step != 0 else { return nil }
        let target = index + step
        return pages.indices.contains(target) ? pages[target] : nil
    }

    @MainActor
    static func selection(coordinator: BoringViewCoordinator, activities: UnifiedActivities) -> Self {
        if coordinator.currentView == .shelf { return .shelf }
        if coordinator.currentView == .clipboard { return .clipboard }
        if activities.showPanel { return .agent }
        if activities.showDashboard { return .calendar }
        return .music
    }

    @MainActor
    func activate(coordinator: BoringViewCoordinator, activities: UnifiedActivities) {
        HarborPageFlow.willSwitch(
            from: NotchPage.selection(coordinator: coordinator, activities: activities),
            to: self
        )
        switch self {
        case .music:
            coordinator.currentView = .home
            activities.showPanel = false
            activities.showDashboard = false
        case .shelf:
            coordinator.currentView = .shelf
            activities.showPanel = false
            activities.showDashboard = false
        case .clipboard:
            coordinator.currentView = .clipboard
            activities.showPanel = false
            activities.showDashboard = false
        case .agent:
            coordinator.currentView = .home
            activities.showPanel = true
            activities.showDashboard = false
        case .calendar:
            coordinator.currentView = .home
            activities.showPanel = false
            activities.showDashboard = true
        }
    }
}

/// Remembers which way the last page switch travelled. A page that slides in
/// from the side you came from is how a pager says "next" or "back" without a
/// label; without it every switch is a crossfade and the rail feels flat.
@MainActor
enum HarborPageFlow {
    private(set) static var step: Int = 0

    static func willSwitch(from previous: NotchPage?, to next: NotchPage) {
        guard let previous, previous != next else { step = 0; return }
        let pages = NotchPage.available(shelfEnabled: Defaults[.boringShelf])
        guard let from = pages.firstIndex(of: previous),
              let to = pages.firstIndex(of: next) else { step = 0; return }
        step = to > from ? 1 : -1
    }
}

struct BoringHeader: View {
    @HarborAccent private var harborAccent
    @Default(.showBatteryIndicator) private var showBatteryIndicator
    @Default(.settingsIconInNotch) private var settingsIconInNotch
    @ObservedObject var activities = UnifiedActivities.shared
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.boringShelf) private var shelfEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredDestination: NotchPage?
    @State private var showsTools = false
    @State private var detail: HarborToolDetail?
    /// Wheel paging keeps its own cursor so the capsule can travel while the
    /// page underneath stays put; the switch is committed only once the wheel
    /// goes quiet, which is what makes a fast flick feel like one gesture.
    @State private var wheelTarget: NotchPage?
    @State private var wheelAccumulator: CGFloat = 0
    @State private var wheelKnobStretch: CGFloat = 0
    @State private var wheelMonitor: Any?
    @State private var wheelInside = false
    @State private var wheelCommit: DispatchWorkItem?
    @State private var stretchResetTask: Task<Void, Never>?
    @State private var stretchPulseGeneration: UInt64 = 0
    var cameraClearanceWidth: CGFloat? = nil
    /// Expanded header row height, normally the physical notch height (32 pt).
    var headerHeight: CGFloat = 32
    var previewPage: Binding<NotchPage>?

    /// Hit target leaves top/bottom breathing room inside the header row so circular glass buttons are never clipped by the top screen edge.
    private var controlHitHeight: CGFloat {
        min(26, max(20, headerHeight - 6))
    }

    /// The glass fills the hit area. It used to be inset 3 pt top and bottom,
    /// which left a second, smaller outline inside every button: the glass
    /// never looked like it belonged to the control that was being clicked.
    private var controlCapsuleHeight: CGFloat {
        controlHitHeight
    }

    /// Shared label used by the camera preview and settings controls so both
    /// keep the same footprint and capsule treatment.
    private func controlLabel(_ systemName: String, weight: Font.Weight = .semibold) -> some View {
        ZStack {
            NotchControlSurface(shape: Capsule())
                .frame(width: 32, height: controlCapsuleHeight)
            HarborIcon(systemName: systemName)
                .harborFont(13, weight: weight)
        }
        .frame(width: 32, height: controlHitHeight)
        .contentShape(Rectangle())
    }

    /// Anchor the rail to the camera clearance. Switching to a wider page
    /// changes the empty space to its left, not the targets under the pointer.
    private var currentPage: NotchPage {
        wheelTarget
            ?? previewPage?.wrappedValue
            ?? NotchPage.selection(coordinator: coordinator, activities: activities)
    }

    private var availablePages: [NotchPage] {
        NotchPage.available(shelfEnabled: shelfEnabled)
    }

    /// A wheel notch moves one page; momentum is folded into the same
    /// accumulator so a fast flick can cross several pages in one push.
    private func stepWheel(by delta: CGFloat, inverted: Bool) {
        guard previewPage == nil else { return }
        let travel = inverted ? -delta : delta
        guard travel.isFinite, travel != 0 else { return }
        let nextAccumulator = wheelAccumulator + travel
        guard nextAccumulator.isFinite else { return }
        wheelAccumulator = nextAccumulator
        wheelKnobStretch = min(1, wheelKnobStretch + abs(travel) / 46)
        let pages = availablePages
        let anchor = wheelTarget ?? NotchPage.selection(coordinator: coordinator, activities: activities)
        guard let index = pages.firstIndex(of: anchor) else { return }
        let threshold: CGFloat = 18
        var cursor = index
        while abs(wheelAccumulator) >= threshold {
            let step = wheelAccumulator > 0 ? -1 : 1
            wheelAccumulator -= wheelAccumulator > 0 ? threshold : -threshold
            cursor = min(pages.count - 1, max(0, cursor + step))
        }
        guard pages.indices.contains(cursor) else { return }
        let target = pages[cursor]
        if target != wheelTarget {
            wheelTarget = target
            harborAnimate(HarborMotion.snappy) { hoveredDestination = target }
        }
        scheduleWheelCommit()
    }

    private func scheduleWheelCommit() {
        wheelCommit?.cancel()
        let work = DispatchWorkItem {
            commitWheelTarget()
        }
        wheelCommit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17, execute: work)
    }

    /// Runs once the wheel settles: only now does the page actually change.
    private func commitWheelTarget() {
        defer {
            if let target = wheelTarget, hoveredDestination == target { hoveredDestination = nil }
            wheelTarget = nil
            wheelAccumulator = 0
            harborAnimate(HarborMotion.snappy) { wheelKnobStretch = 0 }
        }
        guard let target = wheelTarget else { return }
        guard NotchPage.available(shelfEnabled: Defaults[.boringShelf]).contains(target) else { return }
        guard target != NotchPage.selection(coordinator: coordinator, activities: activities) else { return }
        target.activate(coordinator: coordinator, activities: activities)
        NotchSpotlightGuideController.shared.handleNavTap(target)
    }

    private func startWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard wheelInside else { return event }
            // Horizontal trackpad swipes already page; only take vertical wheels.
            guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return event }
            stepWheel(by: event.scrollingDeltaY, inverted: event.isDirectionInvertedFromDevice)
            return nil
        }
    }

    private func stopWheelMonitor() {
        if let monitor = wheelMonitor {
            NSEvent.removeMonitor(monitor)
            wheelMonitor = nil
        }
        wheelCommit?.cancel()
        wheelCommit = nil
        if wheelTarget != nil { commitWheelTarget() }
        wheelAccumulator = 0
        harborAnimate(HarborMotion.snappy) { wheelKnobStretch = 0 }
    }

    private var navBar: some View {
        GeometryReader { proxy in
            let destinations = availablePages
            // Three points between slots, not two: at a 17 pt slot the extra
            // point is the difference between "five icons in a row" and five
            // icons that each own a place. The slot shrinks to pay for it, and
            // the glyph is scaled off the slot rather than the header, so the
            // rail stays optically even on a 14" wing.
            let gap: CGFloat = 3
            let totalGap = CGFloat(max(0, destinations.count - 1)) * gap
            let slot = min(24, max(15, (proxy.size.width - totalGap) / CGFloat(max(1, destinations.count))))
            let hoveredIndex = hoveredDestination.flatMap { destinations.firstIndex(of: $0) }
            // Keep the capsule circular or slightly horizontal even on narrow
            // 5-icon wings so it never stretches into a tall vertical pill.
            let knobInset: CGFloat = slot <= 19 ? 0.5 : min(2.0, slot * 0.09)
            let knobWidth = max(14, slot - knobInset * 2)
            let knobHeight = min(18.5, controlCapsuleHeight - 1, knobWidth)

            ZStack(alignment: .leading) {
                if let index = destinations.firstIndex(of: currentPage) {
                    HarborGlassKnob(
                        width: knobWidth,
                        height: knobHeight,
                        stretch: wheelKnobStretch
                    )
                    .offset(x: CGFloat(index) * (slot + gap) + (slot - knobWidth) * 0.5)
                    .offset(y: vm.closedNotchSize.height > 0 ? 3 : 0)
                    // One spring for the whole travel, on the offset only: the
                    // capsule keeps its geometry and its rim is drawn once, so
                    // a page hop is a compositor move, not a re-render.
                    .animation(reduceMotion ? nil : HarborMotion.glide, value: currentPage)
                    .zIndex(0)
                }

                HStack(spacing: gap) {
                    ForEach(destinations) { destination in
                        let index = destinations.firstIndex(of: destination)
                        let adjacent = index.flatMap { index in hoveredIndex.map { abs($0 - index) == 1 } } ?? false
                        navButton(destination, width: slot, adjacentToHover: adjacent)
                            .frame(width: slot, height: controlHitHeight)
                            .zIndex(1)
                    }
                }
            }
            .frame(width: slot * CGFloat(destinations.count) + totalGap)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
            .onChange(of: currentPage) { _, _ in
                stretchResetTask?.cancel()
                stretchPulseGeneration &+= 1
                let generation = stretchPulseGeneration
                guard !reduceMotion else {
                    stretchResetTask = nil
                    wheelKnobStretch = 0
                    return
                }
                harborAnimate(HarborMotion.bouncy) { wheelKnobStretch = 0.85 }
                stretchResetTask = Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 130_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, stretchPulseGeneration == generation, !reduceMotion else { return }
                    stretchResetTask = nil
                    harborAnimate(HarborMotion.bouncy) { wheelKnobStretch = 0 }
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                guard reduced else { return }
                stretchResetTask?.cancel()
                stretchResetTask = nil
                stretchPulseGeneration &+= 1
                wheelKnobStretch = 0
            }
            .onHover { inside in
                wheelInside = inside
                if inside { startWheelMonitor() } else { stopWheelMonitor() }
            }
            .onDisappear {
                stretchResetTask?.cancel()
                stretchResetTask = nil
                stretchPulseGeneration &+= 1
                stopWheelMonitor()
            }
        }
        .frame(height: headerHeight)
    }

    private func navButton(_ destination: NotchPage, width: CGFloat, adjacentToHover: Bool) -> some View {
        let selected = currentPage == destination
        let hovered = hoveredDestination == destination
        let magnification: CGFloat = reduceMotion ? 0 : (hovered ? 1 : adjacentToHover ? 0.22 : 0)
        // 50% of the slot, capped: the glyph is never closer than 2 pt to the
        // capsule wall, which is what "spacing" actually means at this size.
        let iconSize = min(13, max(10, width * 0.50))
        let knobInset: CGFloat = width <= 19 ? 0.5 : min(2.0, width * 0.09)
        let capsuleW = max(14, width - knobInset * 2)
        let capsuleH = min(18.5, controlCapsuleHeight - 1, capsuleW)
        let palette = HarborPalette(scheme: colorScheme)

        return Button {
            if let previewPage {
                previewPage.wrappedValue = destination
            } else {
                destination.activate(coordinator: coordinator, activities: activities)
                NotchSpotlightGuideController.shared.handleNavTap(destination)
            }
        } label: {
            ZStack {
                NotchControlSurface(shape: Capsule(), isHovered: hovered)
                    .frame(width: capsuleW, height: capsuleH)
                    .opacity(hovered && !selected ? 1 : 0)
                    .animation(reduceMotion ? nil : HarborMotion.hover, value: hovered)
                    .accessibilityHidden(true)

                navGlyph(destination, size: iconSize, hovered: hovered)
                    // Three levels, not one opacity: resting icons sit on the
                    // secondary ink so the selected one has somewhere to rise to.
                    .foregroundStyle(selected ? palette.primary : (hovered ? palette.primary.opacity(0.94) : palette.secondary))
                    // A tight dark contact shadow only where dark ink meets
                    // light glass; a white halo behind a white glyph just
                    // smears it.
                    .shadow(color: colorScheme == .light ? Color.white.opacity(0.55) : .clear,
                            radius: selected ? 1.0 : 0,
                            x: 0, y: 0.5)

                if destination == .agent, activities.hasPendingAgentApprovals {
                    Circle().fill(.red).frame(width: 5, height: 5)
                        .offset(x: iconSize * 0.45, y: -iconSize * 0.38)
                        .accessibilityHidden(true)
                }
            }
            .scaleEffect(1 + magnification * 0.07, anchor: .center)
            .offset(y: vm.closedNotchSize.height > 0 ? 3 : 0)
            .allowsHitTesting(false)
            .frame(width: width, height: controlHitHeight)
            .background { Color.clear }
            .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .onHover { hovering in
            // Interruptible by construction: the spring keeps pointer velocity,
            // so leaving a control midway reverses from where it got to.
            withAnimation(reduceMotion ? nil : HarborMotion.hover) {
                if hovering { hoveredDestination = destination }
                else if hoveredDestination == destination { hoveredDestination = nil }
            }
        }
        .help(destination.title)
        .accessibilityLabel(destination.title)
        .accessibilityValue(destination == .agent && activities.hasPendingAgentApprovals ? "有待审批请求" : "")
        .accessibilityIdentifier(destination.assetName)
        .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : [])
    }

    @ViewBuilder
    private func navGlyph(_ destination: NotchPage, size: CGFloat, hovered: Bool) -> some View {
        // Unified monochrome SF Symbol shared identically with Floating Dock mode.
        Image(systemName: destination.symbolName)
            .font(.system(size: size, weight: hovered ? .bold : .semibold))
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .frame(width: size + 2, height: size + 2)
    }

    var body: some View {
        GeometryReader { proxy in
            let cameraWidth = min(proxy.size.width, (cameraClearanceWidth ?? vm.closedNotchSize.width) + (vm.usesSystemIslandTrigger ? 4 : 16))
            let wing = max(0, (proxy.size.width - cameraWidth) / 2)
            HStack(spacing: 0) {
                navBar
                    .frame(width: wing, alignment: .leading)
                Color.clear.frame(width: cameraWidth)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                tools(availableWidth: wing).frame(width: wing, alignment: .trailing)
            }
            .padding(.top, 3)
            .frame(height: headerHeight, alignment: .center)
        }
        .frame(height: headerHeight)
        .onChange(of: showsTools) { _, open in
            vm.isHeaderMenuActive = open
            if open { activities.refreshConnectedAirPods() }
        }
        .onChange(of: vm.notchState) { _, state in
            // Leaving the island collapses the bar with it, so the next visit
            // starts from the button instead of a bar nobody opened.
            guard state == .closed, showsTools else { return }
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) { showsTools = false }
            detail = nil
        }
        .onChange(of: coordinator.currentView) { _, _ in
            // Switching page is the "I'm done with the tools" signal; the bar
            // folds back into its button instead of hovering over the new page.
            if showsTools { toggleTools() }
        }
        .onDisappear { vm.isHeaderMenuActive = false }
    }

    private var batteryIndicator: some View {
        BoringBatteryView(
            batteryWidth: 23,
            isCharging: batteryModel.isCharging,
            isInLowPowerMode: batteryModel.isInLowPowerMode,
            isPluggedIn: batteryModel.isPluggedIn,
            levelBattery: batteryModel.levelBattery,
            maxCapacity: batteryModel.maxCapacity,
            timeToFullCharge: batteryModel.timeToFullCharge,
            isForNotification: false,
            compact: true
        )
    }

    private func tools(availableWidth: CGFloat) -> some View {
        let showsPin = previewPage == nil && !vm.compactAlertPresented
        let batteryInMenu = showsPin && showBatteryIndicator && availableWidth < 128
        // The row must never over-subscribe its wing: one slot for the pin,
        // one for the close button, 31 pt per tool. Whatever does not fit is
        // offered in the overflow popover instead of being drawn on top of its
        // neighbour.
        let items = toolsBarItems(batteryInMenu: batteryInMenu)
        // While the bar is open the pin steps aside: the wing is only ~96 pt on
        // a 14" (the camera bank eats the rest), and 32 pt of pin is exactly
        // one tool's worth of room. At least one tool always survives.
        let capacity = max(items.isEmpty ? 0 : 1, Int((availableWidth - 34) / 30))
        return HStack(spacing: 5) {
            if showsPin && !showsTools {
                HStack(spacing: 5) {
                    Button {
                        withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                            Defaults[.harborPresentationMode] = .floatingDock
                        }
                    } label: {
                        controlLabel("sidebar.right")
                            .foregroundStyle(Color.primary)
                    }
                    .buttonStyle(NotchControlStyle())
                    .help("切换为边缘浮窗")
                    .accessibilityLabel("切换为边缘浮窗")
                    .layoutPriority(1)

                    Button {
                        withAnimation(reduceMotion ? nil : HarborMotion.bouncy) {
                            vm.isPanelPinned.toggle()
                        }
                    } label: {
                        controlLabel(vm.isPanelPinned ? "pin.fill" : "pin")
                            .foregroundStyle(vm.isPanelPinned ? harborAccent : Color.primary)
                            .rotationEffect(.degrees(vm.isPanelPinned ? -20 : 0))
                            .contentTransition(.symbolEffect(.replace))
                            .animation(reduceMotion ? nil : HarborMotion.bouncy, value: vm.isPanelPinned)
                    }
                    .buttonStyle(NotchControlStyle())
                    .help(vm.isPanelPinned ? "取消固定" : "固定面板")
                    .accessibilityLabel(vm.isPanelPinned ? "取消固定面板" : "固定面板")
                    .accessibilityAddTraits(vm.isPanelPinned ? .isSelected : [])
                    .layoutPriority(1)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.78, anchor: .trailing)))
            }
            toolsCluster(items: Array(items.prefix(capacity)),
                         collapsedBattery: showBatteryIndicator && !batteryInMenu,
                         hasAnyTool: !items.isEmpty)
        }
        .foregroundStyle(.secondary)
        .frame(height: headerHeight, alignment: .center)
        .padding(.trailing, 6)
        // A tool appearing (AirPods connect, music starts) is a state change
        // like any other: the row re-flows on a spring instead of jumping.
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: items)
        .animation(reduceMotion ? nil : HarborMotion.morph, value: showsTools)
    }

    /// Everything the "•••" used to hide in a popover, in the order it earns
    /// its slot: the two things people reach for mid-task first, the rarely
    /// touched switches last, so a narrow header drops the cheap ones.
    private func toolsBarItems(batteryInMenu: Bool) -> [HarborToolItem] {
        var items: [HarborToolItem] = []
        if batteryInMenu || showBatteryIndicator { items.append(.battery) }
        if settingsIconInNotch { items.append(.settings) }
        if MusicManager.shared.bundleIdentifier?.isEmpty == false { items.append(.music) }
        if activities.connectedAirPods != nil { items.append(.airPods) }
        return items
    }

    /// The button *is* the menu: one capsule lives through both states and only
    /// its width changes, so the control grows out from under the pointer
    /// instead of a separate panel appearing next to it. Items arrive scaled
    /// from the trailing edge, 18 ms apart; both states are plain booleans, so
    /// a second tap halfway through reverses the growth from wherever it got
    /// to. Details hang off this one stable anchor rather than off the moving
    /// rows: a popover whose anchor is being inserted can close on the frame
    /// it was opened, which is exactly what "按了没反应" looks like.
    private func toolsCluster(items: [HarborToolItem],
                              collapsedBattery: Bool,
                              hasAnyTool: Bool) -> some View {
        // 28 pt per tool + 30 pt close, 2 pt of air between: two tools and the
        // close button come to 94 pt, which is what actually fits in the wing.
        let itemWidth: CGFloat = 28
        let closeWidth: CGFloat = 30
        let gap: CGFloat = 2
        // Widths are the sum the row actually lays out. The old numbers added
        // two extra gaps, so the capsule ran 4 pt past the keys at each end and
        // read as a frame drawn around a different button.
        let collapsedWidth = (collapsedBattery ? 55 + gap : 0) + closeWidth
        let expandedWidth = CGFloat(items.count) * (itemWidth + gap) + closeWidth
        return ZStack(alignment: .trailing) {
            NotchControlSurface(shape: Capsule())
                .frame(width: showsTools ? expandedWidth : collapsedWidth, height: controlCapsuleHeight)
            HStack(spacing: gap) {
                if showsTools {
                    ForEach(Array(items.enumerated()), id: \.element) { index, item in
                        toolButton(item)
                            .transition(.harborMorphItem(index: index))
                    }
                } else if collapsedBattery {
                    batteryIndicator
                }
                Button {
                    if hasAnyTool {
                        toggleTools()
                    } else {
                        detail = .overflow
                    }
                } label: {
                    ZStack {
                        Color.clear
                        HarborIcon(systemName: showsTools ? "xmark" : "ellipsis")
                            .harborFont(13, weight: .bold)
                            .rotationEffect(.degrees(showsTools ? 90 : 0))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .frame(width: closeWidth, height: controlHitHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotchControlStyle())
                .help(showsTools ? "收起" : "岛内菜单")
                .accessibilityLabel(showsTools ? "收起岛内菜单" : "岛内菜单")
            }
            .fixedSize()
        }
        .frame(height: controlHitHeight)
        .animation(reduceMotion ? nil : HarborMotion.morph, value: showsTools)
        // A single popover holding whatever panel is current, instead of an
        // item-keyed one: hopping from the overflow list to 电池 used to close
        // and reopen the popover, so the 172 pt list blinked out and a wider
        // panel appeared elsewhere. Same popover, swapped content.
        .popover(isPresented: toolDetailPresented, arrowEdge: .bottom) {
            detailPanel(detail ?? .overflow)
                .animation(reduceMotion ? nil : HarborMotion.smooth, value: detail)
        }
    }

    private var toolDetailPresented: Binding<Bool> {
        Binding(get: { detail != nil },
                set: { presented in if !presented { detail = nil } })
    }

    private func toggleTools() {
        withAnimation(reduceMotion ? nil : HarborMotion.morph) {
            showsTools.toggle()
        }
    }

    @ViewBuilder
    private func detailPanel(_ item: HarborToolDetail) -> some View {
        switch item {
        case .battery:
            BatteryMenuView(
                isPluggedIn: batteryModel.isPluggedIn,
                isCharging: batteryModel.isCharging,
                levelBattery: batteryModel.levelBattery,
                maxCapacity: batteryModel.maxCapacity,
                timeToFullCharge: batteryModel.timeToFullCharge,
                isInLowPowerMode: batteryModel.isInLowPowerMode,
                onDismiss: { detail = nil },
                compact: true
            )
        case .airPods:
            Group {
                if let device = activities.connectedAirPods {
                    AirPodsMenuDetails(device: device) { detail = nil }
                } else {
                    Text("没有连接的 AirPods")
                        .harborFont(11.5)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(NotchControlStyle())
            .harborFont(11.5, weight: .medium)
            .padding(11)
            .frame(width: 190, alignment: .leading)
            .harborPopoverChrome(fillsSurface: true)
        case .overflow:
            VStack(alignment: .leading, spacing: 2) {
                if showBatteryIndicator {
                    Button { detail = .battery } label: {
                        HarborLabel("电池", systemImage: "battery.100")
                            .harborFont(11.5, weight: .medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(NotchControlStyle())
                }
                if settingsIconInNotch {
                    Button { detail = nil; SettingsWindowController.shared.showWindow() } label: {
                        HarborLabel("打开设置", systemImage: "gear")
                            .harborFont(11.5, weight: .medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(NotchControlStyle())
                }
                if MusicManager.shared.bundleIdentifier?.isEmpty == false {
                    Button { detail = nil; MusicManager.shared.openMusicApp() } label: {
                        HarborLabel("打开播放应用", systemImage: "arrow.up.right.app")
                            .harborFont(11.5, weight: .medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(NotchControlStyle())
                }
                if activities.connectedAirPods != nil {
                    Button { detail = .airPods } label: {
                        HarborLabel("AirPods", systemImage: "airpods")
                            .harborFont(11.5, weight: .medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(NotchControlStyle())
                }
            }
            .padding(10)
            .frame(width: 172, alignment: .leading)
            .harborPopoverChrome(fillsSurface: true)
        }
    }

    @ViewBuilder
    private func toolButton(_ item: HarborToolItem) -> some View {
        switch item {
        case .battery:
            Button { detail = .battery } label: {
                ZStack {
                    Color.clear
                    // Glyph only: the percentage lives in the tooltip and the
                    // detail popover. A "100%" label inside a 30 pt slot was
                    // what pushed the row into the capsule beside it.
                    BatteryView(levelBattery: batteryModel.levelBattery,
                                isPluggedIn: batteryModel.isPluggedIn,
                                isCharging: batteryModel.isCharging,
                                isInLowPowerMode: batteryModel.isInLowPowerMode,
                                batteryWidth: 20,
                                isForNotification: false)
                        .fixedSize()
                }
                .frame(width: 28, height: controlHitHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(NotchControlStyle())
            .help("电池 \(Int(batteryModel.levelBattery))%")
            .accessibilityLabel("电池详情")
        case .settings:
            Button { toggleTools(); SettingsWindowController.shared.showWindow() } label: {
                toolGlyph("gear")
            }
            .buttonStyle(NotchControlStyle())
            .help("打开设置")
            .accessibilityLabel("打开设置")
        case .music:
            Button { toggleTools(); MusicManager.shared.openMusicApp() } label: {
                toolGlyph("arrow.up.right.app")
            }
            .buttonStyle(NotchControlStyle())
            .help("打开播放应用")
            .accessibilityLabel("打开播放应用")
        case .airPods:
            Button { detail = .airPods } label: {
                toolGlyph("airpods")
            }
            .buttonStyle(NotchControlStyle())
            .help("AirPods")
            .accessibilityLabel("AirPods")
        }
    }

    private func toolGlyph(_ systemName: String) -> some View {
        ZStack {
            Color.clear
            HarborIcon(systemName: systemName)
                .harborFont(13, weight: .semibold)
        }
        .frame(width: 28, height: controlHitHeight)
        .contentShape(Rectangle())
    }

}

enum HarborToolItem: Hashable {
    case battery, settings, music, airPods
}

/// Which detail panel is showing. Held by the header, not by the row, so the
/// popover's anchor survives the bar folding open and shut.
enum HarborToolDetail: String, Identifiable {
    case battery, airPods, overflow
    var id: String { rawValue }
}


/// The travelling page capsule, rebuilt as a small piece of liquid glass:
/// a lit top edge, a lit belly, a shaded underside and a specular meniscus that
/// brightens while the wheel is moving. Apple's own control keeps the same
/// three cues — rim highlights, inner refraction and a specular top — just
/// without the blur, because a 20 pt capsule over a black notch has nothing to
/// refract, and a blur on a layer that moves every frame costs the frame.
struct HarborGlassKnob: View {
    var width: CGFloat
    var height: CGFloat
    var stretch: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    private var knobs: CGFloat {
        reduceMotion ? 0 : min(1, max(0, stretch))
    }

    private var spec: HarborGlassSpec {
        HarborGlassSpec(reduceTransparency: reduceTransparency, contrast: contrast, dark: colorScheme == .dark)
    }

    var body: some View {
        glassCore
            .frame(width: width, height: height)
            // The wheel's momentum is expressed as a slight liquid stretch, not
            // as a scale of the whole capsule: 16% wider and 6% shallower is
            // enough to read as travelling, and small enough that the rim never
            // visibly thickens at the ends.
            .scaleEffect(x: 1 + knobs * 0.16, y: 1 - knobs * 0.06, anchor: .center)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// On 26 and later the capsule *is* Liquid Glass: Apple's own diffusion,
    /// darkened edge and specular, and it follows the system's transparency
    /// slider for free. The hand-mixed stack below only exists for older Macs.
    /// Either way the shared rim is drawn on top, so the specular weight is the
    /// same on both paths and matches every other glass surface in the shell.
    private var glassCore: some View {
        let shape = Capsule(style: .continuous)
        let dark = colorScheme == .dark
        return ZStack {
            if reduceTransparency {
                shape.fill(dark ? Color.white.opacity(0.22) : Color.black.opacity(0.12))
            } else if #available(macOS 26.0, *) {
                // A light tint keeps the glass readable on the notch's black panel:
                // untinted, the material samples black and reads as nothing.
                shape
                    .fill(.clear)
                    .glassEffect(.clear.tint(.white.opacity(dark ? 0.14 : 0.36)), in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
                shape.fill(
                    LinearGradient(
                        colors: [.white.opacity(spec.bodyTop), .white.opacity(spec.bodyBottom)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
            }

            // Belly shade: the underside of a glass bead is darker than its
            // waist. A fill, not a shadow — the compositor already has this.
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: Color.clear, location: 0.52),
                        .init(color: Color.black.opacity(spec.innerShade * 0.75), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            HarborLiquidRim(
                shape: shape,
                spec: spec,
                lineWidth: HarborMetrics.Stroke.rim,
                sheenBand: max(3, height * 0.44),
                // The meniscus lifts with the wheel: glass that is moving
                // catches more light, and that is the whole travel cue.
                sheenOpacity: spec.meniscus * (1 + Double(knobs) * 0.6) * (dark ? 1.15 : 1.0),
                contour: false
            )
        }
    }
}

/// The two symbols a page icon swaps between on hover: the line form at rest,
/// the heavier or opened form when the pointer is on it.
struct HarborNavSymbol {
    var rest: String
    var hover: String

    static func pair(for title: String) -> HarborNavSymbol {
        switch title {
        case "音乐": return HarborNavSymbol(rest: "music.note", hover: "music.note.list")
        case "文件架": return HarborNavSymbol(rest: "tray", hover: "tray.full")
        case "剪贴板": return HarborNavSymbol(rest: "doc.on.clipboard", hover: "doc.on.clipboard.fill")
        case "镜子": return HarborNavSymbol(rest: "web.camera", hover: "web.camera.fill")
        case "Agent 会话": return HarborNavSymbol(rest: "terminal", hover: "terminal.fill")
        case "日历": return HarborNavSymbol(rest: "calendar", hover: "calendar.badge.checkmark")
        default: return HarborNavSymbol(rest: "circle", hover: "circle.fill")
        }
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}
