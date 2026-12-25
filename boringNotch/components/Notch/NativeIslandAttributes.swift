import Foundation
import SwiftUI
#if ENABLE_MACOS_NATIVE_ISLAND
import ActivityKit
#endif

// MARK: - 原生灵动岛与扩展共享数据模型

extension String {
    func islandClipped(_ maxCount: Int) -> String {
        let trimmed = self
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCount else { return trimmed }
        if maxCount <= 1 { return String(trimmed.prefix(maxCount)) }
        return String(trimmed.prefix(maxCount - 1)) + "…"
    }
}

enum NativeIslandKind: String, Codable, Hashable, Sendable {
    case agent
    case shelf
    case clipboard
    case calendar
    case battery
    case headphones
    case faceUnlock
    case weather
    case hud
    case music
    case idle
}

struct NativeIslandHeadphonePayload: Codable, Hashable, Sendable {
    var symbol: String
    var status: String
    var battery: Int?
    var leftBattery: Int?
    var rightBattery: Int?
    var caseBattery: Int?
    var leftCharging: Bool
    var rightCharging: Bool
    var caseCharging: Bool
    var isAirPods: Bool
    var isWearing: Bool
    var isPreview: Bool
}

enum NativeIslandPinnedModule: String, Codable, Hashable, Sendable, CaseIterable {
    case auto
    case agent
    case shelf
    case clipboard
    case calendar
    case battery

    var displayName: String {
        switch self {
        case .auto: return "智能"
        case .agent: return "Agent"
        case .shelf: return "文件架"
        case .clipboard: return "剪贴板"
        case .calendar: return "日历"
        case .battery: return "电池"
        }
    }

    var symbolName: String {
        switch self {
        case .auto: return "sparkles"
        case .agent: return "terminal.fill"
        case .shelf: return "tray.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .calendar: return "calendar"
        case .battery: return "bolt.fill"
        }
    }
}

enum NativeIslandAgentBrand: String, Codable, Hashable, Sendable, CaseIterable {
    case claude
    case codex
    case antigravity
    case gemini
    case doubao
    case cursor
    case codebuddy
    case opencode
    case copilot
    case orca
    case generic

    init(source: String?) {
        let raw = (source ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.contains("claude") { self = .claude }
        else if raw.contains("codex") || raw.contains("openai") { self = .codex }
        else if raw.contains("antigravity") || raw == "agy" { self = .antigravity }
        else if raw.contains("gemini") { self = .gemini }
        else if raw.contains("doubao") || raw.contains("豆包") { self = .doubao }
        else if raw.contains("cursor") { self = .cursor }
        else if raw.contains("codebuddy") { self = .codebuddy }
        else if raw.contains("opencode") { self = .opencode }
        else if raw.contains("copilot") { self = .copilot }
        else if raw.contains("orca") { self = .orca }
        else { self = .generic }
    }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini CLI"
        case .doubao: return "豆包"
        case .cursor: return "Cursor"
        case .codebuddy: return "CodeBuddy"
        case .opencode: return "OpenCode"
        case .copilot: return "Copilot"
        case .orca: return "Orca"
        case .generic: return "Notch Harbor"
        }
    }

    var shortBrandTitle: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini"
        case .doubao: return "豆包"
        case .cursor: return "Cursor"
        case .codebuddy: return "CodeBuddy"
        case .opencode: return "OpenCode"
        case .copilot: return "Copilot"
        case .orca: return "Orca"
        case .generic: return "Harbor"
        }
    }

    var taskSymbolName: String {
        switch self {
        case .claude: return "sparkles"
        case .codex: return "terminal.fill"
        case .antigravity: return "atom"
        case .gemini: return "sparkle"
        case .doubao: return "bubble.left.fill"
        case .cursor: return "cursorarrow.rays"
        case .codebuddy: return "chevron.left.forwardslash.chevron.right"
        case .opencode: return "command"
        case .copilot: return "cpu.fill"
        case .orca: return "dot.radiowaves.left.and.right"
        case .generic: return "bubble.left.fill"
        }
    }

    var loopLabelPrefix: String {
        switch self {
        case .claude: return "Turn"
        case .codex: return "Exec"
        case .antigravity: return "Loop"
        case .gemini: return "Step"
        case .doubao: return "Task"
        case .cursor: return "Edit"
        case .codebuddy: return "Run"
        case .opencode: return "Step"
        case .copilot: return "Step"
        case .orca: return "Run"
        case .generic: return "Loop"
        }
    }

    var pillBackgroundTint: Color {
        self == .generic ? Color.white.opacity(0.14) : brandColor.opacity(0.22)
    }

    var pillBorderTint: Color {
        self == .generic ? Color.white.opacity(0.16) : brandColor.opacity(0.42)
    }

    var iconFileName: String { rawValue }

    var brandColor: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34)
        case .codex: return Color(red: 0.06, green: 0.64, blue: 0.50)
        case .antigravity: return Color(red: 0.44, green: 0.42, blue: 0.96)
        case .gemini: return Color(red: 0.31, green: 0.55, blue: 0.97)
        case .doubao: return Color(red: 0.23, green: 0.51, blue: 0.96)
        case .cursor: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .codebuddy: return Color(red: 0.00, green: 0.83, blue: 0.67)
        case .opencode: return Color(red: 0.96, green: 0.62, blue: 0.04)
        case .copilot: return Color(red: 0.52, green: 0.47, blue: 0.95)
        case .orca: return Color(red: 0.08, green: 0.72, blue: 0.65)
        case .generic: return Color(red: 0.42, green: 0.62, blue: 1.00)
        }
    }

    var secondaryColor: Color {
        switch self {
        case .claude: return Color(red: 0.95, green: 0.66, blue: 0.48)
        case .codex: return Color(red: 0.38, green: 0.89, blue: 0.73)
        case .antigravity: return Color(red: 0.13, green: 0.83, blue: 0.93)
        case .gemini: return Color(red: 0.85, green: 0.40, blue: 0.44)
        case .doubao: return Color(red: 0.45, green: 0.72, blue: 1.00)
        case .cursor: return Color(red: 0.90, green: 0.92, blue: 0.96)
        case .codebuddy: return Color(red: 0.05, green: 0.65, blue: 0.91)
        case .opencode: return Color(red: 0.98, green: 0.80, blue: 0.28)
        case .copilot: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .orca: return Color(red: 0.34, green: 0.85, blue: 0.95)
        case .generic: return Color(red: 0.66, green: 0.78, blue: 1.00)
        }
    }
}

enum NativeIslandUrgency: String, Codable, Hashable, Sendable {
    case approval
    case attention
    case runningTool
    case thinking
    case playing
    case done
    case idle

    var isBusy: Bool {
        self == .thinking || self == .runningTool
    }

    var requiresIntervention: Bool {
        self == .approval || self == .attention
    }

    /// 紧凑态严格 <= 2 汉字，防止 macOS 灵动岛右侧被截断成「…」
    var compactLabel: String {
        switch self {
        case .approval: return "审批"
        case .attention: return "确认"
        case .runningTool: return "执行"
        case .thinking: return "思考"
        case .playing: return "播放"
        case .done: return "完成"
        case .idle: return "待命"
        }
    }

    var fullLabel: String {
        switch self {
        case .approval: return "等待审批"
        case .attention: return "需要关注"
        case .runningTool: return "调用工具"
        case .thinking: return "正在思考"
        case .playing: return "正在播放"
        case .done: return "刚完成"
        case .idle: return "待命中"
        }
    }

    var tintColor: Color {
        switch self {
        case .approval: return Color(red: 1.00, green: 0.58, blue: 0.16)
        case .attention: return Color(red: 1.00, green: 0.78, blue: 0.22)
        case .runningTool: return Color(red: 0.22, green: 0.78, blue: 0.98)
        case .thinking: return Color(red: 0.64, green: 0.56, blue: 1.00)
        case .playing: return Color(red: 0.30, green: 0.85, blue: 0.62)
        case .done: return Color(red: 0.22, green: 0.83, blue: 0.55)
        case .idle: return Color.white.opacity(0.48)
        }
    }
}

struct NativeIslandBrandGroup: Codable, Hashable, Identifiable, Sendable {
    var id: String { brand.rawValue }
    var brand: NativeIslandAgentBrand
    var sessionCount: Int
    var quotaPrimaryRemaining: Double?
    var quotaSecondaryRemaining: Double?
    var urgency: NativeIslandUrgency
    var representativeActivityID: String
    var isFocused: Bool
}

struct NativeIslandAgentSwitcherItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var kind: NativeIslandKind = .agent
    var brand: NativeIslandAgentBrand
    var sessionIndex: Int
    var symbolName: String = ""
    var shortLabel: String = ""
    var urgency: NativeIslandUrgency
    var quotaPrimaryRemaining: Double?
    var quotaSecondaryRemaining: Double?
    var isFocused: Bool
}

struct NativeIslandSecondaryChip: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var kind: NativeIslandKind
    var brand: NativeIslandAgentBrand
    var title: String
    var subtitle: String
    var shortBadge: String
    var urgency: NativeIslandUrgency
    var orbDesign: ThinkingOrbDesign
    var quotaPrimaryRemaining: Double?
    var quotaSecondaryRemaining: Double?
    var isAlert: Bool
}

struct NotchHarborIslandContentState: Codable, Hashable, Sendable {
    var activityID: String
    var targetTab: String
    var kind: NativeIslandKind
    var brand: NativeIslandAgentBrand
    var urgency: NativeIslandUrgency
    var title: String
    var subtitle: String
    var currentToolName: String
    var statusSummaryLabel: String
    var quotaBadgeText: String
    var thoughtSnippet: String
    var hasThought: Bool
    var thoughtNote: String
    var symbolName: String
    var startDate: Date
    var activeCount: Int
    var attentionCount: Int
    var stepCount: Int
    var orbDesign: ThinkingOrbDesign
    var quotaPrimaryRemaining: Double?
    var quotaSecondaryRemaining: Double?
    var badgeValueText: String
    var progressFraction: Double?
    var approvalRequestID: String?
    var approvalSessionID: String?
    var actionURL: String?
    var actionLabel: String?
    var pinnedModule: NativeIslandPinnedModule
    var secondaryChips: [NativeIslandSecondaryChip]
    var agentBrandGroups: [NativeIslandBrandGroup]
    var agentSwitchers: [NativeIslandAgentSwitcherItem]
    var headphonePayload: NativeIslandHeadphonePayload? = nil
    var albumArtJPEGData: Data? = nil
    var recentActionLogs: [String] = []
    var elapsedLabel: String? = nil
    var animPhase: Int
    // Optional so an already-running activity from the previous build still decodes.
    var orbTransitionSeconds: Double? = nil

    static var idleDefault: Self {
        Self(
            activityID: "harbor:idle",
            targetTab: "agent",
            kind: .idle,
            brand: .generic,
            urgency: .idle,
            title: "Notch Harbor",
            subtitle: "原生灵动岛已就绪",
            currentToolName: "",
            statusSummaryLabel: "待命中",
            quotaBadgeText: "",
            thoughtSnippet: "",
            hasThought: false,
            thoughtNote: "",
            symbolName: "sparkles",
            startDate: Date(),
            activeCount: 0,
            attentionCount: 0,
            stepCount: 0,
            orbDesign: .breathing,
            quotaPrimaryRemaining: nil,
            quotaSecondaryRemaining: nil,
            badgeValueText: "待命",
            progressFraction: nil,
            approvalRequestID: nil,
            approvalSessionID: nil,
            actionURL: "notchharbor://workspace?tab=agent",
            actionLabel: "打开工作台",
            pinnedModule: .auto,
            secondaryChips: [],
            agentBrandGroups: [],
            agentSwitchers: [],
            animPhase: 0
        )
    }
}

#if ENABLE_MACOS_NATIVE_ISLAND
struct NotchHarborIslandAttributes: ActivityAttributes {
    public typealias ContentState = NotchHarborIslandContentState
    var hubName: String
}
#endif

#if ENABLE_MACOS_NATIVE_ISLAND && canImport(AppIntents)
import AppIntents

enum NativeIslandDistributedNotification {
    static let focusAgent = Notification.Name("com.notchharbor.island.focus-agent")
    static let dismissTransient = Notification.Name("com.notchharbor.island.dismiss")
}

struct FocusIslandAgentIntent: AppIntent {
    static var title: LocalizedStringResource = "切换灵动岛 Agent"
    static var openAppWhenRun: Bool { false }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Agent ID")
    var agentID: String

    init() {
        self.agentID = ""
    }

    init(agentID: String) {
        self.agentID = agentID
    }

    func perform() async throws -> some IntentResult {
        guard !agentID.isEmpty else { return .result() }
        DistributedNotificationCenter.default().postNotificationName(
            NativeIslandDistributedNotification.focusAgent,
            object: agentID,
            userInfo: nil,
            deliverImmediately: true
        )
        return .result()
    }
}

struct DismissIslandTransientIntent: AppIntent {
    static var title: LocalizedStringResource = "收起灵动岛提醒"
    static var openAppWhenRun: Bool { false }
    static var isDiscoverable: Bool { false }

    init() {}

    func perform() async throws -> some IntentResult {
        DistributedNotificationCenter.default().postNotificationName(
            NativeIslandDistributedNotification.dismissTransient,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        return .result()
    }
}
#endif
