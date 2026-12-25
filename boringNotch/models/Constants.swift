//
//  Constants.swift
//  boringNotch
//
//  Created by Richard Kunkli on 2024. 10. 17..
//

import SwiftUI
import Defaults

private let availableDirectories = FileManager
    .default
    .urls(for: .documentDirectory, in: .userDomainMask)
let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
let bundleIdentifier = Bundle.main.bundleIdentifier!
let appVersion = "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))"

let temporaryDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
let spacing: CGFloat = 16

struct CustomVisualizer: Codable, Hashable, Equatable, Defaults.Serializable {
    let UUID: UUID
    var name: String
    var url: URL
    var speed: CGFloat = 1.0
}

enum CalendarSelectionState: Codable, Defaults.Serializable {
    case all
    case selected(Set<String>)
}

enum HideNotchOption: String, Defaults.Serializable {
    case always
    case nowPlayingOnly
    case never
}

enum HarborPresentationMode: String, Defaults.Serializable, CaseIterable {
    case notch
    case floatingDock

    var displayName: String {
        switch self {
        case .notch: return "刘海"
        case .floatingDock: return "边缘浮窗"
        }
    }
}

enum HarborFloatingDockEdge: String, Defaults.Serializable, CaseIterable {
    case left
    case right
    case top
    case bottom

    var displayName: String {
        switch self {
        case .left: return "左边缘"
        case .right: return "右边缘"
        case .top: return "顶部"
        case .bottom: return "底部"
        }
    }
}

// Media controller types for selection in settings
enum MediaControllerType: String, CaseIterable, Identifiable, Defaults.Serializable {
    case nowPlaying = "Now Playing"
    case appleMusic = "Apple Music"
    case spotify = "Spotify"
    case youtubeMusic = "YouTube Music"
    
    var id: String { self.rawValue }
}

// Sneak peek styles for selection in settings
enum SneakPeekStyle: String, CaseIterable, Identifiable, Defaults.Serializable {
    case standard = "Default"
    case inline = "Inline"
    
    var id: String { self.rawValue }
}

// Action to perform when Option (⌥) is held while pressing media keys
enum OptionKeyAction: String, CaseIterable, Identifiable, Defaults.Serializable {
    case openSettings = "Open System Settings"
    case showHUD = "Show HUD"
    case none = "No Action"

    var id: String { self.rawValue }
}

enum CollapsedShellStyle: String, Defaults.Serializable { case hidden, notch, island }

enum HarborGlassTarget: String, CaseIterable, Identifiable {
    case notch
    case floatingDock
    case desktopLyrics

    // Older builds saved a third picker tag for the dock. Both panel types now
    // share one picker entry, but the controls must reflect the surface in use.
    static func active(_ raw: String, mode: HarborPresentationMode) -> Self {
        if raw == Self.desktopLyrics.rawValue { return .desktopLyrics }
        return mode == .floatingDock ? .floatingDock : .notch
    }

    var pickerTarget: Self { self == .desktopLyrics ? .desktopLyrics : .notch }

    /// Inherit the previous appearance once, before any surface or slider reads it.
    static func separateLyricsOpticsIfNeeded() {
        guard !Defaults[.didSeparateLyricsOptics] else { return }
        Defaults[.lyricsGlassFrost] = Defaults[.liquidGlassFrost]
        Defaults[.lyricsGlassReadability] = Defaults[.liquidGlassReadability]
        // Pure black turns off the panel's rim even for a separate, clear lyrics window.
        if Defaults[.notchGlassPreset] != .pureBlack {
            Defaults[.lyricsGlassEdgeHighlight] = Defaults[.notchEdgeHighlight]
        }
        Defaults[.didSeparateLyricsOptics] = true
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .notch: "刘海"
        case .floatingDock: "侧边浮窗"
        case .desktopLyrics: "悬浮歌词"
        }
    }

    var symbol: String {
        switch self {
        case .notch: "dock.rectangle"
        case .floatingDock: "sidebar.left"
        case .desktopLyrics: "quote.bubble"
        }
    }
}

enum NotchGlassPreset: String, CaseIterable, Identifiable, Defaults.Serializable {
    case siriFade
    case clearFlow
    case borderless
    case obsidian
    case pureBlack

    /// 设置页展示的精简预设：通透液态与深邃黑曜统一归并为“液态玻璃”（随日/夜间模式自动切换）
    static var selectableCases: [NotchGlassPreset] {
        [.siriFade, .clearFlow, .pureBlack]
    }

    /// 将历史遗留的 obsidian / borderless 预设归一化为统一的“液态玻璃”
    var canonical: NotchGlassPreset {
        switch self {
        case .siriFade: .siriFade
        case .clearFlow, .obsidian, .borderless: .clearFlow
        case .pureBlack: .pureBlack
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .siriFade: "上黑下透"
        case .clearFlow, .obsidian, .borderless: "液态玻璃"
        case .pureBlack: "经典纯黑"
        }
    }

    var symbol: String {
        switch self {
        case .siriFade: "sparkles"
        case .clearFlow, .obsidian, .borderless: "drop.fill"
        case .pureBlack: "circle.fill"
        }
    }
}

enum HarborAppearance: String, CaseIterable, Defaults.Serializable {
    case system, light, dark

    var name: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}


extension Defaults.Keys {
    // MARK: General
    static let menubarIcon = Key<Bool>("menubarIcon", default: true)
    static let showOnAllDisplays = Key<Bool>("showOnAllDisplays", default: false)
    static let automaticallySwitchDisplay = Key<Bool>("automaticallySwitchDisplay", default: true)
    static let releaseName = Key<String>("releaseName", default: "Flying Rabbit 🐇🪽")
    
    // MARK: Behavior
    static let minimumHoverDuration = Key<TimeInterval>("minimumHoverDuration", default: 0.10)
    static let showIslandSideActivities = Key<Bool>("showIslandSideActivities", default: true)
    static let expandNotchForAlerts = Key<Bool>("expandNotchForAlerts", default: false)
    static let notchWeatherCity = Key<String>("notchWeatherCity", default: "")
    static let notchWeatherWarningPopups = Key<Bool>("notchWeatherWarningPopups", default: true)
    static let notchCalendarAlerts = Key<Bool>("notchCalendarAlerts", default: true)
    static let notchCalendarAlertLeadMinutes = Key<[Int]>("notchCalendarAlertLeadMinutes", default: [10])
    /// Pages the user removed from the rail; raw values of NotchPage.
    static let hiddenNotchPages = Key<[Int]>("hiddenNotchPages", default: [])
    static let enableHaptics = Key<Bool>("enableHaptics", default: true)
    static let openNotchOnHover = Key<Bool>("openNotchOnHover", default: true)
    static let systemIslandCompanionEnabled = Key<Bool>("systemIslandCompanionEnabled", default: true)
    static let extendHoverArea = Key<Bool>("extendHoverArea", default: false)
    static let notchHeightMode = Key<WindowHeightMode>(
        "notchHeightMode",
        default: WindowHeightMode.matchRealNotchSize
    )
    static let nonNotchHeightMode = Key<WindowHeightMode>(
        "nonNotchHeightMode",
        default: WindowHeightMode.matchMenuBar
    )
    static let nonNotchHeight = Key<CGFloat>("nonNotchHeight", default: 32)
    static let notchHeight = Key<CGFloat>("notchHeight", default: 32)
    //static let openLastTabByDefault = Key<Bool>("openLastTabByDefault", default: false)
    static let showOnLockScreen = Key<Bool>("showOnLockScreen", default: false)
    static let hideFromScreenRecording = Key<Bool>("hideFromScreenRecording", default: false)
    
    // MARK: Appearance
    static let notchOpenSpeed = Key<Double>("notchOpenSpeed", default: 0.42)
    static let notchCloseSpeed = Key<Double>("notchCloseSpeed", default: 0.36)
    static let harborPresentationMode = Key<HarborPresentationMode>("harborPresentationMode", default: .floatingDock)
    static let floatingDockEdge = Key<HarborFloatingDockEdge>("floatingDockEdge", default: .left)
    static let floatingDockOffsetRatio = Key<Double>("floatingDockOffsetRatio", default: 0.56)
    static let floatingDockScreenUUID = Key<String?>("floatingDockScreenUUID", default: nil)
    static let floatingDockAutoHide = Key<Bool>("floatingDockAutoHide", default: true)
    static let collapsedShellStyle = Key<CollapsedShellStyle>("collapsedShellStyle", default: .hidden)
    static let restingExtension = Key<Double>("restingExtension", default: 16)
    static let splitIslandEnabled = Key<Bool>("splitIslandEnabled", default: true)
    static let nativeDynamicIslandEnabled = Key<Bool>("nativeDynamicIslandEnabled", default: false)
    static let nativeDynamicIslandPromptOnLaunch = Key<Bool>("nativeDynamicIslandPromptOnLaunch", default: true)
    static let autoLaunchDynamicEnablerPatch = Key<Bool>("autoLaunchDynamicEnablerPatch", default: true)
    static let dynamicEnablerPatchPath = Key<String>("dynamicEnablerPatchPath", default: "")
    static let nativeDynamicIslandReplacesClosedWings = Key<Bool>("nativeDynamicIslandReplacesClosedWings", default: true)
    static let nativeDynamicIslandAppMode = Key<Bool>("nativeDynamicIslandAppMode", default: true)
    static let nativeDynamicIslandAgentAlerts = Key<Bool>("nativeDynamicIslandAgentAlerts", default: true)
    static let nativeDynamicIslandKeepAliveIdle = Key<Bool>("nativeDynamicIslandKeepAliveIdle", default: false)
    static let lyricLineCount = Key<Int>("lyricLineCount", default: 2)
    static let musicPageExtraHeight = Key<Double>("musicPageExtraHeight", default: 0)
    static let largerPanel = Key<Bool>("largerPanel", default: false)
    static let appAppearance = Key<HarborAppearance>("notchHarborAppearance", default: .system)
    static let settingsLanguage = Key<String>("notchHarborSettingsLanguage", default: "zh-Hans")
    static let notchGlassPreset = Key<NotchGlassPreset>("harborNotchGlassPreset", default: .clearFlow)
    static let notchTopDarkness = Key<Double>("harborNotchTopDarkness", default: 0.24)
    static let notchBlackCoverage = Key<Double>("harborNotchBlackCoverage", default: 0.16)
    static let notchEdgeHighlight = Key<Double>("harborNotchEdgeHighlight", default: 0.85)
    static let notchBottomCaustics = Key<Double>("harborNotchBottomCaustics", default: 0.15)
    static let notchGlassBorderless = Key<Bool>("harborNotchGlassBorderless", default: false)
    static let liquidGlassCornerRadius = Key<Double>("harborLiquidGlassCornerRadius", default: 24)
    static let liquidGlassThickness = Key<Double>("harborLiquidGlassThickness", default: 0.65)
    static let liquidGlassFrost = Key<Double>("harborLiquidGlassFrost", default: 0.24)
    static let liquidGlassReadability = Key<Double>("harborLiquidGlassReadability", default: 0.55)
    static let liquidGlassIOR = Key<Double>("harborLiquidGlassIOR", default: 1.52)
    static let liquidGlassDispersion = Key<Double>("harborLiquidGlassDispersion", default: 0.62)
    static let liquidGlassLightAngle = Key<Double>("harborLiquidGlassLightAngle", default: 315)
    static let siriGlassEnabled = Key<Bool>("siriGlassEnabled", default: true)
    static let siriGlassIntensity = Key<Double>("siriGlassIntensity", default: 0.45)
    static let siriGlassTransparency = Key<Double>("siriGlassTransparency", default: 0.82)
    static let notchGlassUserCustomized = Key<Bool>("harborNotchGlassUserCustomized", default: false)

    // MARK: Floating Dock Independent Liquid Glass
    static let dockGlassPreset = Key<NotchGlassPreset>("harborDockGlassPreset", default: .clearFlow)
    static let dockGlassTransparency = Key<Double>("harborDockGlassTransparency", default: 0.82)
    static let dockGlassBorderless = Key<Bool>("harborDockGlassBorderless", default: false)
    static let dockGlassCornerRadius = Key<Double>("harborDockGlassCornerRadius", default: 22)
    static let dockGlassUserCustomized = Key<Bool>("harborDockGlassUserCustomized", default: false)

    // MARK: Desktop Lyrics Independent Liquid Glass & Album Disc
    static let lyricsGlassPreset = Key<NotchGlassPreset>("harborLyricsGlassPreset", default: .clearFlow)
    static let lyricsGlassTransparency = Key<Double>("harborLyricsGlassTransparency", default: 0.78)
    static let lyricsGlassFrost = Key<Double>("harborLyricsGlassFrost", default: 0.24)
    static let lyricsGlassReadability = Key<Double>("harborLyricsGlassReadability", default: 0.55)
    static let lyricsGlassEdgeHighlight = Key<Double>("harborLyricsGlassEdgeHighlight", default: 0.85)
    static let didSeparateLyricsOptics = Key<Bool>("harborDidSeparateLyricsOptics", default: false)
    static let lyricsGlassBorderless = Key<Bool>("harborLyricsGlassBorderless", default: false)
    static let lyricsGlassCornerRadius = Key<Double>("harborLyricsGlassCornerRadius", default: 22)
    static let lyricsGlassUserCustomized = Key<Bool>("harborLyricsGlassUserCustomized", default: false)
    static let desktopLyricsShowAlbumDisc = Key<Bool>("harborDesktopLyricsShowAlbumDisc", default: true)
    static let desktopRefractionEnabled = Key<Bool>("desktopRefractionEnabled", default: false)
    static let showEmojis = Key<Bool>("showEmojis", default: false)
    //static let alwaysShowTabs = Key<Bool>("alwaysShowTabs", default: true)
    static let settingsIconInNotch = Key<Bool>("settingsIconInNotch", default: true)
    static let lightingEffect = Key<Bool>("lightingEffect", default: true)
    static let enableShadow = Key<Bool>("enableShadow", default: true)
    static let cornerRadiusScaling = Key<Bool>("cornerRadiusScaling", default: true)

    static let showNotHumanFace = Key<Bool>("showNotHumanFace", default: false)
    static let tileShowLabels = Key<Bool>("tileShowLabels", default: false)
    static let showCalendar = Key<Bool>("showCalendar", default: false)
    static let hideCompletedReminders = Key<Bool>("hideCompletedReminders", default: true)
    static let sliderColor = Key<SliderColorEnum>(
        "sliderUseAlbumArtColor",
        default: SliderColorEnum.white
    )
    static let playerColorTinting = Key<Bool>("playerColorTinting", default: true)
    static let useMusicVisualizer = Key<Bool>("useMusicVisualizer", default: true)
    static let customVisualizers = Key<[CustomVisualizer]>("customVisualizers", default: [])
    static let selectedVisualizer = Key<CustomVisualizer?>("selectedVisualizer", default: nil)
    
    // MARK: Gestures
    static let enableGestures = Key<Bool>("enableGestures", default: true)
    static let closeGestureEnabled = Key<Bool>("closeGestureEnabled", default: true)
    static let gestureSensitivity = Key<CGFloat>("gestureSensitivity", default: 200.0)
    
    // MARK: Media playback
    static let coloredSpectrogram = Key<Bool>("coloredSpectrogram", default: true)
    static let enableSneakPeek = Key<Bool>("enableSneakPeek", default: false)
    static let sneakPeekStyles = Key<SneakPeekStyle>("sneakPeekStyles", default: .standard)
    static let waitInterval = Key<Double>("waitInterval", default: 15)
    static let showShuffleAndRepeat = Key<Bool>("showShuffleAndRepeat", default: false)
    static let enableLyrics = Key<Bool>("enableLyrics", default: true)
    static let musicControlSlots = Key<[MusicControlButton]>(
        "musicControlSlots",
        default: MusicControlButton.defaultLayout
    )
    static let musicControlSlotLimit = Key<Int>(
        "musicControlSlotLimit",
        default: MusicControlButton.defaultLayout.count
    )
    
    // MARK: Battery
    static let showPowerStatusNotifications = Key<Bool>("showPowerStatusNotifications", default: true)
    static let showBatteryIndicator = Key<Bool>("showBatteryIndicator", default: true)
    static let showBatteryPercentage = Key<Bool>("showBatteryPercentage", default: true)
    static let showPowerStatusIcons = Key<Bool>("showPowerStatusIcons", default: true)
    
    // MARK: Downloads
    static let enableDownloadListener = Key<Bool>("enableDownloadListener", default: true)
    static let enableSafariDownloads = Key<Bool>("enableSafariDownloads", default: true)
    static let selectedDownloadIndicatorStyle = Key<DownloadIndicatorStyle>("selectedDownloadIndicatorStyle", default: DownloadIndicatorStyle.progress)
    static let selectedDownloadIconStyle = Key<DownloadIconStyle>("selectedDownloadIconStyle", default: DownloadIconStyle.onlyAppIcon)
    
    // MARK: HUD
    static let hudReplacement = Key<Bool>("hudReplacement", default: true)
    static let notchVolumeFeedback = Key<Bool>("notchVolumeFeedback", default: true)
    static let inlineHUD = Key<Bool>("inlineHUD", default: false)
    static let enableGradient = Key<Bool>("enableGradient", default: false)
    static let systemEventIndicatorShadow = Key<Bool>("systemEventIndicatorShadow", default: false)
    static let systemEventIndicatorUseAccent = Key<Bool>("systemEventIndicatorUseAccent", default: false)
    // Option key modifier behaviour for media keys
    static let optionKeyAction = Key<OptionKeyAction>("optionKeyAction", default: OptionKeyAction.openSettings)
    
    // MARK: Shelf
    static let boringShelf = Key<Bool>("boringShelf", default: true)
    static let openShelfByDefault = Key<Bool>("openShelfByDefault", default: true)
    static let shelfTapToOpen = Key<Bool>("shelfTapToOpen", default: true)
    static let quickShareProvider = Key<String>("quickShareProvider", default: QuickShareProvider.defaultProvider.id)
    static let copyOnDrag = Key<Bool>("copyOnDrag", default: false)
    static let autoRemoveShelfItems = Key<Bool>("autoRemoveShelfItems", default: false)
    /// Copying files in Finder stages them on the shelf automatically.
    static let clipboardShelfEnabled = Key<Bool>("clipboardShelfEnabled", default: true)
    /// Minutes a clipboard-staged file stays before it removes itself.
    static let clipboardShelfLifetimeMinutes = Key<Int>("clipboardShelfLifetimeMinutes", default: 10)
    static let expandedDragDetection = Key<Bool>("expandedDragDetection", default: true)
    
    // MARK: Clipboard
    static let clipboardHistoryEnabled = Key<Bool>("clipboardHistoryEnabled", default: true)

    // MARK: Calendar
    static let calendarSelectionState = Key<CalendarSelectionState>("calendarSelectionState", default: .all)
    static let hideAllDayEvents = Key<Bool>("hideAllDayEvents", default: false)
    static let showFullEventTitles = Key<Bool>("showFullEventTitles", default: false)
    static let autoScrollToNextEvent = Key<Bool>("autoScrollToNextEvent", default: true)
    
    // MARK: Fullscreen Media Detection
    static let hideNotchOption = Key<HideNotchOption>("hideNotchOption", default: .nowPlayingOnly)
    
    // MARK: Media Controller
    static let mediaController = Key<MediaControllerType>("mediaController", default: defaultMediaController)
    
    // MARK: Advanced Settings
    static let useCustomAccentColor = Key<Bool>("useCustomAccentColor", default: false)
    static let customAccentColorData = Key<Data?>("customAccentColorData", default: nil)
    // Show or hide the title bar
    static let hideTitleBar = Key<Bool>("hideTitleBar", default: true)
    
    // Helper to determine the default media controller based on NowPlaying deprecation status
    static var defaultMediaController: MediaControllerType {
        if MusicManager.shared.isNowPlayingDeprecated {
            return .appleMusic
        } else {
            return .nowPlaying
        }
    }

    static let didClearLegacyURLCacheV1 = Key<Bool>("didClearLegacyURLCache_v1", default: false)
}
