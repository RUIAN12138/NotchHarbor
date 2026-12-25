//
//  SettingsView.swift
//  boringNotch
//
//  Created by Richard Kunkli on 07/08/2024.
//

import AppKit
import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import ServiceManagement
import Sparkle
import SwiftUI
import SwiftUIIntrospect

private enum HarborSettingsPage: String, CaseIterable {
    case appearance, general, agent, modules, advanced, about

    var title: LocalizedStringKey {
        switch self {
        case .appearance: "外观与形态"
        case .general: "通用与交互"
        case .agent: "智能助手"
        case .modules: "功能模块"
        case .advanced: "高级与快捷键"
        case .about: "关于"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .appearance: "实时调整刘海、边缘浮窗与液态玻璃材质"
        case .general: "菜单栏、显示器、手势与天气设置"
        case .agent: "审批、任务提醒、Agent 额度与快捷回复"
        case .modules: "媒体播放、文件架、日历与设备提醒"
        case .advanced: "快捷键、强调色与系统窗口行为"
        case .about: "版本信息、自动更新与权限引导"
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "circle.lefthalf.filled"
        case .general: "slider.horizontal.3"
        case .agent: "terminal"
        case .modules: "square.grid.2x2"
        case .advanced: "command"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @Default(.settingsLanguage) private var settingsLanguage
    @Default(.harborPresentationMode) private var presentationMode
    @Default(.appAppearance) private var appAppearance
    @ObservedObject var previewSession = SettingsPreviewSession()
    @ObservedObject private var stageSpotlight = HarborStageSpotlightController.shared
    @State private var spotlightTargets: [HarborStageSpotlightStep: HarborSpotlightTargetAnchor] = [:]
    @State private var page: HarborSettingsPage = .appearance
    @State private var pageStep: Int = 1
    @State private var hoveredPage: HarborSettingsPage?
    @Namespace private var sidebarSelection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var updaterController: SPUStandardUpdaterController? = nil
    var onLanguageChanged: (String) -> Void = { _ in }

    private var effectiveScheme: ColorScheme { appAppearance.colorScheme ?? colorScheme }
    private var isDark: Bool { effectiveScheme == .dark }
    private var panelPaper: Color { Color(white: isDark ? 0.085 : 0.985) }
    private var sidebarPaper: Color { Color(white: isDark ? 0.12 : 0.942) }
    private var monochromeInk: Color { isDark ? .white : .black }
    private var reverseInk: Color { isDark ? .black : .white }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 184)
                .background {
                    Rectangle()
                        .fill(
                            isDark
                                ? Color(white: 0.095).opacity(0.46)
                                : Color(white: 0.95).opacity(0.68)
                        )
                        .ignoresSafeArea()
                }
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(monochromeInk.opacity(isDark ? 0.11 : 0.08))
                        .frame(width: 0.75)
                }

            VStack(alignment: .leading, spacing: 0) {
                heading
                if page == .appearance {
                    HarborAppearancePreviewStage(liveModel: previewSession.liveModel)
                        .harborSpotlightTarget(.livePreview, cornerRadius: 16)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
                }
                ZStack {
                    pageContent
                        .id(page)
                        .transition(pagePushTransition)
                }
                .toggleStyle(HarborIOSToggleStyle())
                .scrollContentBackground(.hidden)
                .formStyle(.grouped)
                .environment(\.defaultMinListRowHeight, 34)
                .contentMargins(.top, 6, for: .scrollContent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: page)
            .padding(.top, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                Rectangle()
                    .fill(
                        isDark
                            ? Color(white: 0.08).opacity(0.76)
                            : Color(white: 0.992).opacity(0.88)
                    )
                    .ignoresSafeArea()
            }
        }
        .background {
            HarborSettingsGlassBackdrop(
                isDark: isDark,
                fallbackColor: panelPaper
            )
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, effectiveScheme)
        .preferredColorScheme(appAppearance.colorScheme)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: effectiveScheme)
        .coordinateSpace(name: HarborStageSpotlightSpace.name)
        .onPreferenceChange(HarborSpotlightTargetKey.self) { targets in
            if spotlightTargets != targets { spotlightTargets = targets }
        }
        .overlay {
            if stageSpotlight.isActive {
                HarborStageSpotlightOverlay(targets: spotlightTargets, controller: stageSpotlight)
                    .zIndex(99)
            }
        }
        .onChange(of: stageSpotlight.isActive, initial: true) { _, active in
            if active && page != .appearance {
                page = .appearance
            }
        }
        .frame(minWidth: 780, idealWidth: 920, maxWidth: .infinity, minHeight: 540, idealHeight: 700, maxHeight: .infinity)
        .background {
            if reduceTransparency {
                panelPaper.ignoresSafeArea()
            }
        }
        .buttonStyle(HarborSystemButtonStyle(.automatic))
        .environment(\.locale, Locale(identifier: settingsLanguage))
        .tint(monochromeInk)
        .onChange(of: settingsLanguage, initial: true) { _, language in onLanguageChanged(language) }
        .onAppear {
            if AgentQuotaPreferences.pendingOpenAddSheet && page != .agent {
                page = .agent
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAgentQuotaAddSheet)) { _ in
            if page != .agent {
                page = .agent
            }
        }
    }

    private var pagePushTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let step = CGFloat(pageStep)
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(x: step * 18))
                .combined(with: .scale(scale: 0.992, anchor: .top)),
            removal: .opacity
                .combined(with: .offset(x: -step * 8))
        )
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.primary.opacity(0.16), .primary.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(.primary.opacity(0.16), lineWidth: 0.7)
                        )
                    HarborIcon(systemName: "rectangle.topthird.inset.filled")
                        .harborFont(14, weight: .semibold)
                }
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Notch Harbor")
                        .harborFont(14.5, weight: .bold)
                        .lineLimit(1)
                    Text(presentationMode == .floatingDock ? "边缘浮窗 · 原生灵动岛" : "刘海形态 · 液态玻璃")
                        .harborFont(9.5, weight: .medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .id(presentationMode)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 3)))
                        .animation(reduceMotion ? nil : HarborMotion.snappy, value: presentationMode)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 34)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    pageGroup("核心", [.appearance, .general, .agent])
                    pageGroup("扩展与系统", [.modules, .advanced, .about])
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.never)

            Spacer(minLength: 4)

            VStack(spacing: 6) {
                Picker("语言", selection: $settingsLanguage) {
                    Text(verbatim: "中文").tag("zh-Hans")
                    Text(verbatim: "EN").tag("en")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)

                Button {
                    NSApp.terminate(nil)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("退出应用")
                            .harborFont(11.5, weight: .medium)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings")
    }

    private func pageGroup(_ title: LocalizedStringKey, _ items: [HarborSettingsPage]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .harborFont(10, weight: .semibold)
                .foregroundStyle(.secondary)
                .padding(.leading, 11)
                .padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            ForEach(items, id: \.self) { item in
                Button {
                    guard item != page else { return }
                    let order = HarborSettingsPage.allCases
                    if let from = order.firstIndex(of: page), let to = order.firstIndex(of: item) {
                        pageStep = to > from ? 1 : -1
                    }
                    withAnimation(reduceMotion ? nil : HarborMotion.glide) { page = item }
                } label: {
                    HStack(spacing: 10) {
                        HarborIcon(systemName: item.symbol, hovered: hoveredPage == item)
                            .harborFont(15, weight: .semibold)
                            .frame(width: 22)
                        Text(item.title).harborFont(14, weight: item == page ? .semibold : .medium)
                        Spacer(minLength: 4)
                    }
                    .foregroundStyle(item == page ? reverseInk : monochromeInk)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 10)
                        if item == page {
                            shape.fill(monochromeInk)
                                .matchedGeometryEffect(id: "selected-page", in: sidebarSelection,
                                                       properties: .position)
                        } else if hoveredPage == item {
                            shape.fill(.primary.opacity(0.075))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(HarborSettingsPressStyle())
                .conditionalModifier(item == .agent) { button in
                    button.harborSpotlightTarget(.agentSidebar, cornerRadius: 10)
                }
                .accessibilityAddTraits(item == page ? .isSelected : [])
                .accessibilityIdentifier("harbor-settings-\(item.rawValue)")
                .onHover { inside in
                    withAnimation(reduceMotion ? nil : HarborMotion.quick) {
                        if inside { hoveredPage = item }
                        else if hoveredPage == item { hoveredPage = nil }
                    }
                }
            }
        }
    }

    private var heading: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 9) {
                HarborIcon(systemName: page.symbol)
                    .harborFont(20, weight: .semibold)
                    .foregroundStyle(.secondary)
                Text(page.title)
                    .harborFont(24, weight: .bold)
                    .accessibilityAddTraits(.isHeader)
            }
            .id(page)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: CGFloat(pageStep) * 8)))
            Spacer()
            if page == .appearance {
                Picker("主界面形态", selection: $presentationMode) {
                    ForEach(HarborPresentationMode.allCases, id: \.rawValue) { mode in
                        Label(mode.displayName, systemImage: mode == .notch ? "dock.rectangle" : "sidebar.left")
                            .tag(mode)
                    }
                }
                .labelsHidden()
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .trailing)))
                .pickerStyle(.segmented)
                .frame(width: 190)
                .harborSpotlightTarget(.modeSwitcher, cornerRadius: 8)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .appearance: Appearance()
        case .general: GeneralSettings()
        case .agent: AgentSuggestionSettings()
        case .modules: ModulesSettingsView()
        case .advanced: AdvancedAndShortcutsView()
        case .about: About(updaterController: updaterController)
        }
    }
}

/// 设置页克制磨砂玻璃底板：
/// 整窗共用单层 macOS 26 .regular 磨砂玻璃（避免分栏接缝），不随外部通透度滑块剧烈变动，
/// 保持设置项的冷静清晰。
private struct HarborSettingsGlassBackdrop: View {
    let isDark: Bool
    let fallbackColor: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            fallbackColor
        } else {
            ZStack {
                if #available(macOS 26.0, *) {
                    if isDark {
                        Color.clear
                            .glassEffect(
                                .regular.tint(Color(white: 0.065).opacity(0.38)),
                                in: Rectangle()
                            )
                    } else {
                        Color.clear
                            .glassEffect(
                                .regular.tint(Color.white.opacity(0.38)),
                                in: Rectangle()
                            )
                    }
                } else {
                    HarborVisualEffectBackdrop(material: .underWindowBackground)
                }

                // 顶部极轻光学斜切高光，点到为止地呼应磨砂边缘质感
                LinearGradient(
                    stops: [
                        .init(
                            color: Color.white.opacity(isDark ? 0.07 : 0.28),
                            location: 0.0
                        ),
                        .init(color: .clear, location: 0.06),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .allowsHitTesting(false)
        }
    }
}

private struct HarborSettingsPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HarborPressEnvelope(pressed: configuration.isPressed) {
            configuration.label
                .harborButtonMotion(pressed: configuration.isPressed, pressedScale: 0.97)
        }
    }
}

enum HarborLoginItem {
    static let managedKey = "harborManagedLoginEnabled"
    private static let installationKey = "harborManagedLoginInstallation"

    // The local installer starts the sandboxed app with this argument. A DMG
    // install has no LaunchAgent, so leave it on SMAppService. Scope the marker
    // to this copy, including subsequent manual launches from Applications.
    static func acceptsLaunch(arguments: [String] = CommandLine.arguments,
                              bundle: Bundle = .main, preferences: UserDefaults = .standard) -> Bool {
        guard arguments.contains("--background-login") else { return true }
        if preferences.string(forKey: installationKey) != bundle.bundlePath {
            preferences.set(bundle.bundlePath, forKey: installationKey)
        }
        return preferences.object(forKey: managedKey) as? Bool ?? true
    }

    static func usesManagedLogin(bundle: Bundle = .main, preferences: UserDefaults = .standard) -> Bool {
        bundle.object(forInfoDictionaryKey: "HarborManagedLoginItem") as? Bool == true
            || preferences.string(forKey: installationKey) == bundle.bundlePath
    }
}

private struct HarborLoginItemControls: View {
    @AppStorage(HarborLoginItem.managedKey) private var managed = true
    @State private var status = SMAppService.mainApp.status
    @State private var failed = false

    var body: some View {
        Toggle("Launch at login", isOn: Binding(
            get: { status == .enabled || (HarborLoginItem.usesManagedLogin() && managed) },
            set: { setEnabled($0) }
        ))
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        if status == .requiresApproval && !HarborLoginItem.usesManagedLogin() {
            Button("Review login item in System Settings") { SMAppService.openSystemSettingsLoginItems() }
        } else if failed {
            Text("Could not change login item.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func refresh() { status = SMAppService.mainApp.status }

    private func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        failed = false
        do {
            if HarborLoginItem.usesManagedLogin() {
                // Honor a previous native registration when the user turns off
                // login. Never create a second launch route on a managed copy.
                if !enabled, service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
                managed = enabled
            } else if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            failed = true
        }
        refresh()
    }
}

struct GeneralSettings: View {
    @HarborAccent private var harborAccent
    @AppStorage(HarborMenuMetric.key) private var menuMetric: HarborMenuMetric = .quota
    @AppStorage(HarborWaveMetric.key) private var waveMetric: HarborWaveMetric = .cpu
    @Default(.menubarIcon) private var showsMenuIcon
    @Default(.harborPresentationMode) private var presentationMode
    private struct DisplayEntry: Identifiable, Equatable {
        let uuid: String
        let name: String
        let isPrimary: Bool
        let isNotched: Bool
        let resolution: String
        var id: String { uuid }
    }

    @State private var screens: [DisplayEntry] = GeneralSettings.readDisplayEntries()
    @State private var screensHaveSeparateSpaces: Bool = NSScreen.screensHaveSeparateSpaces
    @ObservedObject var coordinator = BoringViewCoordinator.shared

    @Default(.minimumHoverDuration) var minimumHoverDuration
    @Default(.notchWeatherCity) private var notchWeatherCity
    @Default(.showIslandSideActivities) private var showIslandSideActivities
    @Default(.expandNotchForAlerts) private var expandNotchForAlerts
    @State private var weatherCityInput = ""
    @State private var weatherCitySaved = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Default(.gestureSensitivity) var gestureSensitivity
    @Default(.nonNotchHeight) var nonNotchHeight
    @Default(.nonNotchHeightMode) var nonNotchHeightMode
    @Default(.notchHeight) var notchHeight
    @Default(.notchHeightMode) var notchHeightMode
    @Default(.showOnAllDisplays) var showOnAllDisplays
    @Default(.floatingDockScreenUUID) private var dockScreenUUID

    private var preferredUUID: String? {
        presentationMode == .floatingDock ? dockScreenUUID : coordinator.preferredScreenUUID
    }

    private static func readDisplayEntries() -> [DisplayEntry] {
        NSScreen.screens.enumerated().compactMap { index, screen in
            guard let uuid = screen.displayUUID else { return nil }
            let trimmed = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            return DisplayEntry(
                uuid: uuid,
                name: trimmed.isEmpty ? "显示器 \(index + 1)" : trimmed,
                isPrimary: index == 0,
                isNotched: screen.hasNotch,
                resolution: screen.logicalResolutionLabel
            )
        }
    }

    private func displayLabel(for entry: DisplayEntry) -> String {
        guard screens.count > 1 else { return entry.name }
        var tags: [String] = []
        if entry.isPrimary { tags.append("主屏") }
        if entry.isNotched { tags.append("刘海") }
        let hasDuplicateName = screens.filter { $0.name == entry.name }.count > 1
        if hasDuplicateName || !entry.isPrimary {
            tags.append(entry.resolution)
        }
        return tags.isEmpty ? entry.name : "\(entry.name)（\(tags.joined(separator: " · "))）"
    }

    private var defaultDisplayLabel: String {
        if screens.count > 1, let primary = screens.first(where: \.isPrimary) {
            return "跟随主显示器（\(primary.name)）"
        }
        return "主显示器"
    }

    private func reloadScreens() {
        // Opening Settings must not replace the UUID of a disconnected display.
        screens = Self.readDisplayEntries()
        screensHaveSeparateSpaces = NSScreen.screensHaveSeparateSpaces
    }

    @Default(.enableGestures) var enableGestures
    @Default(.openNotchOnHover) var openNotchOnHover
    

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .menubarIcon) {
                    Text("Show menu bar icon")
                }
                Picker("菜单栏图标", selection: $menuMetric) {
                    ForEach(HarborMenuMetric.allCases, id: \.self) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!showsMenuIcon)
                if menuMetric == .wave {
                    Picker("菜单栏波形", selection: $waveMetric) {
                        ForEach(HarborWaveMetric.allCases) { metric in
                            Text(metric.title).tag(metric)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(!showsMenuIcon)
                    HarborWavePreviewRow(selection: waveMetric)
                        .disabled(!showsMenuIcon)
                    Text("菜单栏显示最近两分钟的走势与当前读数，只在选中波形时采样。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HarborLoginItemControls()
                if presentationMode == .notch {
                    Defaults.Toggle(key: .showOnAllDisplays) {
                        Text("Show on all displays")
                    }
                }
                Picker("Preferred display", selection: Binding<String>(
                    get: { preferredUUID ?? "" },
                    set: { value in
                        let uuid = value.isEmpty ? nil : value
                        if presentationMode == .floatingDock {
                            dockScreenUUID = uuid
                        } else {
                            coordinator.preferredScreenUUID = uuid
                        }
                    }
                )) {
                    if presentationMode == .floatingDock || preferredUUID == nil {
                        Text(defaultDisplayLabel).tag("")
                    }
                    if let preferredUUID, !screens.contains(where: { $0.uuid == preferredUUID }) {
                        Text("所选显示器已断开").tag(preferredUUID).disabled(true)
                    }
                    ForEach(screens) { screen in
                        Text(displayLabel(for: screen)).tag(screen.uuid)
                    }
                }
                .onAppear(perform: reloadScreens)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                    reloadScreens()
                }
                .disabled(presentationMode == .notch && showOnAllDisplays)

                if presentationMode == .notch {
                    Defaults.Toggle(key: .automaticallySwitchDisplay) {
                        Text("Automatically switch displays")
                    }
                    .disabled(showOnAllDisplays)
                }
            } header: {
                HarborSectionHeader("System features")
            }

            Section {
                HStack {
                    Image(systemName: "cloud.sun")
                        .foregroundStyle(.secondary)
                    TextField("天气城市（例如：北京）", text: $weatherCityInput)
                        .onSubmit(saveWeatherCity)
                    Button(action: saveWeatherCity) {
                        Label(weatherCitySaved ? "已保存" : "保存", systemImage: weatherCitySaved ? "checkmark.circle.fill" : "checkmark")
                    }
                    .disabled(weatherCityInput.trimmingCharacters(in: .whitespacesAndNewlines) == notchWeatherCity && !weatherCitySaved)
                }
                .onAppear { weatherCityInput = notchWeatherCity }
                Defaults.Toggle(key: .notchWeatherWarningPopups) {
                    Label("气象预警弹窗提醒", systemImage: "exclamationmark.triangle")
                }
                .help("关闭后不再主动弹出气象预警提醒，但仍可在天气/日历卡片中查看当前预警。")
                Defaults.Toggle(key: .clipboardHistoryEnabled) {
                    Label("剪贴板历史", systemImage: "doc.on.clipboard")
                }
            } header: {
                HarborSectionHeader("天气与剪贴板")
            }

            if presentationMode == .notch {
                Section {
                    Picker(
                        selection: $notchHeightMode,
                        label:
                            Label("刘海屏高度", systemImage: "rectangle.topthird.inset.filled")
                    ) {
                        Text("匹配物理刘海").tag(WindowHeightMode.matchRealNotchSize)
                        Text("匹配菜单栏").tag(WindowHeightMode.matchMenuBar)
                        Text("自定义").tag(WindowHeightMode.custom)
                    }
                    if notchHeightMode == .custom {
                        Slider(value: $notchHeight, in: 15...45, step: 1) {
                            Text("\(notchHeight, specifier: "%.0f") pt")
                        }
                    }
                    Picker(selection: $nonNotchHeightMode, label: Label("非刘海屏高度", systemImage: "display")) {
                        Text("匹配菜单栏").tag(WindowHeightMode.matchMenuBar)
                        Text("标准 32 pt").tag(WindowHeightMode.matchRealNotchSize)
                        Text("自定义").tag(WindowHeightMode.custom)
                    }
                    if nonNotchHeightMode == .matchMenuBar && !screensHaveSeparateSpaces && screens.contains(where: { !$0.isNotched }) {
                        Text("当前已关闭「显示器具有单独的空间」，外接副屏无菜单栏时将自动回退为 \(max(24, Int(nonNotchHeight.rounded()))) pt。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if nonNotchHeightMode == .custom {
                        Slider(value: $nonNotchHeight, in: 0...40, step: 1) {
                            Text("\(nonNotchHeight, specifier: "%.0f") pt")
                        }
                    }
                } header: {
                    HarborSectionHeader("刘海尺寸")
                }

                NotchBehaviour()
                gestureControls()
            }

        }
        .accentColor(harborAccent)
        .navigationTitle("General")
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: menuMetric)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: notchHeightMode)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: nonNotchHeightMode)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: openNotchOnHover)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: enableGestures)
    }

    private func saveWeatherCity() {
        notchWeatherCity = weatherCityInput.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(reduceMotion ? nil : HarborMotion.quick) {
            weatherCitySaved = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation(reduceMotion ? nil : HarborMotion.quick) {
                weatherCitySaved = false
            }
        }
    }

    @ViewBuilder
    func gestureControls() -> some View {
        Section {
            Defaults.Toggle(key: .enableGestures) {
                Text("Enable gestures")
            }
            if enableGestures {
                Defaults.Toggle(key: .closeGestureEnabled) {
                    Text("Close gesture")
                }
                Slider(value: $gestureSensitivity, in: 100...300, step: 100) {
                    HStack {
                        Text("Gesture sensitivity")
                        Spacer()
                        Text(LocalizedStringKey(
                            Defaults[.gestureSensitivity] == 100
                                ? "High" : Defaults[.gestureSensitivity] == 200 ? "Medium" : "Low"
                        ))
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            HStack {
                HarborSectionHeader("Gesture control")
                customBadge(text: "Beta")
            }
        }
    }

    @ViewBuilder
    func NotchBehaviour() -> some View {
        Section {
            Defaults.Toggle(key: .showIslandSideActivities) {
                Text("显示刘海两侧的小灵动岛")
            }
            .help("显示音乐封面与波形、复制回执、Agent 和耳机状态。")

            Defaults.Toggle(key: .openNotchOnHover) {
                Text("Open notch on hover")
            }
            Defaults.Toggle(key: .enableHaptics) {
                    Text("Enable haptic feedback")
            }
            Toggle("Remember last notch page", isOn: $coordinator.openLastTabByDefault)
                .help("Resume the last page when opening the notch")
            if showIslandSideActivities {
                Picker("Agent 提问与审批提醒", selection: $expandNotchForAlerts) {
                    Text("刘海两侧").tag(false)
                    Text("弹出提醒").tag(true)
                }
            } else {
                LabeledContent("Agent 提问与审批提醒", value: String(localized: "弹出提醒"))
            }

            if openNotchOnHover {
                Slider(value: $minimumHoverDuration, in: 0...0.6, step: 0.05) {
                    HStack {
                        Text("Hover delay")
                        Spacer()
                        Text("\(minimumHoverDuration, specifier: "%.2f")s")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            HarborSectionHeader("Notch behavior")
        }
    }
}

struct Charge: View {
    @HarborAccent private var harborAccent
    @Default(.showBatteryIndicator) private var showBatteryIndicator

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .showBatteryIndicator) {
                    Text("Show battery indicator")
                }
            } header: {
                HarborSectionHeader("General")
            }
            Section {
                Defaults.Toggle(key: .showBatteryPercentage) {
                    Text("Show battery percentage")
                }
                Defaults.Toggle(key: .showPowerStatusIcons) {
                    Text("Show power status icons")
                }
            } header: {
                HarborSectionHeader("Battery Information")
            }
            .disabled(!showBatteryIndicator)
        }
        .accentColor(harborAccent)
        .navigationTitle("Battery")
    }
}

//struct Downloads: View {
//    @Default(.selectedDownloadIndicatorStyle) var selectedDownloadIndicatorStyle
//    @Default(.selectedDownloadIconStyle) var selectedDownloadIconStyle
//    var body: some View {
//        Form {
//            warningBadge("We don't support downloads yet", "It will be supported later on.")
//            Section {
//                Defaults.Toggle(key: .enableDownloadListener) {
//                    Text("Show download progress")
//                }
//                    .disabled(true)
//                Defaults.Toggle(key: .enableSafariDownloads) {
//                    Text("Enable Safari Downloads")
//                }
//                    .disabled(!Defaults[.enableDownloadListener])
//                Picker("Download indicator style", selection: $selectedDownloadIndicatorStyle) {
//                    Text("Progress bar")
//                        .tag(DownloadIndicatorStyle.progress)
//                    Text("Percentage")
//                        .tag(DownloadIndicatorStyle.percentage)
//                }
//                Picker("Download icon style", selection: $selectedDownloadIconStyle) {
//                    Text("Only app icon")
//                        .tag(DownloadIconStyle.onlyAppIcon)
//                    Text("Only download icon")
//                        .tag(DownloadIconStyle.onlyIcon)
//                    Text("Both")
//                        .tag(DownloadIconStyle.iconAndAppIcon)
//                }
//
//            } header: {
//                HStack {
//                    Text("Download indicators")
//                    comingSoonTag()
//                }
//            }
//            Section {
//                List {
//                    ForEach([].indices, id: \.self) { index in
//                        Text("\(index)")
//                    }
//                }
//                .frame(minHeight: 96)
//                .overlay {
//                    if true {
//                        Text("No excluded apps")
//                            .foregroundStyle(Color(.secondaryLabelColor))
//                    }
//                }
//                .actionBar(padding: 0) {
//                    Group {
//                        Button {
//                        } label: {
//                            Image(systemName: "plus")
//                                .frame(width: 25, height: 16, alignment: .center)
//                                .contentShape(Rectangle())
//                                .foregroundStyle(.secondary)
//                        }
//
//                        Divider()
//                        Button {
//                        } label: {
//                            Image(systemName: "minus")
//                                .frame(width: 20, height: 16, alignment: .center)
//                                .contentShape(Rectangle())
//                                .foregroundStyle(.secondary)
//                        }
//                    }
//                }
//            } header: {
//                HStack(spacing: 4) {
//                    Text("Exclude apps")
//                    comingSoonTag()
//                }
//            }
//        }
//        .navigationTitle("Downloads")
//    }
//}

struct HUD: View {
    @HarborAccent private var harborAccent
    @ObservedObject private var activities = UnifiedActivities.shared

    var body: some View {
        Form {
            Section {
                Toggle("AirPods 开盖提示", isOn: $activities.lidDetectionEnabled)
                Text(LocalizedStringKey(activities.lidDetectionStatus))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                HarborSectionHeader("AirPods")
            }
        }
        .accentColor(harborAccent)
        .navigationTitle("Device alerts")
    }
}

struct Media: View {
    @HarborAccent private var harborAccent
    @Default(.lyricLineCount) private var lyricLineCount
    @Default(.musicPageExtraHeight) private var musicPageExtraHeight
    @AppStorage(MusicSpectrumSignal.enabledKey) private var audioSpectrumEnabled = true
    @Default(.waitInterval) var waitInterval
    @Default(.mediaController) var mediaController
    @ObservedObject private var musicManager = MusicManager.shared
    @Default(.hideNotchOption) var hideNotchOption

    @Default(.enableLyrics) var enableLyrics

    var body: some View {
        Form {
            Section {
                Picker("Music Source", selection: Binding(
                    get: { mediaController == .nowPlaying && musicManager.isNowPlayingDeprecated ? .appleMusic : mediaController },
                    set: { mediaController = $0 }
                )) {
                    ForEach(availableMediaControllers) { controller in
                        Text(LocalizedStringKey(controller.rawValue)).tag(controller)
                    }
                }
            } header: {
                HarborSectionHeader("Media Source")
            } footer: {
                if musicManager.isNowPlayingDeprecated {
                    HStack {
                        Text("YouTube Music requires this third-party app to be installed: ")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                        Link(
                            "https://github.com/pear-devs/pear-desktop",
                            destination: URL(string: "https://github.com/pear-devs/pear-desktop")!
                        )
                        .font(.caption)
                        .foregroundColor(.blue)  // Ensures it's visibly a link
                    }
                } else {
                    Text(
                        "'Now Playing' was the only option on previous versions and works with all media apps."
                    )
                    .foregroundStyle(.secondary)
                    .font(.caption)
                }
            }
            
            Section {
                HStack {
                    Stepper(value: $waitInterval, in: 0...60, step: 5) {
                        HStack {
                            Text("Media inactivity timeout")
                            Spacer()
                            Text("\(waitInterval, specifier: "%.0f") seconds")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Picker(
                    selection: $hideNotchOption,
                    label:
                        HStack {
                            Text("Full screen behavior")
                            customBadge(text: "Beta")
                        }
                ) {
                    Text("Hide for all apps").tag(HideNotchOption.always)
                    Text("Hide for media app only").tag(
                        HideNotchOption.nowPlayingOnly)
                    Text("Never hide").tag(HideNotchOption.never)
                }
            } header: {
                HarborSectionHeader("Media playback")
            }
            
            if #available(macOS 14.4, *) {
                Section {
                    Toggle("底部呼吸光跟随音乐", isOn: $audioSpectrumEnabled)
                }
            }

            Section {
                MusicSlotConfigurationView()
                Defaults.Toggle(key: .enableLyrics) {
                    Text("Show lyrics in music panel")
                }
                Picker("灵动岛歌词行数", selection: $lyricLineCount) {
                    Text("当前一句").tag(1)
                    Text("当前与下一句").tag(2)
                }
                .disabled(!enableLyrics)
                Slider(value: $musicPageExtraHeight, in: 0...80, step: 4) {
                    Text("音乐页面高度 · +\(Int(musicPageExtraHeight))")
                }
            } header: {
                HarborSectionHeader("Media controls")
            }
        }
        .accentColor(harborAccent)
        .navigationTitle("Media")
    }

    // Only show controller options that are available on this macOS version
    private var availableMediaControllers: [MediaControllerType] {
        if musicManager.isNowPlayingDeprecated {
            return MediaControllerType.allCases.filter { $0 != .nowPlaying }
        } else {
            return MediaControllerType.allCases
        }
    }
}

struct CalendarSettings: View {
    @ObservedObject private var calendarManager = CalendarManager.shared
    @Default(.notchCalendarAlerts) private var calendarAlerts
    @Default(.notchCalendarAlertLeadMinutes) private var alertLeadMinutes

    var body: some View {
        Form {
            Section("日程提醒") {
                Toggle(isOn: $calendarAlerts) {
                    HarborLabel("在灵动岛弹出提醒", systemImage: "bell.badge")
                }
                Group {
                    leadToggle("提前一天", lead: .oneDay)
                    leadToggle("提前半小时", lead: .halfHour)
                    leadToggle("提前十分钟", lead: .tenMinutes)
                }
                .disabled(!calendarAlerts)

                LabeledContent {
                    Button("预览弹窗") {
                        UnifiedActivities.shared.showCalendarAlert(
                            id: "preview-" + UUID().uuidString,
                            title: String(localized: "日程提醒预览"),
                            date: Date().addingTimeInterval(600)
                        )
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                } label: {
                    Text("提醒事项到期时提示")
                        .foregroundStyle(.secondary)
                }
            }
            Section("日历显示") {
                Defaults.Toggle(key: .hideCompletedReminders) { Text("Hide completed reminders") }
                Defaults.Toggle(key: .hideAllDayEvents) { Text("Hide all-day events") }
                Defaults.Toggle(key: .autoScrollToNextEvent) { Text("Auto-scroll to next event") }
                Defaults.Toggle(key: .showFullEventTitles) { Text("Always show full event titles") }
            }
            Section("Calendars") {
                if calendarManager.calendarAuthorizationStatus == .fullAccess {
                    ForEach(calendarManager.eventCalendars, id: \.id, content: sourceToggle)
                } else {
                    Text("查看日程需要允许读取系统日历。").foregroundStyle(.secondary)
                    HStack {
                        Button("连接系统日历") { Task { await calendarManager.checkCalendarAuthorization() } }
                            .buttonStyle(HarborSystemButtonStyle(.prominent))
                        Button("Open Calendar Settings") { openPrivacySettings("Privacy_Calendars") }
                            .buttonStyle(HarborSystemButtonStyle(.bordered))
                    }
                }
            }
            Section("Reminders") {
                if calendarManager.reminderAuthorizationStatus == .fullAccess {
                    ForEach(calendarManager.reminderLists, id: \.id, content: sourceToggle)
                } else {
                    Text("可选：允许读取所选提醒事项列表。").foregroundStyle(.secondary)
                    HStack {
                        Button("连接提醒事项") { Task { await calendarManager.checkReminderAuthorization() } }
                            .buttonStyle(HarborSystemButtonStyle(.prominent))
                        Button("Open Reminder Settings") { openPrivacySettings("Privacy_Reminders") }
                            .buttonStyle(HarborSystemButtonStyle(.bordered))
                    }
                }
            }
        }
        .navigationTitle("Calendar")
        .task { await calendarManager.reloadCalendarAndReminderLists() }
    }

    private func leadToggle(_ title: LocalizedStringKey, lead: AgendaAlertLead) -> some View {
        Toggle(title, isOn: Binding(
            get: { alertLeadMinutes.contains(lead.rawValue) },
            set: { enabled in
                if enabled { alertLeadMinutes = (alertLeadMinutes + [lead.rawValue]).sorted() }
                else { alertLeadMinutes.removeAll { $0 == lead.rawValue } }
            }
        ))
    }

    private func sourceToggle(_ source: CalendarModel) -> some View {
        Toggle(isOn: Binding(
            get: { calendarManager.getCalendarSelected(source) },
            set: { selected in Task { await calendarManager.setCalendarSelected(source, isSelected: selected) } }
        )) {
            Label {
                Text(verbatim: source.title)
            } icon: {
                HarborIcon(systemName: "circle.fill")
                    .harborFont(8)
                    .foregroundStyle(Color(nsColor: source.color))
            }
        }
    }

    private func openPrivacySettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct About: View {
    @State private var showBuildNumber: Bool = false
    let updaterController: SPUStandardUpdaterController?
    var body: some View {
        VStack {
            Form {
                HStack(spacing: 12) {
                    Image("NotchHarborBrand").resizable().frame(width: 52, height: 52)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notch Harbor").font(.title2.weight(.semibold))
                        Text("macOS 灵动岛").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        if showBuildNumber {
                            Text("(\(Bundle.main.buildVersionNumber ?? ""))")
                                .foregroundStyle(.secondary)
                        }
                        Text(Bundle.main.releaseVersionNumber ?? "—")
                            .foregroundStyle(.secondary)
                    }
                    .onTapGesture {
                        withAnimation {
                            showBuildNumber.toggle()
                        }
                    }
                    .harborControlIconHover(illuminates: true)
                } header: {
                    HarborSectionHeader("Version info")
                }

                if let updaterController {
                    UpdaterSettingsView(updater: updaterController.updater)
                }

                Section("引导与维护") {
                    HStack {
                        Text("全屏动画引导")
                        Spacer()
                        Button("重播") {
                            NotificationCenter.default.post(name: .showOnboardingTutorial, object: "stage-spotlight")
                        }
                    }
                    HStack {
                        Text("灵动岛点击引导")
                        Spacer()
                        Button("开始引导") {
                            NotificationCenter.default.post(name: .showOnboardingTutorial, object: "spotlight-only")
                        }
                    }
                    HStack {
                        Text("权限设置向导")
                        Spacer()
                        Button("打开向导") {
                            NotificationCenter.default.post(name: .showOnboardingTutorial, object: "permissions-wizard")
                        }
                    }
                    HStack {
                        Text("重新启动 Notch Harbor")
                        Spacer()
                        Button("立即重启") { ApplicationRelauncher.restart() }
                    }
                }

                Section {
                    DisclosureGroup("开源许可与致谢") {
                        Text("基于 The Bored Team 的 Boring Notch · GPL-3.0")
                            .foregroundStyle(.secondary)
                        Link("Notch Harbor 项目主页 (GitHub)", destination: projectPage)
                        Link("上游源码", destination: upstreamProjectPage)
                        Link("支持上游项目", destination: sponsorPage)
                        if let license = Bundle.main.url(forResource: "LICENSE", withExtension: nil),
                           let notices = Bundle.main.url(forResource: "THIRD_PARTY_LICENSES", withExtension: nil) {
                            Link("GPL-3.0 许可", destination: license)
                            Link("第三方许可", destination: notices)
                        }
                    }
                }
            }
        }
        .navigationTitle("关于 Notch Harbor")
    }
}

struct Shelf: View {
    @HarborAccent private var harborAccent
    @Default(.boringShelf) private var shelfEnabled
    @Default(.quickShareProvider) var quickShareProvider
    @Default(.clipboardShelfEnabled) private var clipboardShelfEnabled
    @Default(.clipboardShelfLifetimeMinutes) private var clipboardShelfLifetimeMinutes
    @StateObject private var quickShareService = QuickShareService.shared

    private var selectedProvider: QuickShareProvider? {
        quickShareService.availableProviders.first(where: { $0.id == quickShareProvider })
    }
    
    init() {
        Task { await QuickShareService.shared.discoverAvailableProviders() }
    }
    
    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .boringShelf) {
                    Text("Enable shelf")
                }
                Defaults.Toggle(key: .openShelfByDefault) {
                    Text("Open shelf by default if items are present")
                }
                .disabled(!shelfEnabled)
                Defaults.Toggle(key: .expandedDragDetection) {
                    Text("Expanded drag detection area")
                }
                .disabled(!shelfEnabled)
                Defaults.Toggle(key: .copyOnDrag) {
                    Text("Copy items on drag")
                }
                .disabled(!shelfEnabled)
                Defaults.Toggle(key: .autoRemoveShelfItems) {
                    Text("Remove from shelf after dragging")
                }
                .disabled(!shelfEnabled)
                Defaults.Toggle(key: .clipboardShelfEnabled) {
                    Text("Stage files copied in Finder")
                }
                .disabled(!shelfEnabled)
                HStack(spacing: 8) {
                    Text("Staged files disappear after")
                    Spacer()
                    Text("\(clipboardShelfLifetimeMinutes) min")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Stepper("", value: $clipboardShelfLifetimeMinutes, in: 1...240, step: 1)
                        .labelsHidden()
                }
                .disabled(!shelfEnabled || !clipboardShelfEnabled)

            } header: {
                HStack {
                    HarborSectionHeader("General")
                }
            }
            
            Section {
                Picker("Quick Share Service", selection: $quickShareProvider) {
                    ForEach(quickShareService.availableProviders, id: \.id) { provider in
                        HStack {
                            Group {
                                if let imgData = provider.imageData, let nsImg = NSImage(data: imgData) {
                                    Image(nsImage: nsImg)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .saturation(0)
                                } else {
                                    HarborIcon(systemName: "square.and.arrow.up")
                                }
                            }
                            .frame(width: 16, height: 16)
                            .foregroundColor(.primary.opacity(0.8))
                            Text(LocalizedStringKey(provider.id))
                        }
                        .tag(provider.id)
                    }
                }
                .pickerStyle(.menu)
                
                if let selectedProvider = selectedProvider {
                    HStack {
                        Group {
                            if let imgData = selectedProvider.imageData, let nsImg = NSImage(data: imgData) {
                                Image(nsImage: nsImg)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .saturation(0)
                            } else {
                                HarborIcon(systemName: "square.and.arrow.up")
                            }
                        }
                        .frame(width: 16, height: 16)
                        .foregroundColor(.primary.opacity(0.8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Currently selected: \(Text(LocalizedStringKey(selectedProvider.id)))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("Files dropped on the shelf will be shared via this service")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                // Providers are always enabled; user can pick default service above.
                
            } header: {
                HStack {
                    HarborSectionHeader("Quick Share")
                }
            }
        }
        .accentColor(harborAccent)
        .navigationTitle("Shelf")
    }
}

//struct Extensions: View {
//    @State private var effectTrigger: Bool = false
//    var body: some View {
//        Form {
//            Section {
//                List {
//                    ForEach(extensionManager.installedExtensions.indices, id: \.self) { index in
//                        let item = extensionManager.installedExtensions[index]
//                        HStack {
//                            AppIcon(for: item.bundleIdentifier)
//                                .resizable()
//                                .frame(width: 24, height: 24)
//                            Text(item.name)
//                            ListItemPopover {
//                                Text("Description")
//                            }
//                            Spacer(minLength: 0)
//                            HStack(spacing: 6) {
//                                Circle()
//                                    .frame(width: 6, height: 6)
//                                    .foregroundColor(
//                                        isExtensionRunning(item.bundleIdentifier)
//                                            ? .green : item.status == .disabled ? .gray : .red
//                                    )
//                                    .conditionalModifier(isExtensionRunning(item.bundleIdentifier))
//                                { view in
//                                    view
//                                        .shadow(color: .green, radius: 3)
//                                }
//                                Text(
//                                    isExtensionRunning(item.bundleIdentifier)
//                                        ? "Running"
//                                        : item.status == .disabled ? "Disabled" : "Stopped"
//                                )
//                                .contentTransition(.numericText())
//                                .foregroundStyle(.secondary)
//                                .font(.footnote)
//                            }
//                            .frame(width: 60, alignment: .leading)
//
//                            Menu(
//                                content: {
//                                    Button("Restart") {
//                                        let ws = NSWorkspace.shared
//
//                                        if let ext = ws.runningApplications.first(where: {
//                                            $0.bundleIdentifier == item.bundleIdentifier
//                                        }) {
//                                            ext.terminate()
//                                        }
//
//                                        if let appURL = ws.urlForApplication(
//                                            withBundleIdentifier: item.bundleIdentifier)
//                                        {
//                                            ws.openApplication(
//                                                at: appURL, configuration: .init(),
//                                                completionHandler: nil)
//                                        }
//                                    }
//                                    .keyboardShortcut("R", modifiers: .command)
//                                    Button("Disable") {
//                                        if let ext = NSWorkspace.shared.runningApplications.first(
//                                            where: { $0.bundleIdentifier == item.bundleIdentifier })
//                                        {
//                                            ext.terminate()
//                                        }
//                                        extensionManager.installedExtensions[index].status =
//                                            .disabled
//                                    }
//                                    .keyboardShortcut("D", modifiers: .command)
//                                    Divider()
//                                    Button("Uninstall", role: .destructive) {
//                                        //
//                                    }
//                                },
//                                label: {
//                                    Image(systemName: "ellipsis.circle")
//                                        .foregroundStyle(.secondary)
//                                }
//                            )
//                            .controlSize(.regular)
//                        }
//                        .buttonStyle(PlainButtonStyle())
//                        .padding(.vertical, 5)
//                    }
//                }
//                .frame(minHeight: 120)
//                .actionBar {
//                    Button {
//                    } label: {
//                        HStack(spacing: 3) {
//                            Image(systemName: "plus")
//                            Text("Add manually")
//                        }
//                        .foregroundStyle(.secondary)
//                    }
//                    .disabled(true)
//                    Spacer()
//                    Button {
//                        withAnimation(.linear(duration: 1)) {
//                            effectTrigger.toggle()
//                        } completion: {
//                            effectTrigger.toggle()
//                        }
//                        extensionManager.checkIfExtensionsAreInstalled()
//                    } label: {
//                        HStack(spacing: 3) {
//                            Image(systemName: "arrow.triangle.2.circlepath")
//                                .rotationEffect(effectTrigger ? .degrees(360) : .zero)
//                        }
//                        .foregroundStyle(.secondary)
//                    }
//                }
//                .controlSize(.small)
//                .buttonStyle(PlainButtonStyle())
//                .overlay {
//                    if extensionManager.installedExtensions.isEmpty {
//                        Text("No extension installed")
//                            .foregroundStyle(Color(.secondaryLabelColor))
//                            .padding(.bottom, 22)
//                    }
//                }
//            } header: {
//                HStack(spacing: 0) {
//                    Text("Installed extensions")
//                    if !extensionManager.installedExtensions.isEmpty {
//                        Text(" – \(extensionManager.installedExtensions.count)")
//                            .foregroundStyle(.secondary)
//                    }
//                }
//            }
//        }
//        .accentColor(harborAccent)
//        .navigationTitle("Extensions")
//        // TipsView()
//        // .padding(.horizontal, 19)
//    }
//}

private struct HarborNotchPreview: View {
    @Default(.collapsedShellStyle) private var collapsedStyle
    @Default(.restingExtension) private var restingExtension
    @ObservedObject var liveModel: BoringViewModel
    @StateObject private var model = BoringViewModel(isSettingsPreview: true)
    @ObservedObject private var music = MusicManager.shared
    @StateObject private var musicSignal = MusicSpectrumSignal()
    @AppStorage(MusicSpectrumSignal.enabledKey) private var musicLightEnabled = true
    @Default(.siriGlassEnabled) private var glassEnabled
    @Default(.siriGlassIntensity) private var lightIntensity
    @Default(.siriGlassTransparency) private var transparency
    @Default(.liquidGlassCornerRadius) private var liquidGlassCornerRadius
    @Default(.enableShadow) private var enableShadow
    @Default(.boringShelf) private var shelfEnabled
    @Default(.openNotchOnHover) private var openOnHover
    @Default(.minimumHoverDuration) private var hoverDuration
    @Default(.enableGestures) private var gesturesEnabled
    @Default(.desktopRefractionEnabled) private var desktopRefractionEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private enum PreviewStageMode: String, CaseIterable { case expanded, island, collapsed }
    @Namespace private var artwork
    @State private var expanded = true
    @State private var previewStageMode: PreviewStageMode = .expanded
    @State private var page: NotchPage = .music
    @State private var hovering = false
    @State private var blocksHoverUntilExit = false
    @State private var collapseDemoTask: Task<Void, Never>?
    @State private var holdsHeightDuringCollapseDemo = false

    private struct DisplayGeometry: Equatable {
        var screenUUID: String?
        var closedSize: CGSize
        var systemCompanion: Bool
        var islandWidth: CGFloat
    }

    private var display: DisplayGeometry {
        .init(screenUUID: liveModel.screenUUID, closedSize: liveModel.closedNotchSize,
              systemCompanion: liveModel.usesSystemIslandTrigger, islandWidth: liveModel.systemIslandWidth)
    }

    private var isIslandPreview: Bool { !expanded && previewStageMode == .island }
    private var usesGlass: Bool { glassEnabled && !reduceTransparency }
    private var isDarkInk: Bool {
        glassPreset == .pureBlack
            || (notchGlassUserCustomized && (glassPreset == .siriFade || (topDarkness >= 0.55 && blackCoverage >= 0.28)))
            || !usesGlass
            || resolvedPreviewScheme == .dark
    }
    private var inkScheme: ColorScheme { isDarkInk ? .dark : .light }
    private var resolvedPreviewScheme: ColorScheme { appAppearance.colorScheme ?? colorScheme }
    @Default(.appAppearance) private var appAppearance
    @Default(.notchGlassPreset) private var glassPreset
    @Default(.notchGlassUserCustomized) private var notchGlassUserCustomized
    @Default(.notchTopDarkness) private var topDarkness
    @Default(.notchBlackCoverage) private var blackCoverage
    private var isCompletelyHiddenCollapsed: Bool { !expanded && !isIslandPreview && collapsedStyle == .hidden }
    private var shellHeight: CGFloat {
        if expanded { return model.expandedNotchSize.height }
        if isIslandPreview { return max(34, model.runningAgentHeight) }
        return collapsedStyle == .hidden ? 0 : model.runningAgentHeight
    }
    private var viewportShellHeight: CGFloat {
        (expanded || holdsHeightDuringCollapseDemo) ? model.expandedNotchSize.height : max(52, shellHeight + 14)
    }
    private var shellWidth: CGFloat {
        if expanded { return model.expandedPanelWidth }
        if isIslandPreview { return model.runningAgentCenterWidth + 2 * SystemIslandHoverGeometry.agentWingWidth }
        return model.runningAgentCenterWidth + (collapsedStyle == .hidden ? 0 : 2 * restingExtension)
    }
    private var panelTopPadding: CGFloat {
        if !expanded && !isIslandPreview && collapsedStyle != .island { return 0 }
        return 10
    }
    private var musicLightActive: Bool {
        musicLightEnabled && (expanded || isIslandPreview) && usesGlass && !reduceMotion && lightIntensity > 0 && music.isPlaying
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HarborLabel("Live notch preview", systemImage: "cursorarrow.rays")
                    .harborFont(13, weight: .semibold)
                Spacer()
                Picker("预览形态", selection: Binding(
                    get: { previewStageMode },
                    set: { mode in
                        collapseDemoTask?.cancel()
                        holdsHeightDuringCollapseDemo = false
                        previewStageMode = mode
                        setExpanded(mode == .expanded)
                    }
                )) {
                    Label("展开", systemImage: "rectangle.expand.vertical").tag(PreviewStageMode.expanded)
                    Label("小岛", systemImage: "capsule.fill").tag(PreviewStageMode.island)
                    Label("收起", systemImage: "minus").tag(PreviewStageMode.collapsed)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 196)
                .accessibilityIdentifier("harbor-preview-expand")
            }
            GeometryReader { proxy in
                let baseScale = min(0.72, max(0.1, (proxy.size.width - 32) / model.expandedPanelWidth))
                let scale = isIslandPreview ? min(1.0, max(baseScale, (proxy.size.width - 32) / max(1, shellWidth))) : baseScale
                ZStack(alignment: .top) {
                    previewBackdrop
                    panel
                        .scaleEffect(scale, anchor: .top)
                        .frame(width: proxy.size.width, alignment: .top)
                        .padding(.top, isIslandPreview ? 24 : panelTopPadding)
                }
            }
            .frame(height: max(108, round(viewportShellHeight * 0.72) + 20))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.11))
                    .allowsHitTesting(false)
            }
        }
        .environmentObject(model)
        .onChange(of: display, initial: true) { _, metrics in
            model.screenUUID = metrics.screenUUID
            model.closedNotchSize = metrics.closedSize
            model.usesSystemIslandTrigger = metrics.systemCompanion
            model.systemIslandWidth = metrics.islandWidth
            model.previewPageOverride = page
            model.setSettingsPreviewExpanded(expanded)
        }
        .onReceive(NotificationCenter.default.publisher(for: .notchHeightChanged)) { _ in
            model.setSettingsPreviewExpanded(expanded)
        }
        .onChange(of: page) { _, newPage in
            model.selectedAgentID = nil
            model.agentListExtraHeight = 0
            model.previewPageOverride = newPage
            model.setSettingsPreviewExpanded(expanded)
        }
        .onChange(of: shelfEnabled) { _, enabled in
            if !enabled && page == .shelf { page = .music }
        }
        .onChange(of: collapsedStyle) { _, _ in
            triggerCollapseAndExpandDemo()
        }
        .onChange(of: restingExtension) { _, _ in
            triggerCollapseAndExpandDemo()
        }
        .task(id: hovering && !expanded && openOnHover && !blocksHoverUntilExit) {
            guard hovering, !expanded, openOnHover, !blocksHoverUntilExit else { return }
            try? await Task.sleep(for: .seconds(max(0, hoverDuration)))
            if !Task.isCancelled, hovering, !expanded, !blocksHoverUntilExit { setExpanded(true) }
        }
        .onChange(of: musicLightActive, initial: true) { _, active in musicSignal.setActive(active) }
        .onDisappear {
            collapseDemoTask?.cancel()
            musicSignal.setActive(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("harbor-live-notch-preview")
    }

    private var previewBackdrop: some View {
        let isDarkStage = resolvedPreviewScheme == .dark
        return ZStack {
            LinearGradient(
                colors: isDarkStage
                    ? [
                        Color(red: 0.14, green: 0.17, blue: 0.26),
                        Color(red: 0.25, green: 0.28, blue: 0.39),
                        Color(red: 0.54, green: 0.59, blue: 0.70),
                    ]
                    : [
                        Color(red: 0.74, green: 0.84, blue: 0.96),
                        Color(red: 0.88, green: 0.91, blue: 0.98),
                        Color(red: 0.96, green: 0.89, blue: 0.94),
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [
                    Color(red: isDarkStage ? 0.36 : 0.24, green: isDarkStage ? 0.68 : 0.62, blue: 1.0)
                        .opacity(isDarkStage ? 0.45 : 0.38),
                    .clear,
                ],
                center: UnitPoint(x: 0.20, y: 0.85),
                startRadius: 10,
                endRadius: 210
            )
            RadialGradient(
                colors: [
                    Color(red: 0.94, green: 0.56, blue: 0.84).opacity(isDarkStage ? 0.36 : 0.30),
                    .clear,
                ],
                center: UnitPoint(x: 0.82, y: 0.78),
                startRadius: 10,
                endRadius: 190
            )
            Canvas { context, size in
                for offset in stride(from: -size.height, to: size.width, by: 28) {
                    var line = Path()
                    line.move(to: CGPoint(x: offset, y: 0))
                    line.addLine(to: CGPoint(x: offset + size.height, y: size.height))
                    context.stroke(
                        line,
                        with: .color((isDarkStage ? Color.white : Color.black).opacity(isDarkStage ? 0.08 : 0.055)),
                        lineWidth: 0.8
                    )
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var panel: some View {
        let _ = liquidGlassCornerRadius
        let shape = !expanded && collapsedStyle == .notch ? NotchShape() : NotchShape.panel(expanded: expanded)
        let hardware = model.expandedHeaderSize
        return ZStack(alignment: .top) {
            NotchGlassBackground(
                shape: shape, isExpanded: expanded, reduceTransparency: reduceTransparency,
                headerHeight: hardware.height, hardwareWidth: hardware.width,
                hoverAmount: hovering && !expanded && !isCompletelyHiddenCollapsed ? 1 : 0,
                usesSharedGlassShell: usesGlass,
                tint: page == .music && music.isPlaying ? Color(nsColor: music.avgColor) : nil,
                glassEnabled: glassEnabled, lightIntensity: lightIntensity,
                musicSignal: musicLightActive && musicSignal.audible ? musicSignal : nil,
                desktopRefractionEnabled: desktopRefractionEnabled,
                keepsAgentConversationContrast: page == .agent && model.agentDetailExpanded,
                usesDarkGlassAppearance: isDarkInk, transparency: transparency,
                previewCaptureSize: CGSize(width: model.expandedPanelWidth, height: max(1, shellHeight))
            )
            .opacity(isCompletelyHiddenCollapsed ? 0 : 1)
            .scaleEffect(y: isCompletelyHiddenCollapsed ? 0.01 : 1, anchor: .top)
            .environment(\.colorScheme, inkScheme)
            .shadow(color: .black.opacity(!isCompletelyHiddenCollapsed && enableShadow ? 0.24 : 0),
                    radius: 12, y: 4)

            if expanded {
                VStack(spacing: BoringViewModel.expandedPageTopInset) {
                    BoringHeader(cameraClearanceWidth: (model.usesSystemIslandTrigger
                                    ? model.systemIslandClearanceWidth : hardware.width) + 4,
                                 headerHeight: hardware.height, previewPage: $page)
                        .environment(\.colorScheme, inkScheme)
                        .zIndex(2)
                    NotchPageContent(page: page, albumArtNamespace: artwork,
                                     viewportHeight: model.expandedPageSize.height, previewColorScheme: colorScheme,
                                     selectedID: Binding(get: { model.selectedAgentID }, set: selectAgent),
                                     agentHeightChanged: updateAgentHeight,
                                     refreshWeather: { NotificationCenter.default.post(name: .notchPreviewRefreshWeather, object: nil) },
                                     onClipboardCopy: {})
                        .id(page)
                        .frame(width: model.expandedPageSize.width, height: model.expandedPageSize.height, alignment: .top)
                        .clipped()
                        .transition(.opacity)
                }
                .frame(width: model.expandedPageSize.width)
                .environment(\.colorScheme, inkScheme)
                .environment(\.usesSharedGlassShell, usesGlass)
                .animation(reduceMotion ? nil : .smooth(duration: 0.21), value: page)
                .transition(reduceMotion ? .opacity : .modifier(active: NotchContentReveal(progress: 0),
                                                                identity: NotchContentReveal(progress: 1)))
            }

            if isIslandPreview {
                let previewActivity: IslandActivity = {
                    if page == .agent {
                        let live = UnifiedActivities.shared.activities.first {
                            $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false
                        }
                        if let live { return live }
                        return IslandActivity(
                            id: "settings-preview-agent",
                            kind: "agent",
                            title: "Antigravity · 正在求解",
                            detail: "思考动画实时预览",
                            symbol: "sparkles",
                            priority: 50,
                            expires: 0,
                            source: "antigravity",
                            progress: AgentProgress(
                                phase: "running_tool",
                                observedAt: Date().timeIntervalSince1970,
                                children: [],
                                lastTool: "edit_file"
                            )
                        )
                    }
                    return IslandActivity(
                        id: "settings-preview-music",
                        kind: "music",
                        title: music.songTitle.isEmpty ? "旋转黑胶预览" : music.songTitle,
                        detail: music.artistName,
                        symbol: "music.note",
                        priority: 0,
                        expires: 0
                    )
                }()
                ZStack {
                    NotchShape.panel(expanded: false)
                        .fill(.black)
                        .frame(width: shellWidth, height: shellHeight)
                    NotchWingActivityView(
                        activity: previewActivity,
                        signal: musicSignal,
                        headphone: nil,
                        centerWidth: model.runningAgentCenterWidth,
                        height: shellHeight,
                        reveal: 1,
                        forcePreviewSpin: true,
                        open: {
                            previewStageMode = .expanded
                            setExpanded(true)
                        }
                    )
                }
                .frame(width: shellWidth, height: shellHeight)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else {
                Button {
                    collapseDemoTask?.cancel()
                    holdsHeightDuringCollapseDemo = false
                    let next = !expanded
                    previewStageMode = next ? .expanded : .collapsed
                    setExpanded(next)
                } label: {
                    Group {
                        if isCompletelyHiddenCollapsed {
                            Color.clear
                        } else if !expanded && collapsedStyle == .island {
                            NotchShape.panel(expanded: false)
                                .fill(.black)
                        } else {
                            UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                                .fill(.black)
                        }
                    }
                    .frame(width: !expanded && collapsedStyle == .island ? shellWidth : hardware.width, height: hardware.height)
                    .scaleEffect(y: isCompletelyHiddenCollapsed ? 0.01 : 1, anchor: .top)
                    .opacity(isCompletelyHiddenCollapsed ? 0 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotchControlStyle())
                .accessibilityLabel(expanded ? "Collapsed" : "Expanded")
                .accessibilityIdentifier("harbor-preview-notch")
            }
        }
        .frame(width: max(hardware.width, shellWidth), height: max(isCompletelyHiddenCollapsed ? hardware.height : 1, shellHeight), alignment: .top)
        .notchPageSwipe(isEnabled: { expanded && gesturesEnabled && !model.isMusicScrubbing }, acceptsPoint: { point, bounds in
            shape.path(in: bounds).contains(point)
        }, action: { step in
            guard let next = page.neighbor(step: step, shelfEnabled: shelfEnabled) else { return false }
            page = next
            return true
        })
        .onHover { inside in
            if !inside { blocksHoverUntilExit = false }
            withAnimation(reduceMotion ? nil : HarborMotion.snappy) { hovering = inside }
        }
    }

    private func setExpanded(_ opening: Bool) {
        if !opening && hovering { blocksHoverUntilExit = true }
        let anim: Animation? = reduceMotion ? nil : (opening ? NotchPanelMotion.presentation() : NotchPanelMotion.close())
        withAnimation(anim) {
            expanded = opening
            if opening { previewStageMode = .expanded }
            model.setSettingsPreviewExpanded(opening)
        }
    }

    private func triggerCollapseAndExpandDemo() {
        collapseDemoTask?.cancel()
        let shouldReopen = expanded || holdsHeightDuringCollapseDemo
        if shouldReopen {
            holdsHeightDuringCollapseDemo = true
        }
        if expanded {
            setExpanded(false)
        }
        guard shouldReopen else { return }
        collapseDemoTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1050))
            guard !Task.isCancelled else { return }
            setExpanded(true)
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            holdsHeightDuringCollapseDemo = false
        }
    }

    private func selectAgent(_ id: String?) {
        guard expanded, page == .agent else { return }
        withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
            model.selectedAgentID = id
            model.notchSize = model.expandedNotchSize
        }
    }

    private func updateAgentHeight(_ height: CGFloat) {
        guard expanded, page == .agent else { return }
        let required = model.expandedHeaderSize.height + BoringViewModel.expandedPageTopInset
            + BoringViewModel.expandedBottomInset + AgentSessionListMetrics.height(for: AgentSessionListMetrics.compactCount) + height
        let extra = height > 0 ? max(height, required - BoringViewModel.regularPanelHeight) : 0
        guard model.agentListExtraHeight != extra else { return }
        withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
            model.agentListExtraHeight = extra
            model.notchSize = model.expandedNotchSize
        }
    }
}

private struct HarborLyricsPreviewCard: View {
    var scheme: ColorScheme
    @Default(.lyricsGlassPreset) private var lyricsGlassPreset
    @Default(.lyricsGlassBorderless) private var lyricsGlassBorderless
    @Default(.lyricsGlassUserCustomized) private var lyricsGlassUserCustomized
    @Default(.desktopLyricsShowAlbumDisc) private var desktopLyricsShowAlbumDisc
    @ObservedObject private var music = MusicManager.shared

    var body: some View {
        let trayScheme: ColorScheme = lyricsGlassPreset == .pureBlack || (lyricsGlassUserCustomized && lyricsGlassPreset == .siriFade) ? .dark : scheme
        let borderless = lyricsGlassBorderless || lyricsGlassPreset == .borderless

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HarborLabel("悬浮歌词实时预览", systemImage: "captions.bubble")
                    .harborFont(13, weight: .semibold)
                Text("· \(lyricsGlassPreset.title)\(borderless ? " · 无框融屏" : "")")
                    .harborFont(11, weight: .medium)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            ZStack {
                let isDarkStage = scheme == .dark
                LinearGradient(
                    colors: isDarkStage
                        ? [
                            Color(red: 0.14, green: 0.17, blue: 0.26),
                            Color(red: 0.25, green: 0.28, blue: 0.39),
                            Color(red: 0.50, green: 0.56, blue: 0.68),
                        ]
                        : [
                            Color(red: 0.74, green: 0.84, blue: 0.96),
                            Color(red: 0.88, green: 0.91, blue: 0.98),
                            Color(red: 0.96, green: 0.89, blue: 0.94),
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [
                        Color(red: 0.30, green: 0.65, blue: 1.0).opacity(isDarkStage ? 0.42 : 0.34),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.22, y: 0.80),
                    startRadius: 10,
                    endRadius: 210
                )

                HStack(spacing: 14) {
                    if desktopLyricsShowAlbumDisc {
                        RotatingAlbumDisc(image: music.albumArt, isPlaying: true, showSpindle: true)
                            .frame(width: 52, height: 52)
                            .overlay(Circle().strokeBorder(.white.opacity(0.30), lineWidth: 0.8))
                            .transition(.scale(scale: 0.85).combined(with: .opacity))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(music.songTitle.isEmpty ? "Let me sing a lullaby, love" : music.songTitle)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(trayScheme == .dark ? Color.white : Color.black)
                            .lineLimit(1)
                        Text(music.artistName.isEmpty ? "I'll be seeing you, baby" : music.artistName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle((trayScheme == .dark ? Color.white : Color.black).opacity(0.76))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: 440)
                .background {
                    DesktopLyricsGlassSurface(scheme: trayScheme, isPreview: true)
                        .environment(\.colorScheme, trayScheme)
                }
                .shadow(color: .black.opacity(borderless ? 0 : 0.24), radius: 12, y: 4)
                .padding(.horizontal, 20)
            }
            .frame(height: 152)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.primary.opacity(0.11), lineWidth: 1)
            )
        }
    }
}

private struct HarborAppearancePreviewStage: View {
    let liveModel: BoringViewModel?
    @AppStorage("harborSettingsGlassTarget") private var glassTargetRaw: String = HarborGlassTarget.notch.rawValue
    @Default(.harborPresentationMode) private var presentationMode
    @Default(.floatingDockEdge) private var floatingDockEdge
    @Default(.floatingDockAutoHide) private var floatingDockAutoHide
    @Default(.appAppearance) private var appAppearance
    @Default(.dockGlassPreset) private var dockGlassPreset
    @Default(.dockGlassBorderless) private var dockGlassBorderless
    @Default(.dockGlassCornerRadius) private var dockGlassCornerRadius
    @Default(.dockGlassUserCustomized) private var dockGlassUserCustomized
    @Environment(\.colorScheme) private var colorScheme
    @State private var dockPreviewExpanded = true
    @State private var dockPreviewPage: NotchPage = .agent

    private var activeGlassTarget: HarborGlassTarget {
        HarborGlassTarget.active(glassTargetRaw, mode: presentationMode)
    }
    private var resolvedScheme: ColorScheme { appAppearance.colorScheme ?? colorScheme }
    private var effectiveDockScheme: ColorScheme {
        switch dockGlassPreset {
        case .pureBlack: return .dark
        case .siriFade where dockGlassUserCustomized: return .dark
        case .siriFade, .clearFlow, .obsidian, .borderless: return resolvedScheme
        }
    }

    var body: some View {
        Group {
            if activeGlassTarget == .desktopLyrics {
                HarborLyricsPreviewCard(scheme: resolvedScheme)
            } else if presentationMode == .floatingDock {
                floatingDockPreviewCard
            } else if let liveModel {
                HarborNotchPreview(liveModel: liveModel)
            } else {
                floatingDockPreviewCard
            }
        }
        .onChange(of: presentationMode) { _, _ in
            glassTargetRaw = HarborGlassTarget.notch.rawValue
        }
    }

    private var floatingDockPreviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HarborLabel("边缘浮窗实时预览", systemImage: "sidebar.left")
                    .harborFont(13, weight: .semibold)
                Text("· 吸附\(floatingDockEdge.displayName)\(floatingDockAutoHide ? " · 闲置贴边隐藏" : "")")
                    .harborFont(11, weight: .medium)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    withAnimation(HarborMotion.snappy) { dockPreviewExpanded.toggle() }
                } label: {
                    HarborLabel(dockPreviewExpanded ? "收起面板" : "展开面板",
                                systemImage: dockPreviewExpanded ? "chevron.up" : "chevron.down")
                        .harborFont(11.5, weight: .medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(.primary.opacity(0.075), in: Capsule())
                }
                .buttonStyle(HarborSettingsPressStyle())
            }

            ZStack {
                let isDarkStage = resolvedScheme == .dark
                LinearGradient(
                    colors: isDarkStage
                        ? [
                            Color(red: 0.14, green: 0.17, blue: 0.26),
                            Color(red: 0.25, green: 0.28, blue: 0.39),
                            Color(red: 0.50, green: 0.56, blue: 0.68),
                        ]
                        : [
                            Color(red: 0.74, green: 0.84, blue: 0.96),
                            Color(red: 0.88, green: 0.91, blue: 0.98),
                            Color(red: 0.96, green: 0.89, blue: 0.94),
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [
                        Color(red: 0.30, green: 0.65, blue: 1.0).opacity(isDarkStage ? 0.42 : 0.34),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.22, y: 0.80),
                    startRadius: 10,
                    endRadius: 210
                )

                dockMockLayout
                    .padding(14)
                    .environment(\.colorScheme, effectiveDockScheme)
            }
            .frame(height: 152)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.primary.opacity(0.11), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var dockMockLayout: some View {
        let isVertical = floatingDockEdge == .left || floatingDockEdge == .right
        let rail = mockRail(vertical: isVertical)
        let card = mockExpandedCard

        switch floatingDockEdge {
        case .left:
            HStack(spacing: 10) {
                rail
                if dockPreviewExpanded { card }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        case .right:
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if dockPreviewExpanded { card }
                rail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        case .top:
            VStack(spacing: 8) {
                rail
                if dockPreviewExpanded { card }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .bottom:
            VStack(spacing: 8) {
                Spacer(minLength: 0)
                if dockPreviewExpanded { card }
                rail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func mockRail(vertical: Bool) -> some View {
        let pages: [NotchPage] = [.music, .shelf, .clipboard, .agent, .calendar]
        let content = Group {
            if vertical {
                VStack(spacing: 4) {
                    ForEach(pages) { p in mockRailButton(p) }
                }
            } else {
                HStack(spacing: 4) {
                    ForEach(pages) { p in mockRailButton(p) }
                }
            }
        }
        return content
            .padding(5)
            .background(previewDockGlass(cornerRadius: 15))
    }

    private func mockRailButton(_ p: NotchPage) -> some View {
        let active = dockPreviewExpanded && dockPreviewPage == p
        return Button {
            withAnimation(HarborMotion.quick) {
                dockPreviewPage = p
                dockPreviewExpanded = true
            }
        } label: {
            Image(systemName: p.symbolName)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.72))
                .frame(width: 24, height: 22)
                .background(
                    active ? Color.primary.opacity(effectiveDockScheme == .dark ? 0.22 : 0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private var mockExpandedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: dockPreviewPage.symbolName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(dockPreviewPage.title)
                    .harborFont(11.5, weight: .semibold)
                    .foregroundStyle(.primary)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "pin")
                    Image(systemName: "dock.rectangle")
                    Image(systemName: "gearshape")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.primary.opacity(0.08))
                    .overlay(alignment: .leading) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(dockPreviewPage == .agent ? "Codex · 正在运行" : "实时内容自适应窗口")
                                .harborFont(11, weight: .semibold)
                                .foregroundStyle(.primary)
                            Text("点击\(floatingDockEdge == .right ? "右侧" : floatingDockEdge == .top ? "顶部" : floatingDockEdge == .bottom ? "底部" : "左侧")图标可实时切换预览分页 · 当前风格：\(dockGlassPreset.title)")
                                .harborFont(9.5, weight: .medium)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(9)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(11)
        .frame(maxWidth: 320, maxHeight: 110)
        .background(previewDockGlass(cornerRadius: CGFloat(dockGlassCornerRadius * 0.75)))
        .transition(.opacity.combined(with: .scale(scale: 0.95)))
    }

    private func previewDockGlass(cornerRadius: CGFloat) -> some View {
        FloatingDockGlassSurface(cornerRadius: cornerRadius, scheme: effectiveDockScheme, isPreview: true)
            .shadow(color: .black.opacity(dockGlassBorderless ? 0 : 0.22), radius: 10, y: 4)
    }
}

private struct ModulesSettingsView: View {
    @Default(.showBatteryIndicator) private var showBatteryIndicator
    private enum ModuleTab: String, CaseIterable {
        case media = "媒体"
        case shelf = "文件架"
        case calendar = "日历"
        case device = "设备"
        case catalog = "目录"

        var symbol: String {
            switch self {
            case .media: "music.note"
            case .shelf: "tray"
            case .calendar: "calendar"
            case .device: "battery.75percent"
            case .catalog: "square.grid.2x2"
            }
        }
    }
    @State private var selected: ModuleTab = .media
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Picker("功能模块", selection: Binding(
                get: { selected },
                set: { next in
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                        selected = next
                    }
                }
            )) {
                ForEach(ModuleTab.allCases, id: \.self) { tab in
                    Label(tab.rawValue, systemImage: tab.symbol).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 8)

            ZStack {
                Group {
                    switch selected {
                    case .media: Media()
                    case .shelf: Shelf()
                    case .calendar: CalendarSettings()
                    case .device:
                        Form {
                            Section("电池指示") {
                                Defaults.Toggle(key: .showBatteryIndicator) { Text("Show battery indicator") }
                                Defaults.Toggle(key: .showBatteryPercentage) { Text("Show battery percentage") }
                                    .disabled(!showBatteryIndicator)
                                Defaults.Toggle(key: .showPowerStatusIcons) { Text("Show power status icons") }
                                    .disabled(!showBatteryIndicator)
                            }
                            Section("AirPods 开盖提示") {
                                AirPodsLidToggleRow()
                            }
                        }
                    case .catalog: HarborModuleCatalogView()
                    }
                }
                .id(selected)
                .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: selected)
        }
    }
}

private struct AirPodsLidToggleRow: View {
    @ObservedObject private var activities = UnifiedActivities.shared
    var body: some View {
        Toggle("AirPods 开盖提示", isOn: $activities.lidDetectionEnabled)
        Text(LocalizedStringKey(activities.lidDetectionStatus))
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct AdvancedAndShortcutsView: View {
    var body: some View {
        Form {
            Section("全局快捷键") {
                KeyboardShortcuts.Recorder("展开 / 收起 Notch Harbor", name: .toggleNotchOpen)
                KeyboardShortcuts.Recorder("Agent 语音回复", name: .agentVoiceReply)
                KeyboardShortcuts.Recorder("显示 / 隐藏桌面歌词", name: .openFoliaLyrics)
            }
            Section("窗口行为") {
                Defaults.Toggle(key: .enableShadow) { Text("Enable window shadow") }
                Defaults.Toggle(key: .cornerRadiusScaling) { Text("Corner radius scaling") }
                Defaults.Toggle(key: .showOnLockScreen) { Text("Show notch on lock screen") }
                Defaults.Toggle(key: .hideFromScreenRecording) { Text("Hide from screen recording") }
            }
            Section("系统强调色") {
                AdvancedAccentColorPickerRow()
            }
        }
    }
}

private struct AdvancedAccentColorPickerRow: View {
    @Default(.useCustomAccentColor) private var useCustomAccentColor
    @Default(.customAccentColorData) private var customAccentColorData
    @State private var selectedPreset: Advanced.PresetAccentColor? = nil

    var body: some View {
        Picker("强调色来源", selection: $useCustomAccentColor) {
            Text("跟随系统").tag(false)
            Text("自定义").tag(true)
        }
        .pickerStyle(.segmented)
        if useCustomAccentColor {
            HStack(spacing: 10) {
                ForEach(Advanced.PresetAccentColor.allCases) { preset in
                    AccentCircleButton(isSelected: selectedPreset == preset, color: preset.color) {
                        selectedPreset = preset
                        if let data = try? NSKeyedArchiver.archivedData(withRootObject: NSColor(preset.color), requiringSecureCoding: true) {
                            customAccentColorData = data
                        }
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .onAppear(perform: syncSelectedPreset)
            .onChange(of: customAccentColorData) { _, _ in syncSelectedPreset() }
        }
    }

    private func syncSelectedPreset() {
        guard let data = customAccentColorData,
              let saved = HarborAccent.decode(data),
              let s1 = saved.usingColorSpace(.sRGB) else { selectedPreset = nil; return }
        selectedPreset = Advanced.PresetAccentColor.allCases.first { preset in
            guard let s2 = NSColor(preset.color).usingColorSpace(.sRGB) else { return false }
            return abs(s1.redComponent - s2.redComponent) < 0.02
                && abs(s1.greenComponent - s2.greenComponent) < 0.02
                && abs(s1.blueComponent - s2.blueComponent) < 0.02
        }
    }
}

struct Appearance: View {
    @Default(.collapsedShellStyle) private var collapsedStyle
    @Default(.restingExtension) private var restingExtension
    @Default(.largerPanel) private var largerPanel
    @Default(.notchOpenSpeed) private var notchOpenSpeed
    @Default(.notchCloseSpeed) private var notchCloseSpeed
    @Default(.harborPresentationMode) private var presentationMode
    @Default(.floatingDockEdge) private var floatingDockEdge
    @Default(.floatingDockAutoHide) private var floatingDockAutoHide
    @Default(.nativeDynamicIslandEnabled) private var nativeDynamicIslandEnabled
    @Default(.nativeDynamicIslandPromptOnLaunch) private var nativeDynamicIslandPromptOnLaunch
    @Default(.autoLaunchDynamicEnablerPatch) private var autoLaunchDynamicEnablerPatch
    @Default(.nativeDynamicIslandAgentAlerts) private var nativeDynamicIslandAgentAlerts
    @ObservedObject private var nativeIsland = NativeDynamicIslandController.shared
    @ObservedObject private var patchManager = DynamicEnablerPatchManager.shared
    @State private var copiedDynamicEnablerPrompt = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var schemeForThemeTrack
    private var resolvedThemeScheme: ColorScheme { appearance.colorScheme ?? schemeForThemeTrack }
    private var themeTrackInk: Color { resolvedThemeScheme == .dark ? .white : .black }
    private var themeTrackReverseInk: Color { resolvedThemeScheme == .dark ? .black : .white }
    @Default(.appAppearance) private var appearance
    @AppStorage("harborSettingsGlassTarget") private var glassTargetRaw: String = HarborGlassTarget.notch.rawValue
    private var glassTarget: HarborGlassTarget {
        HarborGlassTarget.active(glassTargetRaw, mode: presentationMode)
    }
    private var glassTargetBinding: Binding<HarborGlassTarget> {
        Binding(
            get: { glassTarget.pickerTarget },
            set: { glassTargetRaw = $0.rawValue }
        )
    }
    @Default(.notchGlassPreset) private var glassPreset
    @Default(.notchGlassUserCustomized) private var notchGlassUserCustomized
    @Default(.notchTopDarkness) private var topDarkness
    @Default(.notchBlackCoverage) private var blackCoverage
    @Default(.notchEdgeHighlight) private var edgeHighlight
    @Default(.notchBottomCaustics) private var bottomCaustics
    @Default(.notchGlassBorderless) private var notchGlassBorderless
    @Default(.liquidGlassCornerRadius) private var liquidCornerRadius
    @Default(.liquidGlassThickness) private var liquidThickness
    @Default(.liquidGlassFrost) private var liquidFrost
    @Default(.liquidGlassReadability) private var liquidReadability
    @Default(.liquidGlassIOR) private var liquidIOR
    @Default(.liquidGlassDispersion) private var liquidDispersion
    @Default(.dockGlassPreset) private var dockGlassPreset
    @Default(.dockGlassTransparency) private var dockGlassTransparency
    @Default(.dockGlassBorderless) private var dockGlassBorderless
    @Default(.dockGlassCornerRadius) private var dockGlassCornerRadius
    @Default(.dockGlassUserCustomized) private var dockGlassUserCustomized
    @Default(.lyricsGlassPreset) private var lyricsGlassPreset
    @Default(.lyricsGlassTransparency) private var lyricsGlassTransparency
    @Default(.lyricsGlassFrost) private var lyricsGlassFrost
    @Default(.lyricsGlassReadability) private var lyricsGlassReadability
    @Default(.lyricsGlassEdgeHighlight) private var lyricsGlassEdgeHighlight
    @Default(.lyricsGlassBorderless) private var lyricsGlassBorderless
    @Default(.lyricsGlassCornerRadius) private var lyricsGlassCornerRadius
    @Default(.lyricsGlassUserCustomized) private var lyricsGlassUserCustomized
    @Default(.desktopLyricsShowAlbumDisc) private var desktopLyricsShowAlbumDisc
    @Default(.sliderColor) var sliderColor
    @Default(.siriGlassEnabled) var siriGlassEnabled
    @Default(.siriGlassIntensity) var siriGlassIntensity
    @Default(.siriGlassTransparency) private var transparency
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Default(.desktopRefractionEnabled) private var desktopRefractionEnabled
    @State private var requestingRefractionAccess = false
    @State private var refractionNeedsPermission = false
    @State private var showAdvancedOptics = false

    private var glassUsesLightIntensity: Bool {
        if #available(macOS 26, *) { return NotchOpticalSupport.isAvailable }
        return true
    }

    private var themeOptions: some View {
        HarborSelectionTrack(items: HarborAppearance.allCases, selection: appearance, height: 34, spacing: 3) {
            Capsule()
                .fill(themeTrackInk.opacity(resolvedThemeScheme == .dark ? 0.92 : 0.94))
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        } item: { mode in
                Button {
                    withAnimation(reduceMotion ? nil : HarborMotion.reversible) {
                        SettingsWindowController.shared.switchAppearance(to: mode, animated: !reduceMotion)
                    }
                } label: {
                    let glyph: LucideGlyph = switch mode {
                    case .system: .monitor
                    case .light: .sun
                    case .dark: .moon
                    }
                    HStack(spacing: 6) {
                        LucideIcon(glyph: glyph, size: 14, strokeWidth: 1.75)
                        Text(appearanceTitle(mode))
                    }
                    .harborFont(13, weight: .semibold)
                    .foregroundStyle(appearance == mode ? themeTrackReverseInk : themeTrackInk)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HarborSettingsPressStyle())
                .accessibilityAddTraits(appearance == mode ? .isSelected : [])
                .accessibilityIdentifier("harbor-appearance-\(mode.rawValue)")
        }
        .padding(3)
        .background(.primary.opacity(0.065), in: Capsule())
    }

    private func appearanceTitle(_ mode: HarborAppearance) -> LocalizedStringKey {
        switch mode {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var body: some View {
        Form {
            Section("Color theme") { themeOptions }
            Section(presentationMode == .floatingDock ? "边缘浮窗" : "刘海形态") {
                if presentationMode == .floatingDock {
                    Picker("停靠边缘", selection: $floatingDockEdge) {
                        ForEach(HarborFloatingDockEdge.allCases, id: \.rawValue) { edge in
                            Label(edge.displayName, systemImage: edgeSymbol(edge)).tag(edge)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: floatingDockEdge) { _, newEdge in
                        HarborFloatingDockController.shared.snap(to: newEdge)
                    }
                    Toggle(isOn: $floatingDockAutoHide) {
                        Label("闲置贴边隐藏", systemImage: "eye.slash")
                    }
                }

                if presentationMode == .notch {
                    Picker("收起形态", selection: $collapsedStyle) {
                        Label("隐藏", systemImage: "minus").tag(CollapsedShellStyle.hidden)
                        Label("刘海", systemImage: "rectangle.topthird.inset.filled").tag(CollapsedShellStyle.notch)
                        Label("灵动岛", systemImage: "capsule.fill").tag(CollapsedShellStyle.island)
                    }
                    .pickerStyle(.segmented)
                    if collapsedStyle != .hidden {
                        Slider(value: $restingExtension, in: 0...36, step: 1) {
                            Label("\(Int(restingExtension)) pt", systemImage: "arrow.left.and.right")
                        }
                    }
                    Defaults.Toggle(key: .showIslandSideActivities) {
                        Label("刘海两侧小灵动岛", systemImage: "menubar.dock.rectangle")
                    }
                    .help("在刘海左右两侧显示 Agent 思考动画、音乐波形、耳机与剪贴板回执。")
                    Defaults.Toggle(key: .splitIslandEnabled) {
                        Label("分岛双活动", systemImage: "rectangle.split.2x1")
                    }
                    Toggle(isOn: $largerPanel) {
                        Label("大号展开面板", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Defaults.Toggle(key: .settingsIconInNotch) {
                        Label("顶栏设置图标", systemImage: "gearshape")
                    }
                }
            }

            Section("原生灵动岛（可选扩展）") {
                Toggle(isOn: Binding(
                    get: { nativeDynamicIslandEnabled },
                    set: { enabled in
                        if enabled {
                            NativeDynamicIslandController.shared.enableNativeIslandFromUI(
                                launchPatch: autoLaunchDynamicEnablerPatch,
                                promptIfPatchMissing: autoLaunchDynamicEnablerPatch
                            )
                        } else {
                            nativeDynamicIslandEnabled = false
                            NativeDynamicIslandController.shared.setEnabled(false)
                        }
                    }
                )) {
                    Label("启用原生灵动岛扩展", systemImage: "sparkles.rectangle.stack")
                }

                Toggle(isOn: $nativeDynamicIslandPromptOnLaunch) {
                    Label("首次进入边缘浮窗时询问是否开启原生灵动岛", systemImage: "questionmark.bubble")
                }

                Toggle(isOn: $autoLaunchDynamicEnablerPatch) {
                    Label("开启时自动启动 DynamicEnabler 补丁", systemImage: "bolt.shield")
                }

                Toggle(isOn: Binding(
                    get: { patchManager.isAXIndicatorHidden },
                    set: { patchManager.setAXIndicatorHidden($0) }
                )) {
                    Label("隐藏蓝色「显示器使用中」指示器", systemImage: "eye.slash")
                }

                if patchManager.supportsMultiDisplaySwitch {
                    Picker("原生岛显示范围", selection: Binding<DynamicEnablerDisplayMode>(
                        get: { patchManager.displayMode },
                        set: { patchManager.applyDisplayMode($0) }
                    )) {
                        ForEach(DynamicEnablerDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(patchManager.isLaunching)
                }

                HStack(spacing: 8) {
                    Circle()
                        .fill(patchManager.isPatchRunning ? Color.green : (patchManager.detectedTargetURL != nil ? Color.blue : Color.orange))
                        .frame(width: 7, height: 7)
                    Text(patchManager.statusSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("选择路径") {
                        patchManager.selectPatchLocation()
                    }
                    .controlSize(.small)
                    Button(patchManager.isLaunching ? "校准中…" : (patchManager.supportsMultiDisplaySwitch ? "重新校准" : "启动补丁")) {
                        if patchManager.supportsMultiDisplaySwitch {
                            patchManager.applyDisplayMode(patchManager.displayMode)
                        } else {
                            patchManager.launchPatch(promptIfMissing: true, force: true)
                        }
                    }
                    .controlSize(.small)
                    .disabled(patchManager.isLaunching)
                }
                .onAppear { patchManager.refreshStatus() }

                if nativeDynamicIslandEnabled {
                    if presentationMode == .notch {
                        HStack(spacing: 8) {
                            Image(systemName: "pause.circle")
                                .foregroundStyle(.secondary)
                            Text("刘海形态下已暂停")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("切至浮窗") { presentationMode = .floatingDock }
                                .controlSize(.small)
                        }
                    } else {
                        Toggle(isOn: $nativeDynamicIslandAgentAlerts) {
                            Label("Agent 审批与完成通知", systemImage: "bell.badge")
                        }

                        HStack(spacing: 8) {
                            Circle()
                                .fill(nativeIsland.isActivityActive ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(nativeIsland.statusDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("测试") { NativeDynamicIslandController.shared.sendTestAgentNotification() }
                                .controlSize(.small)
                            Button("重连") { NativeDynamicIslandController.shared.restartIsland() }
                                .controlSize(.small)
                            if nativeIsland.isActivityActive {
                                Button {
                                    NativeDynamicIslandController.shared.dismissCurrentTransient()
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .controlSize(.small)
                                .help("收起当前灵动岛")
                            }
                        }
                    }
                }
            }

            Section {
                // 统一液态玻璃（同时作用于刘海、侧边栏、菜单栏）与悬浮歌词切换
                Picker("调节对象", selection: glassTargetBinding) {
                    Label("全局玻璃", systemImage: "sparkles.rectangle.stack").tag(HarborGlassTarget.notch)
                    Label("悬浮歌词", systemImage: "quote.bubble").tag(HarborGlassTarget.desktopLyrics)
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                // 3 套精简玻璃预设：上黑下透 / 液态玻璃（随日间与夜间模式自动切换通透/黑曜质感）/ 经典纯黑
                HStack(spacing: 8) {
                    ForEach(NotchGlassPreset.selectableCases) { preset in
                        let selected = activePreset(for: glassTarget).canonical == preset
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.78)) {
                                applyGlassPreset(preset, to: glassTarget)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: preset.symbol)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .scaleEffect(selected ? 1.08 : 1.0)
                                Text(preset.title)
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(selected ? Color.primary.opacity(0.16) : Color.primary.opacity(0.045))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(selected ? Color.primary.opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                            .scaleEffect(selected ? 1.01 : 0.99)
                        }
                        .buttonStyle(HarborSettingsPressStyle())
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.78), value: activePreset(for: glassTarget).canonical)

                Group {
                    Slider(value: activeTransparencyBinding(for: glassTarget), in: 0.10...1.0, step: 0.02) {
                        HStack {
                            Label("通透度", systemImage: "drop.halffull")
                            Spacer()
                            Text(activeTransparencyBinding(for: glassTarget).wrappedValue, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: activeFrostBinding(for: glassTarget), in: 0.0...1.0, step: 0.02) {
                        HStack {
                            Label("磨砂度", systemImage: "aqi.medium")
                            Spacer()
                            Text(activeFrostBinding(for: glassTarget).wrappedValue, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: activeReadabilityBinding(for: glassTarget), in: 0.0...1.0, step: 0.02) {
                        HStack {
                            Label("可读性保护", systemImage: "text.viewfinder")
                            Spacer()
                            Text(activeReadabilityBinding(for: glassTarget).wrappedValue, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: activeEdgeHighlightBinding(for: glassTarget), in: 0.0...1.0, step: 0.02) {
                        HStack {
                            Label("边缘高光", systemImage: "sun.max")
                            Spacer()
                            Text(activeEdgeHighlightBinding(for: glassTarget).wrappedValue, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(activeBorderlessBinding(for: glassTarget).wrappedValue)

                    Toggle(isOn: activeBorderlessBinding(for: glassTarget)) {
                        Label("无边框模式（仅隐藏玻璃描边）", systemImage: "rectangle.dashed")
                    }

                    DisclosureGroup(isExpanded: $showAdvancedOptics) {
                        if glassTarget == .notch {
                            Slider(value: $bottomCaustics, in: 0.0...1.0, step: 0.02) {
                                HStack {
                                    Label("底部焦散", systemImage: "sparkles")
                                    Spacer()
                                    Text(bottomCaustics, format: .percent.precision(.fractionLength(0)))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: Binding(
                                get: { topDarkness },
                                set: { newValue in
                                    topDarkness = newValue
                                    notchGlassUserCustomized = true
                                }
                            ), in: 0.0...1.0, step: 0.02) {
                                HStack {
                                    Label("顶部压黑", systemImage: "rectangle.tophalf.filled")
                                    Spacer()
                                    Text(topDarkness, format: .percent.precision(.fractionLength(0)))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: Binding(
                                get: { blackCoverage },
                                set: { newValue in
                                    blackCoverage = newValue
                                    notchGlassUserCustomized = true
                                }
                            ), in: 0.0...0.85, step: 0.02) {
                                HStack {
                                    Label("过渡范围", systemImage: "arrow.down.to.line")
                                    Spacer()
                                    Text(blackCoverage, format: .percent.precision(.fractionLength(0)))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: Binding(get: { liquidCornerRadius }, set: { newValue in
                                liquidCornerRadius = newValue
                                dockGlassCornerRadius = newValue
                            }), in: 16...32, step: 1) {
                                HStack {
                                    Label("圆角", systemImage: "square.dashed")
                                    Spacer()
                                    Text("\(Int(liquidCornerRadius)) pt")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: $notchOpenSpeed, in: 0.18...0.75, step: 0.02) {
                                HStack {
                                    Label("展开速度", systemImage: "gauge.with.needle")
                                    Spacer()
                                    Text("\(notchOpenSpeed, specifier: "%.2f")s")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: $notchCloseSpeed, in: 0.16...0.75, step: 0.02) {
                                HStack {
                                    Label("收起速度", systemImage: "arrow.uturn.backward.circle")
                                    Spacer()
                                    Text("\(notchCloseSpeed, specifier: "%.2f")s")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            if #available(macOS 14.0, *) {
                                Toggle(isOn: Binding(
                                    get: { desktopRefractionEnabled || requestingRefractionAccess },
                                    set: { enabled in
                                        refractionNeedsPermission = false
                                        guard enabled else {
                                            desktopRefractionEnabled = false
                                            return
                                        }
                                        requestingRefractionAccess = true
                                        Task { @MainActor in
                                            let allowed = await Task.detached(priority: .userInitiated) {
                                                CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
                                            }.value
                                            desktopRefractionEnabled = allowed
                                            refractionNeedsPermission = !allowed
                                            requestingRefractionAccess = false
                                        }
                                    }
                                )) {
                                    Label("实时背景折射与色散", systemImage: "sparkles.rectangle.stack")
                                }
                                .disabled(requestingRefractionAccess)
                                if refractionNeedsPermission {
                                    Text("请在系统「屏幕与系统音频录制」权限中允许本应用。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else if glassTarget == .floatingDock {
                            Slider(value: $bottomCaustics, in: 0.0...1.0, step: 0.02) {
                                HStack {
                                    Label("底部焦散", systemImage: "sparkles")
                                    Spacer()
                                    Text(bottomCaustics, format: .percent.precision(.fractionLength(0)))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: Binding(get: { dockGlassCornerRadius }, set: { newValue in
                                liquidCornerRadius = newValue
                                dockGlassCornerRadius = newValue
                            }), in: 16...32, step: 1) {
                                HStack {
                                    Label("圆角", systemImage: "square.dashed")
                                    Spacer()
                                    Text("\(Int(dockGlassCornerRadius)) pt")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: $notchOpenSpeed, in: 0.18...0.75, step: 0.02) {
                                HStack {
                                    Label("展开速度", systemImage: "gauge.with.needle")
                                    Spacer()
                                    Text("\(notchOpenSpeed, specifier: "%.2f")s")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Slider(value: $notchCloseSpeed, in: 0.16...0.75, step: 0.02) {
                                HStack {
                                    Label("收起速度", systemImage: "arrow.uturn.backward.circle")
                                    Spacer()
                                    Text("\(notchCloseSpeed, specifier: "%.2f")s")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Slider(value: $lyricsGlassCornerRadius, in: 12...30, step: 1) {
                                HStack {
                                    Label("托盘圆角", systemImage: "square.dashed")
                                    Spacer()
                                    Text("\(Int(lyricsGlassCornerRadius)) pt")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        }
                    } label: {
                        Label("进阶调节", systemImage: "slider.horizontal.3")
                    }
                }
                .disabled(activePreset(for: glassTarget) == .pureBlack)

                if glassTarget == .desktopLyrics {
                    Toggle(isOn: $desktopLyricsShowAlbumDisc) {
                        Label("悬浮歌词显示旋转专辑", systemImage: "opticaldisc")
                    }
                }
                HStack {
                    Spacer()
                    Button {
                        restoreGlassDefaults(for: glassTarget)
                    } label: {
                        Label("恢复默认", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    .controlSize(.small)
                }
            } header: {
                HarborSectionHeader("液态玻璃")
            }

            Section {
                Defaults
                    .Toggle("Player tinting", key: .playerColorTinting)
                Defaults.Toggle(key: .lightingEffect) {
                    Text("Enable blur effect behind album art")
                }
                Picker("Slider color", selection: $sliderColor) {
                    ForEach(SliderColorEnum.allCases, id: \.self) { option in
                        Text(LocalizedStringKey(option.rawValue)).tag(option)
                    }
                }
            } header: {
                HarborSectionHeader("Media")
            }

        }
        .tint(.primary)
        .navigationTitle("Appearance")
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: presentationMode)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: collapsedStyle)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: glassTargetRaw)
    }

    private func activePreset(for target: HarborGlassTarget) -> NotchGlassPreset {
        switch target {
        case .notch: return glassPreset
        case .floatingDock: return dockGlassPreset
        case .desktopLyrics: return lyricsGlassPreset
        }
    }

    private func activeTransparencyBinding(for target: HarborGlassTarget) -> Binding<Double> {
        switch target {
        case .notch, .floatingDock:
            return Binding(
                get: { target == .floatingDock ? dockGlassTransparency : transparency },
                set: { newValue in
                    transparency = newValue
                    dockGlassTransparency = newValue
                    notchGlassUserCustomized = true
                    dockGlassUserCustomized = true
                }
            )
        case .desktopLyrics:
            return Binding(
                get: { lyricsGlassTransparency },
                set: { newValue in
                    lyricsGlassTransparency = newValue
                    lyricsGlassUserCustomized = true
                }
            )
        }
    }

    private func activeFrostBinding(for target: HarborGlassTarget) -> Binding<Double> {
        target == .desktopLyrics ? $lyricsGlassFrost : $liquidFrost
    }

    private func activeReadabilityBinding(for target: HarborGlassTarget) -> Binding<Double> {
        target == .desktopLyrics ? $lyricsGlassReadability : $liquidReadability
    }

    private func activeEdgeHighlightBinding(for target: HarborGlassTarget) -> Binding<Double> {
        target == .desktopLyrics ? $lyricsGlassEdgeHighlight : $edgeHighlight
    }

    private func activeBorderlessBinding(for target: HarborGlassTarget) -> Binding<Bool> {
        switch target {
        case .notch, .floatingDock:
            return Binding(
                get: { target == .floatingDock ? dockGlassBorderless : notchGlassBorderless },
                set: { newValue in
                    notchGlassBorderless = newValue
                    dockGlassBorderless = newValue
                }
            )
        case .desktopLyrics: return $lyricsGlassBorderless
        }
    }

    private func restoreGlassDefaults(for target: HarborGlassTarget) {
        // Only reset the selected material. Do not modify screen capture consent.
        switch target {
        case .notch, .floatingDock:
            Defaults.reset(
                .notchGlassPreset, .notchGlassUserCustomized, .siriGlassEnabled,
                .siriGlassTransparency, .siriGlassIntensity, .notchTopDarkness, .notchBlackCoverage,
                .notchEdgeHighlight, .notchBottomCaustics, .notchGlassBorderless,
                .liquidGlassCornerRadius, .liquidGlassFrost, .liquidGlassReadability, .notchOpenSpeed, .notchCloseSpeed,
                .dockGlassPreset, .dockGlassUserCustomized, .dockGlassTransparency,
                .dockGlassBorderless, .dockGlassCornerRadius
            )
        case .desktopLyrics:
            Defaults.reset(
                .lyricsGlassPreset, .lyricsGlassUserCustomized, .lyricsGlassTransparency,
                .lyricsGlassFrost, .lyricsGlassReadability, .lyricsGlassEdgeHighlight,
                .lyricsGlassBorderless, .lyricsGlassCornerRadius, .desktopLyricsShowAlbumDisc
            )
        }
    }

    private func applyGlassPreset(_ preset: NotchGlassPreset, to target: HarborGlassTarget) {
        switch target {
        case .notch, .floatingDock:
            let wasBlack = glassPreset == .pureBlack || dockGlassPreset == .pureBlack
            // 统一同步刘海、侧边栏与菜单栏的液态玻璃风格
            glassPreset = preset
            dockGlassPreset = preset
            switch preset {
            case .siriFade:
                notchGlassUserCustomized = true
                dockGlassUserCustomized = true
                siriGlassEnabled = true
                transparency = 0.86
                dockGlassTransparency = 0.86
                liquidFrost = 0.20
                liquidReadability = 0.50
                topDarkness = 0.96
                blackCoverage = 0.40
                edgeHighlight = 0.72
                bottomCaustics = 0.14
                notchGlassBorderless = false
                dockGlassBorderless = false
                siriGlassIntensity = 0.35
            case .clearFlow, .obsidian, .borderless:
                // Pure black forces borderless presentation, not a permanent preference.
                if wasBlack {
                    notchGlassBorderless = false
                    dockGlassBorderless = false
                }
                glassPreset = .clearFlow
                dockGlassPreset = .clearFlow
                notchGlassUserCustomized = false
                dockGlassUserCustomized = false
                siriGlassEnabled = true
                transparency = 0.82
                dockGlassTransparency = 0.82
                liquidFrost = 0.24
                liquidReadability = 0.55
                topDarkness = 0.24
                blackCoverage = 0.16
                edgeHighlight = 0.85
                bottomCaustics = 0.15
                siriGlassIntensity = 0.45
            case .pureBlack:
                notchGlassUserCustomized = true
                dockGlassUserCustomized = true
                siriGlassEnabled = false
                transparency = 0.0
                dockGlassTransparency = 0.0
                topDarkness = 1.0
                blackCoverage = 1.0
                edgeHighlight = 0.0
                bottomCaustics = 0.0
                notchGlassBorderless = true
                dockGlassBorderless = true
                siriGlassIntensity = 0.0
            }
        case .desktopLyrics:
            lyricsGlassPreset = preset
            lyricsGlassFrost = preset == .siriFade ? 0.20 : 0.24
            lyricsGlassReadability = preset == .siriFade ? 0.50 : 0.55
            lyricsGlassEdgeHighlight = preset == .siriFade ? 0.72 : 0.85
            switch preset {
            case .siriFade:
                lyricsGlassUserCustomized = true
                lyricsGlassTransparency = 0.84
                lyricsGlassBorderless = false
            case .clearFlow:
                lyricsGlassUserCustomized = false
                lyricsGlassTransparency = 0.78
                lyricsGlassBorderless = false
            case .borderless:
                lyricsGlassUserCustomized = false
                lyricsGlassTransparency = 0.86
                lyricsGlassBorderless = true
            case .obsidian:
                lyricsGlassUserCustomized = true
                lyricsGlassTransparency = 0.50
                lyricsGlassBorderless = false
            case .pureBlack:
                lyricsGlassUserCustomized = true
                lyricsGlassTransparency = 0.0
                lyricsGlassBorderless = true
            }
        }
    }

    private func edgeSymbol(_ edge: HarborFloatingDockEdge) -> String {
        switch edge {
        case .left: "arrow.left.to.line"
        case .right: "arrow.right.to.line"
        case .top: "arrow.up.to.line"
        case .bottom: "arrow.down.to.line"
        }
    }

    func checkVideoInput() -> Bool {
        if AVCaptureDevice.default(for: .video) != nil {
            return true
        }

        return false
    }
}

struct Advanced: View {
    @HarborAccent private var harborAccent
    @Default(.useCustomAccentColor) var useCustomAccentColor
    @Default(.customAccentColorData) var customAccentColorData
    @Default(.showOnLockScreen) var showOnLockScreen
    @Default(.hideFromScreenRecording) var hideFromScreenRecording
    
    @State private var customAccentColor: Color = .accentColor
    @State private var selectedPresetColor: PresetAccentColor? = nil
    
    // macOS accent colors
    enum PresetAccentColor: String, CaseIterable, Identifiable {
        case blue = "Blue"
        case purple = "Purple"
        case pink = "Pink"
        case red = "Red"
        case orange = "Orange"
        case yellow = "Yellow"
        case green = "Green"
        case graphite = "Graphite"
        
        var id: String { self.rawValue }
        
        var color: Color {
            switch self {
            case .blue: return Color(red: 0.0, green: 0.478, blue: 1.0)
            case .purple: return Color(red: 0.686, green: 0.322, blue: 0.871)
            case .pink: return Color(red: 1.0, green: 0.176, blue: 0.333)
            case .red: return Color(red: 1.0, green: 0.271, blue: 0.227)
            case .orange: return Color(red: 1.0, green: 0.584, blue: 0.0)
            case .yellow: return Color(red: 1.0, green: 0.8, blue: 0.0)
            case .green: return Color(red: 0.4, green: 0.824, blue: 0.176)
            case .graphite: return Color(red: 0.557, green: 0.557, blue: 0.576)
            }
        }
    }
    
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    // Toggle between system and custom
                    Picker("Accent color", selection: $useCustomAccentColor) {
                        Text("System").tag(false)
                        Text("Custom").tag(true)
                    }
                    .pickerStyle(.segmented)
                    
                    if !useCustomAccentColor {
                        // System accent info
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                AccentCircleButton(
                                    isSelected: true,
                                    color: .accentColor,
                                    isSystemDefault: true
                                ) {}
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Using System Accent")
                                        .font(.body)
                                    Text("Your macOS system accent color")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    } else {
                        // Custom color options
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Color Presets")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.secondary)
                            
                            HStack(spacing: 12) {
                                ForEach(PresetAccentColor.allCases) { preset in
                                    AccentCircleButton(
                                        isSelected: selectedPresetColor == preset,
                                        color: preset.color,
                                        isMulticolor: false
                                    ) {
                                        selectedPresetColor = preset
                                        customAccentColor = preset.color
                                        saveCustomColor(preset.color)
                                        forceUiUpdate()
                                    }
                                }
                                Spacer()
                            }
                            
                            Divider()
                                .padding(.vertical, 4)
                            
                            // Custom color picker
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Pick a Color")
                                        .font(.body)
                                    Text("Choose any color")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                
                                Spacer()
                                
                                ColorPicker(selection: Binding(
                                    get: { customAccentColor },
                                    set: { newColor in
                                        customAccentColor = newColor
                                        selectedPresetColor = nil
                                        saveCustomColor(newColor)
                                        forceUiUpdate()
                                    }
                                ), supportsOpacity: false) {
                                    ZStack {
                                        Circle()
                                            .fill(customAccentColor)
                                            .frame(width: 32, height: 32)
                                        
                                        if selectedPresetColor == nil {
                                            Circle()
                                                .strokeBorder(.primary.opacity(0.3), lineWidth: 2)
                                                .frame(width: 32, height: 32)
                                        }
                                    }
                                }
                                .labelsHidden()
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                HarborSectionHeader("Accent color")
            } footer: {
                Text("Choose between your system accent color or customize it with your own selection.")
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
            .onAppear {
                initializeAccentColorState()
            }
            
            Section {
                Defaults.Toggle(key: .enableShadow) {
                    Text("Enable window shadow")
                }
                Defaults.Toggle(key: .cornerRadiusScaling) {
                    Text("Corner radius scaling")
                }
            } header: {
                HarborSectionHeader("Window Appearance")
            }
            
            Section {
                Defaults.Toggle(key: .showOnLockScreen) {
                    Text("Show notch on lock screen")
                }
                Defaults.Toggle(key: .hideFromScreenRecording) {
                    Text("Hide from screen recording")
                }
            } header: {
                HarborSectionHeader("Window Behavior")
            }
        }
        .accentColor(harborAccent)
        .navigationTitle("Advanced")
        .onAppear {
            loadCustomColor()
        }
    }
    
    private func forceUiUpdate() {
        // Force refresh the UI
        DispatchQueue.main.async {
        }
    }
    
    private func saveCustomColor(_ color: Color) {
        let nsColor = NSColor(color)
        if let colorData = try? NSKeyedArchiver.archivedData(withRootObject: nsColor, requiringSecureCoding: false) {
            Defaults[.customAccentColorData] = colorData
            forceUiUpdate()
        }
    }
    
    private func loadCustomColor() {
        if let colorData = Defaults[.customAccentColorData],
           let nsColor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: colorData) {
            customAccentColor = Color(nsColor: nsColor)
            
            // Check if loaded color matches a preset
            selectedPresetColor = nil
            for preset in PresetAccentColor.allCases {
                if colorsAreEqual(Color(nsColor: nsColor), preset.color) {
                    selectedPresetColor = preset
                    break
                }
            }
        }
    }
    
    private func colorsAreEqual(_ color1: Color, _ color2: Color) -> Bool {
        let nsColor1 = NSColor(color1).usingColorSpace(.sRGB) ?? NSColor(color1)
        let nsColor2 = NSColor(color2).usingColorSpace(.sRGB) ?? NSColor(color2)
        
        return abs(nsColor1.redComponent - nsColor2.redComponent) < 0.01 &&
               abs(nsColor1.greenComponent - nsColor2.greenComponent) < 0.01 &&
               abs(nsColor1.blueComponent - nsColor2.blueComponent) < 0.01
    }
    
    private func initializeAccentColorState() {
        if !useCustomAccentColor {
            selectedPresetColor = nil // Multicolor is selected when useCustomAccentColor is false
        } else {
            loadCustomColor()
        }
    }
}

// MARK: - Accent Circle Button Component
struct AccentCircleButton: View {
    let isSelected: Bool
    let color: Color
    var isSystemDefault: Bool = false
    var isMulticolor: Bool = false
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            ZStack {
                // Color circle
                Circle()
                    .fill(color)
                    .frame(width: 32, height: 32)
                
                // Subtle border
                Circle()
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    .frame(width: 32, height: 32)
                
                // Apple-style highlight ring around the middle when selected
                if isSelected {
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(0.5),
                            lineWidth: 2
                        )
                        .frame(width: 28, height: 28)
                }
            }
        }
        .buttonStyle(NotchControlStyle())
        .help(isSystemDefault ? "Use your macOS system accent color" : "")
    }
}

struct Shortcuts: View {
    @HarborAccent private var harborAccent
    var body: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Toggle Notch Open:", name: .toggleNotchOpen)
                KeyboardShortcuts.Recorder("Agent 语音回复", name: .agentVoiceReply)
                KeyboardShortcuts.Recorder("显示或隐藏桌面歌词", name: .openFoliaLyrics)
            }
        }
        .accentColor(harborAccent)
        .navigationTitle("Shortcuts")
    }
}

func proFeatureBadge() -> some View {
    Text("Upgrade to Pro")
        .foregroundStyle(Color(red: 0.545, green: 0.196, blue: 0.98))
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 4).stroke(
                Color(red: 0.545, green: 0.196, blue: 0.98), lineWidth: 1))
}

func comingSoonTag() -> some View {
    Text("Coming soon")
        .foregroundStyle(.secondary)
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Color(nsColor: .secondarySystemFill))
        .clipShape(.capsule)
}

func customBadge(text: LocalizedStringKey) -> some View {
    Text(text)
        .foregroundStyle(.secondary)
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Color(nsColor: .secondarySystemFill))
        .clipShape(.capsule)
}

func warningBadge(_ text: LocalizedStringKey, _ description: LocalizedStringKey) -> some View {
    Section {
        HStack(spacing: 12) {
            HarborIcon(systemName: "exclamationmark.triangle.fill")
                .harborFont(22)
                .foregroundStyle(.yellow)
            VStack(alignment: .leading) {
                Text(text)
                    .font(.headline)
                Text(description)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

#Preview {
    HUD()
}

private struct AgentSuggestionSettings: View {
    @AppStorage(AgentCompletionHaloSettings.durationKey) private var completionHaloDuration = AgentCompletionHaloSettings.defaultDuration
    @AppStorage(AgentVoiceEngine.preferenceKey) private var voiceEngine = AgentVoiceEngine.onDevice
    @AppStorage(AgentReplyMotionSettings.enabledKey) private var headReplies = false
    @AppStorage(AgentReplyMotionSettings.testedKey) private var headRepliesTested = false
    @AppStorage(AgentQuickReplySource.preferenceKey) private var quickReplySource = AgentQuickReplySource.current
    @AppStorage(AgentQuickReplySource.customRepliesKey) private var customReplyData = Data()
    @AppStorage(AgentSuggestionAPI.endpointKey) private var savedEndpoint = ""
    @AppStorage(AgentSuggestionAPI.modelKey) private var savedModel = ""
    @AppStorage(AgentSuggestionAPI.autoGenerateKey) private var autoGenerate = false
    private struct CustomReplyDraft: Identifiable {
        let id = UUID()
        var title = ""
        var body = ""
    }

    @State private var customReplies: [CustomReplyDraft] = []
    @State private var endpoint = ""
    @State private var model = ""
    @State private var newKey = ""
    @State private var hasKey = false
    @State private var status: String?
    @ObservedObject private var deepSeekBalance = DeepSeekBalanceStore.shared
    @State private var deepSeekKey = ""
    @State private var deepSeekSaveStatus: String?
    @State private var desktopApprovalAccess: Bool?
    @State private var accessibilitySettingsRevision = 0
    @State private var customRepliesLoaded = false
    @State private var customReplySaveState: String?
    @FocusState private var focusedReplyBody: UUID?

    var body: some View {
        Form {
            Section("Codex 桌面审批") {
                LabeledContent("原生审批卡片") {
                    HStack(spacing: 8) {
                        if desktopApprovalAccess == true {
                            HarborLabel("已开启", systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                        } else if desktopApprovalAccess == false {
                            Text("待授权").foregroundStyle(.secondary)
                        }
                        Button("打开系统授权设置", action: openAccessibilitySettings)
                            .buttonStyle(HarborSystemButtonStyle(.bordered))
                            .accessibilityIdentifier("settings-codex-accessibility")
                    }
                }
                if desktopApprovalAccess != true {
                    Group {
                        if #available(macOS 27.3, *) {
                            Text("在系统授权页找到 Notch Harbor。如果可以选择应用，请仅选择 Codex。")
                        } else {
                            Text("在系统设置中为 Notch Harbor 开启辅助功能。")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Section("任务完成提醒") {
                HStack(spacing: 12) {
                    Slider(value: $completionHaloDuration, in: AgentCompletionHaloSettings.durationRange, step: 1) {
                        HarborLabel("完成流光时长", systemImage: "sparkle")
                    }
                    Group {
                        if completionHaloDuration == 0 { Text("关闭流光") }
                        else { Text("\(Int(completionHaloDuration)) 秒") }
                    }
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
                HStack {
                    Text("灵动岛形态下环绕全岛荧光，收起或刘海形态下沿刘海边缘发光。调到 0 可关闭。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("预览荧光效果") {
                        NotificationCenter.default.post(name: .previewAgentCompletionHalo, object: nil)
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    .controlSize(.small)
                }
            }
            AgentQuotaSettingsSection()
            Section("更多回复方式") {
                DisclosureGroup("快捷回复、语音与 AirPods 头动") {
                    Picker("快捷回复来源", selection: $quickReplySource) {
                        Text("默认快捷回复").tag(AgentQuickReplySource.standard)
                        Text("兼容 API").tag(AgentQuickReplySource.api)
                        Text("自定义快捷回复").tag(AgentQuickReplySource.custom)
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings-agent-quick-reply-source")
                    if quickReplySource == .api {
                        TextField("API 地址", text: $endpoint, prompt: Text(verbatim: "https://api.openai.com/v1"))
                        TextField("模型名称", text: $model)
                        SecureField("API 密钥", text: $newKey, prompt: Text(LocalizedStringKey(hasKey ? "已保存，留空保留" : "输入密钥")))
                        HStack {
                            Button("保存", action: save)
                            if hasKey {
                                Button("删除密钥", role: .destructive) {
                                    if AgentSuggestionAPI.removeKey() { hasKey = false; status = "密钥已删除" }
                                    else { status = "钥匙串未能删除密钥" }
                                }
                            }
                        }
                        Toggle("任务完成时自动生成建议", isOn: $autoGenerate)
                            .disabled(!hasKey || savedEndpoint.isEmpty || savedModel.isEmpty)
                        if let status {
                            Text(LocalizedStringKey(status)).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if quickReplySource == .custom {
                        customReplyEditor
                    }
                    Divider()
                    Picker("语音转文字", selection: $voiceEngine) {
                        Text("本机听写").tag(AgentVoiceEngine.onDevice)
                        Text("豆包输入法").tag(AgentVoiceEngine.doubao)
                    }
                    Toggle("AirPods 转头选择、点头确认", isOn: $headReplies)
                    if headReplies {
                        HStack {
                            Text(headRepliesTested ? "头动测试已通过" : "需完成三项头动动作测试")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(LocalizedStringKey(headRepliesTested ? "重新测试" : "开始测试")) {
                                UnifiedActivities.shared.previewAgentReplyMotion()
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .onChange(of: headReplies) { _, enabled in
            if enabled && !headRepliesTested { UnifiedActivities.shared.previewAgentReplyMotion() }
        }
        .formStyle(.grouped)
        .navigationTitle("Agent")
        .task(id: accessibilitySettingsRevision) {
            await refreshDesktopApprovalAccess()
            guard accessibilitySettingsRevision > 0 else { return }
            let deadline = ContinuousClock.now + .seconds(45)
            while desktopApprovalAccess != true && ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                await refreshDesktopApprovalAccess()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { @MainActor in await refreshDesktopApprovalAccess() }
        }
        .onChange(of: quickReplySource) { _, source in
            if source == .custom { loadCustomReplies() }
        }
        .onChange(of: normalizedCustomReplies) { _, _ in customReplySaveState = nil }
        .onAppear {
            endpoint = savedEndpoint
            model = savedModel
            hasKey = AgentSuggestionAPI.key() != nil
            if quickReplySource == .custom { loadCustomReplies() }
        }
    }

    private func openAccessibilitySettings() {
        if desktopApprovalAccess != true {
            XPCHelperClient.shared.requestAccessibilityAuthorization()
        }
        let pane = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
        if !NSWorkspace.shared.open(pane) {
            let privacy = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
            NSWorkspace.shared.open(privacy)
        }
        accessibilitySettingsRevision += 1
    }

    private func refreshDesktopApprovalAccess() async {
        desktopApprovalAccess = await XPCHelperClient.shared.isAccessibilityAuthorized()
    }

    private func loadCustomReplies() {
        guard !customRepliesLoaded else { return }
        customRepliesLoaded = true
        customReplies = AgentQuickReplySource.customReplies(from: customReplyData).map {
            CustomReplyDraft(title: $0.title, body: $0.body)
        }
        if customReplies.isEmpty { customReplies = [CustomReplyDraft()] }
    }

    @ViewBuilder
    private var customReplyEditor: some View {
        ForEach($customReplies) { $reply in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("短标题（选填）", text: $reply.title)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("settings-custom-reply-title")
                    Button(role: .destructive) {
                        let id = reply.id
                        customReplies.removeAll { $0.id == id }
                        if customReplies.isEmpty { customReplies = [CustomReplyDraft()] }
                        customReplySaveState = nil
                    } label: {
                        HarborIcon(systemName: "minus.circle")
                    }
                    .buttonStyle(HarborSystemButtonStyle(.borderless))
                    .accessibilityLabel("移除此回复")
                    .accessibilityIdentifier("settings-remove-custom-reply")
                }
                TextField("发送给 Agent 的完整回复", text: $reply.body, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                    .focused($focusedReplyBody, equals: reply.id)
                    .accessibilityIdentifier("settings-custom-reply-body")
            }
            .padding(.vertical, 2)
        }
        HStack(spacing: 8) {
            Button(action: addCustomReply) {
                HarborLabel("添加快捷回复", systemImage: "plus")
            }
            .buttonStyle(HarborSystemButtonStyle(.bordered))
            .disabled(customReplies.count >= AgentQuickReplySource.maximumChoices)
            .accessibilityIdentifier("settings-add-custom-reply")
            Spacer()
            Button("保存快捷回复", action: saveCustomReplies)
                .buttonStyle(HarborSystemButtonStyle(.prominent))
                .disabled(normalizedCustomReplies == AgentQuickReplySource.customReplies(from: customReplyData))
                .accessibilityIdentifier("settings-save-custom-replies")
        }
        if let customReplySaveState {
            Text(LocalizedStringKey(customReplySaveState)).font(.caption).foregroundStyle(.secondary)
        } else {
            Text("填写完整回复后保存。短标题可留空，最多保存三条。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func addCustomReply() {
        let reply = CustomReplyDraft()
        customReplies.append(reply)
        customReplySaveState = nil
        focusedReplyBody = reply.id
    }

    private func saveCustomReplies() {
        let options = normalizedCustomReplies
        guard let encoded = try? JSONEncoder().encode(options) else {
            customReplySaveState = "快捷回复保存失败"
            return
        }
        customReplyData = encoded
        customReplySaveState = "快捷回复已保存"
    }

    private var normalizedCustomReplies: [AgentReplyOption] {
        AgentQuickReplySource.normalizedCustomReplies(customReplies.map {
            AgentReplyOption(title: $0.title, body: $0.body)
        })
    }

    private func save() {
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AgentSuggestionAPI.endpoint(endpoint) != nil, !value.isEmpty else {
            status = "请输入 HTTPS API 地址和模型名称"
            return
        }
        let trimmedKey = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty || hasKey else { status = "请输入 API 密钥"; return }
        if !trimmedKey.isEmpty {
            guard AgentSuggestionAPI.saveKey(trimmedKey) else { status = "钥匙串未能保存密钥"; return }
            hasKey = true
        }
        savedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        savedModel = value
        newKey = ""
        status = "已保存"
    }
}

// MARK: - iOS settings chrome

/// iOS 的分区标题：13 pt 半粗、次要灰、不强转大小写。macOS 的 Form 会把标题
/// 做成又小又淡的全大写，十几行排下来像一组分隔符；iOS 的标题是一个安静的
/// 说明，读起来是"这一段是什么"，而不是"下面还有内容"。
struct HarborSectionHeader: View {
    private let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.bottom, 2)
    }
}

/// iOS 的开关：44 × 26 胶囊配 22 pt 圆钮。系统在 macOS 上给的是 38 × 22 的
/// 扁片，塞进一长列设置项里明显小一号，拨动时也没有 iOS 那种"钮先到位、
/// 轨道再收尾"的回弹。
struct HarborIOSToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trackOn: Color { colorScheme == .dark ? Color(white: 0.9) : .black }
    private var knobOn: Color { colorScheme == .dark ? .black : .white }
    private var trackOff: Color { Color.primary.opacity(0.16) }

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
            switchTrack(configuration)
        }
        .contentShape(Rectangle())
        .onTapGesture { flip(configuration) }
        // Hand-rolled rather than `accessibilityRepresentation`: a nested
        // Toggle would be rendered with this same style again and recurse.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
        .accessibilityValue(Text(configuration.isOn ? "已打开" : "已关闭"))
        .accessibilityAction { flip(configuration) }
    }

    private func switchTrack(_ configuration: Configuration) -> some View {
        ZStack(alignment: configuration.isOn ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(configuration.isOn ? trackOn : trackOff)
            Circle()
                .fill(configuration.isOn ? knobOn : .white)
                .shadow(color: .black.opacity(configuration.isOn ? 0.10 : 0.18),
                        radius: 1.2, y: 0.6)
                .padding(2)
        }
        .frame(width: 43, height: 24)
        .animation(reduceMotion ? nil : HarborMotion.bouncy, value: configuration.isOn)
    }

    private func flip(_ configuration: Configuration) {
        configuration.isOn.toggle()
    }
}
