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
        case .agent: "账号授权、额度同步、审批与快捷回复"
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
    @ObservedObject var previewSession = SettingsPreviewSession()
    @State private var page: HarborSettingsPage = .appearance
    @State private var pageStep: Int = 1
    @State private var hoveredPage: HarborSettingsPage?
    @Namespace private var sidebarSelection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var updaterController: SPUStandardUpdaterController? = nil
    var onLanguageChanged: (String) -> Void = { _ in }

    private var panelPaper: Color { Color(white: colorScheme == .dark ? 0.085 : 0.985) }
    private var sidebarPaper: Color { Color(white: colorScheme == .dark ? 0.12 : 0.942) }
    private var monochromeInk: Color { colorScheme == .dark ? .white : .black }
    private var reverseInk: Color { colorScheme == .dark ? .black : .white }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 184)
                .background(sidebarPaper)

            VStack(alignment: .leading, spacing: 0) {
                heading
                if page == .appearance {
                    HarborAppearancePreviewStage(liveModel: previewSession.liveModel)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 10)
                }
                ZStack {
                    pageContent
                        .id(page)
                        .transition(pagePushTransition)
                }
                .scrollContentBackground(.hidden)
                .formStyle(.grouped)
                .environment(\.defaultMinListRowHeight, 36)
                .contentMargins(.top, 6, for: .scrollContent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : HarborMotion.snappy, value: page)
            }
            .padding(.top, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(panelPaper)
        }
        .frame(minWidth: 780, idealWidth: 920, maxWidth: .infinity, minHeight: 540, idealHeight: 700, maxHeight: .infinity)
        .background(panelPaper)
        .buttonStyle(HarborSystemButtonStyle(.automatic))
        .environment(\.locale, Locale(identifier: settingsLanguage))
        .tint(monochromeInk)
        .onChange(of: settingsLanguage, initial: true) { _, language in onLanguageChanged(language) }
    }

    private var pagePushTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let step = CGFloat(pageStep)
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: step * 14)),
            removal: .opacity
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
                    Text(presentationMode == .floatingDock ? "边缘浮窗 · 原生岛" : "刘海形态 · 液态玻璃")
                        .harborFont(9.5, weight: .medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) { page = item }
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
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(page.title)
                    .harborFont(28, weight: .bold)
                    .accessibilityAddTraits(.isHeader)
                Text(page.subtitle)
                    .harborFont(12, weight: .medium)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if page == .appearance {
                Picker("主界面形态", selection: $presentationMode) {
                    ForEach(HarborPresentationMode.allCases, id: \.rawValue) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 176)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 12)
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
    static var isManaged: Bool {
        Bundle.main.object(forInfoDictionaryKey: "HarborManagedLoginItem") as? Bool == true
    }
    static var managedEnabled: Bool {
        UserDefaults.standard.object(forKey: managedKey) as? Bool ?? true
    }
}

private struct HarborLoginItemControls: View {
    @AppStorage(HarborLoginItem.managedKey) private var managed = true
    @State private var status = SMAppService.mainApp.status
    @State private var failed = false

    var body: some View {
        if HarborLoginItem.isManaged {
            Toggle("Launch at login", isOn: $managed)
        } else {
            nativeControl
        }
    }

    @ViewBuilder
    private var nativeControl: some View {
        Toggle("Launch at login", isOn: Binding(
            get: { status == .enabled },
            set: { setEnabled($0) }
        ))
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        if status == .requiresApproval {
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
            if enabled { try service.register() }
            else { try service.unregister() }
        } catch {
            failed = true
        }
        refresh()
    }
}

struct GeneralSettings: View {
    @AppStorage(HarborMenuMetric.key) private var menuMetric: HarborMenuMetric = .quota
    @AppStorage(HarborWaveMetric.key) private var waveMetric: HarborWaveMetric = .cpu
    @Default(.menubarIcon) private var showsMenuIcon
    @State private var screens: [(uuid: String, name: String)] = NSScreen.screens.compactMap { screen in
        guard let uuid = screen.displayUUID else { return nil }
        return (uuid, screen.localizedName)
    }
    @ObservedObject var coordinator = BoringViewCoordinator.shared

    @Default(.minimumHoverDuration) var minimumHoverDuration
    @Default(.notchWeatherCity) private var notchWeatherCity
    @Default(.showIslandSideActivities) private var showIslandSideActivities
    @Default(.expandNotchForAlerts) private var expandNotchForAlerts
    @State private var weatherCityInput = ""
    @Default(.gestureSensitivity) var gestureSensitivity
    @Default(.nonNotchHeight) var nonNotchHeight
    @Default(.nonNotchHeightMode) var nonNotchHeightMode
    @Default(.notchHeight) var notchHeight
    @Default(.notchHeightMode) var notchHeightMode
    @Default(.showOnAllDisplays) var showOnAllDisplays
    @Default(.automaticallySwitchDisplay) var automaticallySwitchDisplay
    @Default(.enableGestures) var enableGestures
    @Default(.openNotchOnHover) var openNotchOnHover
    

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .menubarIcon) {
                    Text("Show menu bar icon")
                }
                .tint(.effectiveAccent)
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
                Defaults.Toggle(key: .showOnAllDisplays) {
                    Text("Show on all displays")
                }
                .onChange(of: showOnAllDisplays) {
                    NotificationCenter.default.post(
                        name: Notification.Name.showOnAllDisplaysChanged, object: nil)
                }
                Picker("Preferred display", selection: $coordinator.preferredScreenUUID) {
                    ForEach(screens, id: \.uuid) { screen in
                        Text(screen.name).tag(screen.uuid as String?)
                    }
                }
                .onChange(of: NSScreen.screens) {
                    screens = NSScreen.screens.compactMap { screen in
                        guard let uuid = screen.displayUUID else { return nil }
                        return (uuid, screen.localizedName)
                    }
                }
                .disabled(showOnAllDisplays)
                
                Defaults.Toggle(key: .automaticallySwitchDisplay) {
                    Text("Automatically switch displays")
                }
                    .onChange(of: automaticallySwitchDisplay) {
                        NotificationCenter.default.post(
                            name: Notification.Name.automaticallySwitchDisplayChanged, object: nil)
                    }
                    .disabled(showOnAllDisplays)
            } header: {
                HarborSectionHeader("System features")
            }

            Section {
                Picker(
                    selection: $notchHeightMode,
                    label:
                        Text("Notch height on notch displays")
                ) {
                    Text("Match real notch height")
                        .tag(WindowHeightMode.matchRealNotchSize)
                    Text("Match menu bar height")
                        .tag(WindowHeightMode.matchMenuBar)
                    Text("Custom height")
                        .tag(WindowHeightMode.custom)
                }
                .onChange(of: notchHeightMode) {
                    NotificationCenter.default.post(
                        name: Notification.Name.notchHeightChanged, object: nil)
                }
                if notchHeightMode == .custom {
                    Slider(value: $notchHeight, in: 15...45, step: 1) {
                        Text("Custom notch size - \(notchHeight, specifier: "%.0f")")
                    }
                    .onChange(of: notchHeight) {
                        NotificationCenter.default.post(
                            name: Notification.Name.notchHeightChanged, object: nil)
                    }
                }
                Picker("Notch height on non-notch displays", selection: $nonNotchHeightMode) {
                    Text("Match menubar height")
                        .tag(WindowHeightMode.matchMenuBar)
                    Text("Standard height (32 pt)")
                        .tag(WindowHeightMode.matchRealNotchSize)
                    Text("Custom height")
                        .tag(WindowHeightMode.custom)
                }
                .onChange(of: nonNotchHeightMode) {
                    NotificationCenter.default.post(
                        name: Notification.Name.notchHeightChanged, object: nil)
                }
                if nonNotchHeightMode == .custom {
                    Slider(value: $nonNotchHeight, in: 0...40, step: 1) {
                        Text("Custom notch size - \(nonNotchHeight, specifier: "%.0f")")
                    }
                    .onChange(of: nonNotchHeight) {
                        NotificationCenter.default.post(
                            name: Notification.Name.notchHeightChanged, object: nil)
                    }
                }
            } header: {
                HarborSectionHeader("Notch sizing")
            }

            NotchBehaviour()

            Section {
                Defaults.Toggle(key: .clipboardHistoryEnabled) {
                    Text("记录剪贴板历史")
                }
            } header: {
                HarborSectionHeader("剪贴板")
            } footer: {
                Text("最近 50 条，保存在本机，重启恢复。关闭或暂停后不记录新的复制内容，已有历史仍可使用；清空历史才会删除本机记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            gestureControls()

        }
        .accentColor(.effectiveAccent)
        .navigationTitle("General")
        .onChange(of: openNotchOnHover) {
            if !openNotchOnHover {
                enableGestures = true
            }
        }
    }

    @ViewBuilder
    func gestureControls() -> some View {
        Section {
            Defaults.Toggle(key: .enableGestures) {
                Text("Enable gestures")
            }
                .disabled(!openNotchOnHover)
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
        } footer: {
            Text(
                "展开后，在导航栏或面板空白处用双指左右滑动切页。启用收起手势后可双指上滑收起；关闭悬停展开时可双指下滑打开。"
            )
            .multilineTextAlignment(.leading)
            .foregroundStyle(.secondary)
            .font(.caption)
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
            HStack {
                TextField("天气城市（例如：北京）", text: $weatherCityInput)
                    .onSubmit { notchWeatherCity = weatherCityInput.trimmingCharacters(in: .whitespacesAndNewlines) }
                Button("保存") {
                    notchWeatherCity = weatherCityInput.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            .onAppear { weatherCityInput = notchWeatherCity }
            Text("日常天气显示在日历页。中国大陆城市收到新的官方气象预警时会弹出提醒。留空关闭天气。")
                .font(.caption).foregroundStyle(.secondary)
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
                .onChange(of: minimumHoverDuration) {
                    NotificationCenter.default.post(
                        name: Notification.Name.notchHeightChanged, object: nil)
                }
            }
        } header: {
            HarborSectionHeader("Notch behavior")
        }
    }
}

struct Charge: View {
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
        .accentColor(.effectiveAccent)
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
        .accentColor(.effectiveAccent)
        .navigationTitle("Device alerts")
    }
}

struct Media: View {
    @Default(.lyricLineCount) private var lyricLineCount
    @AppStorage("musicPageExtraHeight") private var musicPageExtraHeight = 0.0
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
                .onChange(of: mediaController) { _, _ in
                    NotificationCenter.default.post(
                        name: Notification.Name.mediaControllerChanged,
                        object: nil
                    )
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
                    Stepper(value: $waitInterval, in: 0...10, step: 1) {
                        HStack {
                            Text("Media inactivity timeout")
                            Spacer()
                            Text("\(Defaults[.waitInterval], specifier: "%.0f") seconds")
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
                } footer: {
                    Text("音乐页展开且正在播放时读取系统音频，首次使用会请求系统音频权限。")
                        .font(.caption).foregroundStyle(.secondary)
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
                Slider(value: $musicPageExtraHeight, in: 0...80, step: 4) {
                    Text("音乐页面高度 · +\(Int(musicPageExtraHeight))")
                }
                .onChange(of: musicPageExtraHeight) { NotificationCenter.default.post(name: .notchHeightChanged, object: nil) }
            } header: {
                HarborSectionHeader("Media controls")
            }  footer: {
                Text("Customize which controls appear in the music player. Volume expands when active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accentColor(.effectiveAccent)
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
                    CheckForUpdatesView(updater: updaterController.updater)
                }

                Button("开始灵动岛点击引导") {
                    NotificationCenter.default.post(name: .showOnboardingTutorial, object: "spotlight-only")
                }

                Button("权限设置向导") {
                    NotificationCenter.default.post(name: .showOnboardingTutorial, object: "permissions-wizard")
                }

                Button("重新启动 Notch Harbor") { ApplicationRelauncher.restart() }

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
    @Default(.boringShelf) private var shelfEnabled
    @Default(.quickShareProvider) var quickShareProvider
    @Default(.expandedDragDetection) var expandedDragDetection: Bool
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
                .onChange(of: expandedDragDetection) {
                    NotificationCenter.default.post(
                        name: Notification.Name.expandedDragDetectionChanged,
                        object: nil
                    )
                }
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
                HStack {
                    Text("Staged files disappear after")
                    Spacer()
                    Stepper(value: $clipboardShelfLifetimeMinutes, in: 1...240, step: 1) {
                        Text("\(clipboardShelfLifetimeMinutes) min")
                            .monospacedDigit()
                    }
                    .disabled(!shelfEnabled || !clipboardShelfEnabled)
                }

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
                                } else {
                                    HarborIcon(systemName: "square.and.arrow.up")
                                }
                            }
                            .frame(width: 16, height: 16)
                            .foregroundColor(.accentColor)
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
                            } else {
                                HarborIcon(systemName: "square.and.arrow.up")
                            }
                        }
                        .frame(width: 16, height: 16)
                        .foregroundColor(.accentColor)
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
            } footer: {
                Text("Choose which service to use when sharing files from the shelf. Click the shelf button to select files, or drag files onto it to share immediately.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .accentColor(.effectiveAccent)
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
//        .accentColor(.effectiveAccent)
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
    @Default(.enableShadow) private var enableShadow
    @Default(.boringShelf) private var shelfEnabled
    @Default(.openNotchOnHover) private var openOnHover
    @Default(.minimumHoverDuration) private var hoverDuration
    @Default(.enableGestures) private var gesturesEnabled
    @Default(.desktopRefractionEnabled) private var desktopRefractionEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var artwork
    @State private var expanded = true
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

    private var usesGlass: Bool { glassEnabled && !reduceTransparency }
    private var inkScheme: ColorScheme {
        if glassEnabled && transparency >= 0.72 { return colorScheme }
        return usesGlass || !glassEnabled ? .dark : colorScheme
    }
    private var isCompletelyHiddenCollapsed: Bool { !expanded && collapsedStyle == .hidden }
    private var shellHeight: CGFloat {
        expanded ? model.expandedNotchSize.height : (collapsedStyle == .hidden ? 0 : model.runningAgentHeight)
    }
    private var viewportShellHeight: CGFloat {
        (expanded || holdsHeightDuringCollapseDemo) ? model.expandedNotchSize.height : max(32, shellHeight)
    }
    private var shellWidth: CGFloat { expanded ? model.expandedPanelWidth : model.runningAgentCenterWidth + (collapsedStyle == .hidden ? 0 : 2 * restingExtension) }
    private var panelTopPadding: CGFloat {
        if !expanded && collapsedStyle != .island { return 0 }
        return 10
    }
    private var musicLightActive: Bool {
        musicLightEnabled && expanded && usesGlass && !reduceMotion && lightIntensity > 0 && music.isPlaying
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HarborLabel("Live notch preview", systemImage: "cursorarrow.rays")
                    .harborFont(13, weight: .semibold)
                Spacer()
                Button {
                    collapseDemoTask?.cancel()
                    holdsHeightDuringCollapseDemo = false
                    setExpanded(!expanded)
                } label: {
                    HarborLabel(expanded ? "Collapsed" : "Expanded",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .harborFont(12, weight: .medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.primary.opacity(0.075), in: Capsule())
                }
                .buttonStyle(HarborSettingsPressStyle())
                .accessibilityIdentifier("harbor-preview-expand")
            }
            GeometryReader { proxy in
                let scale = min(0.72, max(0.1, (proxy.size.width - 32) / model.expandedPanelWidth))
                ZStack(alignment: .top) {
                    previewBackdrop
                    panel
                        .scaleEffect(scale, anchor: .top)
                        .frame(width: proxy.size.width, alignment: .top)
                        .padding(.top, panelTopPadding)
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
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.17, blue: 0.26),
                    Color(red: 0.25, green: 0.28, blue: 0.39),
                    Color(red: 0.54, green: 0.59, blue: 0.70),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color(red: 0.36, green: 0.68, blue: 1.0).opacity(0.45), .clear],
                center: UnitPoint(x: 0.20, y: 0.85),
                startRadius: 10,
                endRadius: 210
            )
            RadialGradient(
                colors: [Color(red: 0.92, green: 0.56, blue: 0.84).opacity(0.36), .clear],
                center: UnitPoint(x: 0.82, y: 0.78),
                startRadius: 10,
                endRadius: 190
            )
            Canvas { context, size in
                for offset in stride(from: -size.height, to: size.width, by: 28) {
                    var line = Path()
                    line.move(to: CGPoint(x: offset, y: 0))
                    line.addLine(to: CGPoint(x: offset + size.height, y: size.height))
                    context.stroke(line, with: .color(.white.opacity(0.08)), lineWidth: 0.8)
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var panel: some View {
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
                usesDarkGlassAppearance: colorScheme == .dark, transparency: transparency,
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

            Button {
                collapseDemoTask?.cancel()
                holdsHeightDuringCollapseDemo = false
                setExpanded(!expanded)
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

private struct HarborAppearancePreviewStage: View {
    let liveModel: BoringViewModel?
    @Default(.harborPresentationMode) private var presentationMode
    @Default(.floatingDockEdge) private var floatingDockEdge
    @Default(.floatingDockAutoHide) private var floatingDockAutoHide
    @Default(.appAppearance) private var appAppearance
    @Default(.notchGlassPreset) private var glassPreset
    @Environment(\.colorScheme) private var colorScheme
    @State private var dockPreviewExpanded = true
    @State private var dockPreviewPage: NotchPage = .agent

    private var resolvedScheme: ColorScheme { appAppearance.colorScheme ?? colorScheme }

    var body: some View {
        if presentationMode == .notch, let liveModel {
            HarborNotchPreview(liveModel: liveModel)
        } else {
            floatingDockPreviewCard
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
                LinearGradient(
                    colors: [
                        Color(red: 0.14, green: 0.17, blue: 0.26),
                        Color(red: 0.25, green: 0.28, blue: 0.39),
                        Color(red: 0.50, green: 0.56, blue: 0.68),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color(red: 0.34, green: 0.68, blue: 1.0).opacity(0.42), .clear],
                    center: UnitPoint(x: 0.22, y: 0.80),
                    startRadius: 10,
                    endRadius: 210
                )

                dockMockLayout
                    .padding(14)
                    .environment(\.colorScheme, resolvedScheme)
            }
            .frame(height: 168)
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
            .background(mockGlassFill(cornerRadius: 15))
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
                .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.68))
                .frame(width: 24, height: 22)
                .background(
                    active ? Color.primary.opacity(resolvedScheme == .dark ? 0.22 : 0.12) : Color.clear,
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
                            Text("点击左侧图标可实时切换预览分页 · 当前风格：\(glassPreset.title)")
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
        .background(mockGlassFill(cornerRadius: 16))
        .transition(.opacity.combined(with: .scale(scale: 0.95)))
    }

    private func mockGlassFill(cornerRadius: CGFloat) -> some View {
        let isDark = resolvedScheme == .dark
        return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(isDark ? Color.black.opacity(0.58) : Color.white.opacity(0.76))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(isDark ? 0.24 : 0.72), lineWidth: 0.8)
            )
    }
}

private struct ModulesSettingsView: View {
    private enum ModuleTab: String, CaseIterable {
        case media = "媒体播放"
        case shelf = "文件架"
        case calendar = "日历与提醒"
        case device = "电池与设备"
    }
    @State private var selected: ModuleTab = .media

    var body: some View {
        VStack(spacing: 0) {
            Picker("功能模块", selection: $selected) {
                ForEach(ModuleTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 8)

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
                                .disabled(!Defaults[.showBatteryIndicator])
                            Defaults.Toggle(key: .showPowerStatusIcons) { Text("Show power status icons") }
                                .disabled(!Defaults[.showBatteryIndicator])
                        }
                        Section("AirPods 开盖提示") {
                            AirPodsLidToggleRow()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    @State private var customColor: Color = .accentColor

    var body: some View {
        Picker("强调色来源", selection: $useCustomAccentColor) {
            Text("跟随系统").tag(false)
            Text("自定义").tag(true)
        }
        .pickerStyle(.segmented)
        if useCustomAccentColor {
            HStack(spacing: 10) {
                ForEach(Advanced.PresetAccentColor.allCases) { preset in
                    AccentCircleButton(isSelected: false, color: preset.color) {
                        customColor = preset.color
                        if let data = try? NSKeyedArchiver.archivedData(withRootObject: NSColor(preset.color), requiringSecureCoding: false) {
                            customAccentColorData = data
                            NotificationCenter.default.post(name: Notification.Name("AccentColorChanged"), object: nil)
                        }
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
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
    @Default(.nativeDynamicIslandAgentAlerts) private var nativeDynamicIslandAgentAlerts
    @Default(.nativeDynamicIslandKeepAliveIdle) private var nativeDynamicIslandKeepAliveIdle
    @ObservedObject private var nativeIsland = NativeDynamicIslandController.shared
    @State private var copiedDynamicEnablerPrompt = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Default(.appAppearance) private var appearance
    @Default(.notchGlassPreset) private var glassPreset
    @Default(.notchTopDarkness) private var topDarkness
    @Default(.notchBlackCoverage) private var blackCoverage
    @Default(.notchEdgeHighlight) private var edgeHighlight
    @Default(.notchBottomCaustics) private var bottomCaustics
    @Default(.liquidGlassCornerRadius) private var liquidCornerRadius
    @Default(.liquidGlassThickness) private var liquidThickness
    @Default(.liquidGlassIOR) private var liquidIOR
    @Default(.liquidGlassDispersion) private var liquidDispersion
    @Default(.liquidGlassLightAngle) private var liquidLightAngle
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
                .fill(Color(nsColor: .controlBackgroundColor))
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
            Section("灵动岛布局") {
                Picker("主界面形态", selection: $presentationMode) {
                    ForEach(HarborPresentationMode.allCases, id: \.rawValue) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if presentationMode == .floatingDock {
                    Picker("浮窗吸附边缘", selection: $floatingDockEdge) {
                        ForEach(HarborFloatingDockEdge.allCases, id: \.rawValue) { edge in
                            Text(edge.displayName).tag(edge)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: floatingDockEdge) { _, newEdge in
                        HarborFloatingDockController.shared.snap(to: newEdge)
                    }
                    Toggle("闲置时贴边自动隐藏（鼠标靠边滑出）", isOn: $floatingDockAutoHide)
                    Text("边缘浮窗模式：悬停图标显示简略信息条，点击图标或预览条展开与内容尺寸匹配的完整窗口；原生灵动岛将同步自动开启。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if presentationMode == .notch {
                    Picker("收起形态", selection: $collapsedStyle) {
                        Text("完全收起").tag(CollapsedShellStyle.hidden)
                        Text("刘海").tag(CollapsedShellStyle.notch)
                        Text("灵动岛").tag(CollapsedShellStyle.island)
                    }
                    .pickerStyle(.segmented)
                    if collapsedStyle != .hidden {
                        Slider(value: $restingExtension, in: 0...36, step: 1) {
                            Text("两侧延伸 · \(Int(restingExtension)) pt")
                        }
                    }
                    Defaults.Toggle(key: .splitIslandEnabled) {
                        Text("分岛 · 同时显示两个活动")
                    }
                    Text("刘海模式下自动关闭系统原生灵动岛；第二个 Agent 或正在播放的音乐会分出一枚分岛小圆标。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("加大展开面板", isOn: $largerPanel)
                        .onChange(of: largerPanel) {
                            NotificationCenter.default.post(name: .notchHeightChanged, object: nil)
                        }
                }

                Slider(value: $notchOpenSpeed, in: 0.18...0.75, step: 0.02) {
                    HStack {
                        Text("展开动画速度")
                        Spacer()
                        Text("\(notchOpenSpeed, specifier: "%.2f")s（越大越柔和）")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Slider(value: $notchCloseSpeed, in: 0.16...0.75, step: 0.02) {
                    HStack {
                        Text("收起动画速度")
                        Spacer()
                        Text("\(notchCloseSpeed, specifier: "%.2f")s（越大越柔和）")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("macOS 27.3 原生灵动岛扩展（双态联动）") {
                if presentationMode == .notch {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)
                        Text("当前为刘海形态，原生灵动岛已自动关闭。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("切换为浮窗并开启") {
                            presentationMode = .floatingDock
                        }
                        .controlSize(.small)
                    }
                } else {
                    Toggle("开启原生灵动岛 Agent 通知提醒（审批 / 完成 / 等待输入）", isOn: $nativeDynamicIslandAgentAlerts)
                    Toggle("闲时保持原生岛待命（关闭则仅在任务活跃及完成后 5 分钟内上岛）", isOn: $nativeDynamicIslandKeepAliveIdle)

                    HStack(spacing: 8) {
                        Circle()
                            .fill(nativeIsland.isActivityActive ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(nativeIsland.statusDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("测试通知") {
                            NativeDynamicIslandController.shared.sendTestAgentNotification()
                        }
                        .controlSize(.small)
                        Button("重新上岛") {
                            NativeDynamicIslandController.shared.restartIsland()
                        }
                        .controlSize(.small)
                        if nativeIsland.isActivityActive {
                            Button("收起") {
                                NativeDynamicIslandController.shared.dismissCurrentTransient()
                            }
                            .controlSize(.small)
                        }
                    }

                    Text("浮窗模式下已自动开启原生灵动岛：Agent 状态、工具调用、审批请求与完成通知将在系统原生灵动岛呈递，任务完成后若 5 分钟内无新状态则自动收起。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("刘海屏开启前提（DynamicEnabler）")
                        .font(.caption.weight(.semibold))
                    Text("macOS 27.3 在非苹果内部构建的刘海屏 MacBook 上默认未开启系统灵动岛，或未按物理刘海宽度适配。请让你的 Agent 参考 DynamicEnabler 项目（需在恢复模式执行 csrutil enable --without debug 解除调试限制）开启刘海屏系统灵动岛，再使用浮窗双岛联动模式。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(NativeDynamicIslandController.dynamicEnablerAgentPrompt, forType: .string)
                            copiedDynamicEnablerPrompt = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                copiedDynamicEnablerPrompt = false
                            }
                        } label: {
                            Label(
                                copiedDynamicEnablerPrompt ? "已复制给 Agent 的指令" : "复制给 Agent 的 DynamicEnabler 参考指令",
                                systemImage: copiedDynamicEnablerPrompt ? "checkmark.circle.fill" : "doc.on.doc"
                            )
                        }
                        .controlSize(.small)
                        Spacer()
                    }
                }
                .padding(.vertical, 4)
            }


            Section {
                Defaults.Toggle(key: .settingsIconInNotch) {
                    Text("Show settings icon in notch")
                }

            } header: {
                HarborSectionHeader("Notch navigation")
            }

            Section {
                Picker("材质风格", selection: Binding(
                    get: { glassPreset },
                    set: { applyGlassPreset($0) }
                )) {
                    ForEach(NotchGlassPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("启用液态玻璃材质", isOn: $siriGlassEnabled)

                Group {
                    Slider(value: $transparency, in: 0.05...1.0, step: 0.02) {
                        HStack {
                            Text("玻璃通透度")
                            Spacer()
                            Text(transparency, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("拉至 90%–100%（或选择上方「晶透微光」预设）可获得与系统菜单栏一致的纯透液态玻璃。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Slider(value: $topDarkness, in: 0.0...1.0, step: 0.02) {
                        HStack {
                            Text("顶部暗度（上黑下透）")
                            Spacer()
                            Text(topDarkness, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: $blackCoverage, in: 0.0...0.90, step: 0.02) {
                        HStack {
                            Text("黑色覆盖范围")
                            Spacer()
                            Text(blackCoverage, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: $edgeHighlight, in: 0...1.0, step: 0.02) {
                        HStack {
                            Text("边缘高光与描边")
                            Spacer()
                            Text(edgeHighlight, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: $bottomCaustics, in: 0...1.0, step: 0.02) {
                        HStack {
                            Text("底部焦散微光")
                            Spacer()
                            Text(bottomCaustics, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: $liquidCornerRadius, in: 16...32, step: 1) {
                        HStack {
                            Text("展开圆角")
                            Spacer()
                            Text("\(Int(liquidCornerRadius)) pt")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Slider(value: $siriGlassIntensity, in: 0...1, step: 0.05) {
                        HStack {
                            Text("光效强度")
                            Spacer()
                            Text(siriGlassIntensity, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!glassUsesLightIntensity)

                    if #available(macOS 14.0, *) {
                        Toggle("实时背景折射与色散", isOn: Binding(
                            get: { desktopRefractionEnabled || requestingRefractionAccess },
                            set: { enabled in
                                refractionNeedsPermission = false
                                guard enabled else {
                                    desktopRefractionEnabled = false
                                    return
                                }
                                requestingRefractionAccess = true
                                // Settings is the sole permission request entry point.
                                Task { @MainActor in
                                    let allowed = await Task.detached(priority: .userInitiated) {
                                        CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
                                    }.value
                                    desktopRefractionEnabled = allowed
                                    refractionNeedsPermission = !allowed
                                    requestingRefractionAccess = false
                                }
                            }
                        ))
                        .disabled(requestingRefractionAccess)
                        if refractionNeedsPermission {
                            Text("可在系统设置的「屏幕与系统音频录制」中允许本应用，再重新打开并启用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    DisclosureGroup("高级光学参数", isExpanded: $showAdvancedOptics) {
                        Slider(value: $liquidThickness, in: 0.2...1.0, step: 0.02) {
                            HStack {
                                Text("厚度")
                                Spacer()
                                Text(liquidThickness, format: .percent.precision(.fractionLength(0)))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Slider(value: $liquidIOR, in: 1.10...2.00, step: 0.02) {
                            HStack {
                                Text("折射率")
                                Spacer()
                                Text(liquidIOR.formatted(.number.precision(.fractionLength(2))))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Slider(value: $liquidDispersion, in: 0...1.0, step: 0.02) {
                            HStack {
                                Text("色散强度")
                                Spacer()
                                Text(liquidDispersion, format: .percent.precision(.fractionLength(0)))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Slider(value: $liquidLightAngle, in: 0...360, step: 5) {
                            HStack {
                                Text("光照方向")
                                Spacer()
                                Text("\(Int(liquidLightAngle))°")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .disabled(!siriGlassEnabled || glassPreset == .pureBlack)

                HStack {
                    Spacer()
                    Button("恢复默认玻璃参数") {
                        applyGlassPreset(.clearFlow)
                        liquidCornerRadius = 24
                        liquidThickness = 0.65
                        liquidIOR = 1.52
                        liquidDispersion = 0.62
                        liquidLightAngle = 315
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    .controlSize(.small)
                }
            } header: {
                HarborSectionHeader("灵动岛液态玻璃")
            } footer: {
                Text("支持与菜单栏同款的上黑下透液态玻璃，所有参数都会实时同步到上方预览与桌面灵动岛。")
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.secondary)
                    .font(.caption)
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
    }

    private func applyGlassPreset(_ preset: NotchGlassPreset) {
        glassPreset = preset
        switch preset {
        case .clearFlow:
            siriGlassEnabled = true
            transparency = 0.78
            topDarkness = 0.88
            blackCoverage = 0.42
            edgeHighlight = 0.80
            bottomCaustics = 0.35
            siriGlassIntensity = 0.65
        case .crystalGlow:
            siriGlassEnabled = true
            transparency = 1.0
            topDarkness = 0.0
            blackCoverage = 0.0
            edgeHighlight = 0.58
            bottomCaustics = 0.12
            siriGlassIntensity = 0.0
        case .obsidian:
            siriGlassEnabled = true
            transparency = 0.72
            topDarkness = 1.0
            blackCoverage = 0.54
            edgeHighlight = 0.72
            bottomCaustics = 0.25
            siriGlassIntensity = 0.45
        case .pureBlack:
            siriGlassEnabled = false
            transparency = 0.0
            topDarkness = 1.0
            blackCoverage = 1.0
            edgeHighlight = 0.0
            bottomCaustics = 0.0
            siriGlassIntensity = 0.0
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
        .accentColor(.effectiveAccent)
        .navigationTitle("Advanced")
        .onAppear {
            loadCustomColor()
        }
    }
    
    private func forceUiUpdate() {
        // Force refresh the UI
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("AccentColorChanged"), object: nil)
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
    var body: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Toggle Notch Open:", name: .toggleNotchOpen)
                KeyboardShortcuts.Recorder("Agent 语音回复", name: .agentVoiceReply)
                KeyboardShortcuts.Recorder("显示或隐藏桌面歌词", name: .openFoliaLyrics)
            }
        }
        .accentColor(.effectiveAccent)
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

    @ObservedObject private var activities = UnifiedActivities.shared
    @State private var authRefreshNotice: String?

    private func providerSummary(_ id: String) -> String {
        guard let p = activities.agentUsage.first(where: { $0.id == id }) else {
            if id == "gemini" && AgentGoogleAuthHelper.hasGeminiOAuthCredentials {
                return "已检测到 OAuth 凭据，等待刷新"
            }
            return "未授权或暂无实时额度"
        }
        let plan = p.planName ?? "方案待识别"
        if let win = p.windows.first {
            return "\(plan) · 剩余 \(Int(win.remaining.rounded()))%"
        }
        return "\(plan) · 仅本地记录"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Antigravity (AGY)").font(.body.weight(.semibold))
                        Text(providerSummary("antigravity")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("登录授权") {
                        AgentGoogleAuthHelper.authorizeAntigravity()
                        authRefreshNotice = "已启动 Antigravity 授权流程，登录完成后自动同步额度与会员方案"
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                }
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Gemini CLI / Google AI").font(.body.weight(.semibold))
                        Text(providerSummary("gemini")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("登录授权") {
                        AgentGoogleAuthHelper.authorizeGemini()
                        authRefreshNotice = "已启动 Gemini 登录授权，完成后将自动读取 OAuth 额度与会员方案"
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                }
                HStack {
                    Text(authRefreshNotice ?? "参考 CodexBar：AGY 会直接读取本地运行中的 Antigravity 服务；Gemini 通过本机 OAuth 凭据读取额度与会员方案。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("立即刷新额度") {
                        AgentGoogleAuthHelper.clearQuotaCachesAndRefresh()
                        authRefreshNotice = "已清除冷却缓存并触发重新采集"
                    }
                    .controlSize(.small)
                }
            } header: {
                HarborSectionHeader("账号授权与额度同步")
            }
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
                        if completionHaloDuration == 0 { completionHaloDuration = 6 }
                        NotificationCenter.default.post(name: .previewAgentCompletionHalo, object: nil)
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    .controlSize(.small)
                }
            }
            Section("快捷回复建议") {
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
                    Text("生成建议时会把当前会话的最近 6 条可见消息发送给所选 API。密钥存储在钥匙串中。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("弹窗等待 API 最多 4 秒，随后使用默认快捷回复。关闭自动生成时，可在会话详情手动生成。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let status {
                        Text(LocalizedStringKey(status)).font(.caption).foregroundStyle(.secondary)
                    }
                } else if quickReplySource == .custom {
                    customReplyEditor
                }
            }
            Section("DeepSeek 余额") {
                SecureField("DeepSeek API 密钥", text: $deepSeekKey,
                            prompt: Text(deepSeekBalance.hasKey ? "已保存，输入新密钥可替换" : "输入 API 密钥"))
                HStack {
                    Button("保存并查询") {
                        if deepSeekBalance.saveKey(deepSeekKey) {
                            deepSeekKey = ""
                            deepSeekSaveStatus = nil
                        } else { deepSeekSaveStatus = "无法保存密钥，请检查钥匙串" }
                    }.disabled(deepSeekKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if deepSeekBalance.hasKey {
                        Button("删除密钥", role: .destructive) {
                            if !deepSeekBalance.removeKey() { deepSeekSaveStatus = "无法删除钥匙串密钥" }
                        }
                        Button("立即刷新") { deepSeekBalance.restart() }
                    }
                }
                Text(deepSeekSaveStatus ?? deepSeekBalance.status)
                    .font(.caption).foregroundStyle(.secondary)
                Text("密钥保存在本机钥匙串，应用每五分钟查询 DeepSeek 官方账户余额。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent 语音回复") {
                Picker("语音转文字", selection: $voiceEngine) {
                    Text("本机听写").tag(AgentVoiceEngine.onDevice)
                    Text("豆包输入法").tag(AgentVoiceEngine.doubao)
                }
                Text(voiceEngine == .onDevice
                     ? "按快捷键开始听写，再按一次结束。文字留在草稿里。"
                     : "按快捷键打开草稿，再按豆包设置的语音键。离开草稿时恢复原输入法。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("AirPods 头动快捷回复") {
                Toggle("用转头选择、点头确认", isOn: $headReplies)
                if headReplies {
                    HStack(spacing: 11) {
                        HarborIcon(systemName: "airpodspro")
                            .harborFont(19, weight: .medium)
                            .frame(width: 35, height: 35)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("头动测试").font(.subheadline.weight(.semibold))
                            if headRepliesTested {
                                HarborLabel("已通过", systemImage: "checkmark.circle.fill")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("查看实时角度并完成三项动作")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 5)
                        Button(LocalizedStringKey(headRepliesTested ? "重新测试" : "开始测试")) {
                            UnifiedActivities.shared.previewAgentReplyMotion()
                        }
                        .buttonStyle(HarborSystemButtonStyle(.bordered))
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

    private var trackOn: Color { colorScheme == .dark ? .white : .black }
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
        .frame(width: 44, height: 26)
        .animation(reduceMotion ? nil : HarborMotion.bouncy, value: configuration.isOn)
    }

    private func flip(_ configuration: Configuration) {
        configuration.isOn.toggle()
    }
}
