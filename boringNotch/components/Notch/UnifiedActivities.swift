// Unified activity presentation. See docs/ACTIVITY_SOURCES.md for design sources.
import SwiftUI
import AppKit
import Combine
import CoreAudio
import CryptoKit

// Adapted from Agent Notch's SessionRowPresentation / UsageLimitMonitor.
// Apache-2.0 attribution is retained in ThirdParty/AgentNotch.
struct AgentChildProgress: Codable, Equatable { var id: String; var active: Bool }
struct AgentToolStep: Codable, Equatable, Identifiable {
    var id: String
    var tool: String
    var returned: Bool
    var startedAt: Double?

    var isValid: Bool {
        id.count <= 32 && tool.count <= 96 && (startedAt.map { $0.isFinite && $0 > 0 } ?? true)
    }
}

struct AgentSessionTokens: Codable, Equatable {
    var total: Int
    var input: Int?
    var output: Int?

    var isValid: Bool {
        (1...10_000_000_000).contains(total)
            && [input, output].compactMap { $0 }.allSatisfy { (0...total).contains($0) }
    }
}

enum AgentIslandPhase: String, CaseIterable {
    case processing
    case runningTool = "running_tool"
    case compacting
    case waitingForApproval = "waiting_for_approval"
    case waitingForInput = "waiting_for_input"
    case finished
    case failed

    var isTerminal: Bool { self == .finished || self == .failed }

    var symbol: String {
        switch self {
        case .processing: "circle.dotted"
        case .runningTool: "terminal"
        case .compacting: "arrow.down.to.line"
        case .waitingForApproval: "hand.raised.fill"
        case .waitingForInput: "bubble.left.fill"
        case .finished: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    /// Coarse read of what a tool is doing, so the satellite can show a
    /// terminal, a document, a pencil or a magnifier instead of one glyph for
    /// every tool call.
    enum AgentToolGlyph {
        case command, read, edit, search, subagent, network, other

        init(tool: String?) {
            let name = (tool ?? "").lowercased()
            if name.isEmpty { self = .other }
            else if name.contains("apply_patch") || ["edit", "write", "multiedit", "str_replace_editor"].contains(name) { self = .edit }
            else if name.contains("exec_command") || name.contains("bash") || name.contains("shell") { self = .command }
            else if name.contains("search") || ["grep", "glob", "rg"].contains(name) { self = .search }
            else if name.contains("read") || name.contains("view_file") || name.contains("open_file") { self = .read }
            else if name.contains("subagent") || name.contains("spawn") || name.contains("wait_agent") { self = .subagent }
            else if name.contains("fetch") || name.contains("http") || name.contains("web") { self = .network }
            else { self = .other }
        }
    }

    /// Which outline to draw for this state, when the outline set can say it.
    /// Waiting/processing keep SF Symbols: there is no lucide stroke that reads
    /// as "hand raised" at 14 pt, and faking one would be worse than the system
    /// glyph it replaces.
    func morphGlyph(tool: String?) -> HarborMorphGlyph? {
        switch self {
        case .runningTool:
            switch AgentToolGlyph(tool: tool) {
            case .command, .other: .terminal
            case .read: .fileText
            case .edit: .pencil
            case .search: .search
            case .subagent: .users
            case .network: .globe
            }
        case .finished: .check
        case .failed: .x
        default: nil
        }
    }

    var tint: Color {
        switch self {
        case .processing: .white.opacity(0.9)
        case .runningTool: .cyan
        case .compacting: .purple
        case .waitingForApproval: .orange
        case .waitingForInput: .yellow
        case .finished: .green
        case .failed: .red
        }
    }

    var attentionPriority: Int {
        switch self {
        case .waitingForApproval: 2
        case .waitingForInput: 1
        default: 0
        }
    }
}

struct AgentProgress: Codable, Equatable {
    var phase: String
    var observedAt: Double
    var children: [AgentChildProgress]
    var lastTool: String? = nil
    var recentTools: [AgentToolStep]? = nil
    var tokenUsage: AgentSessionTokens? = nil
    var requestID: String? = nil
    var statusText: String? = nil
    var turnStartedAt: Double? = nil

    var islandPhase: AgentIslandPhase? { AgentIslandPhase(rawValue: phase) }

    var isValid: Bool {
        islandPhase != nil
            && observedAt.isFinite && observedAt > 0 && children.count <= 16
            && children.allSatisfy { $0.id.count <= 64 }
            && (lastTool?.count ?? 0) <= 96 && (requestID?.count ?? 0) <= 64
            && (statusText?.count ?? 0) <= 120
            && (turnStartedAt.map { $0.isFinite && $0 > 0 } ?? true)
            && (recentTools.map { $0.count <= 6 && $0.allSatisfy(\.isValid) } ?? true)
            && (tokenUsage?.isValid ?? true)
    }
    var title: String {
        switch phase {
        case "running_tool": return "正在调用工具"
        case "compacting": return "正在整理上下文"
        case "waiting_for_approval": return "等待审批"
        case "waiting_for_input": return "等待输入"
        case "finished": return "本轮已完成"
        case "failed": return "本轮异常结束"
        case "idle": return "暂未活动"
        default: return "正在处理"
        }
    }
}
struct CodexApprovalRequest: Codable, Equatable {
    enum Choice: String { case allow, deny, native }
    enum Submission: String { case notSent, unconfirmed, confirmed }

    let id: UUID
    let sessionID: UUID
    let tool: String
    let cwd: String
    let reason: String
    let command: String?
    let createdAt: TimeInterval
    let expires: TimeInterval
    let pid: Int32
    var route: String? = nil
    var provider: String? = nil
    var denialCancelsTurn: Bool? = nil

    var source: String { provider ?? "codex" }
    var sourceName: String { source == "claude" ? "Claude" : "Codex" }
    var canReviewInNotch: Bool { command != nil && (route == nil || route == "app-server" || route == "desktop-panel") }

    var reviewTitle: String {
        switch tool {
        case "文件变更", "本轮权限", "Codex 桌面审批": tool
        default: "命令执行"
        }
    }

    var reviewSymbol: String {
        switch tool {
        case "文件变更": "doc.text"
        case "本轮权限", "Codex 桌面审批": "lock.shield"
        default: "terminal"
        }
    }


    var sessionActivityID: String {
        SHA256.hash(data: Data((source + "|" + sessionID.uuidString.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }


}

struct AgentUsageWindow: Codable, Equatable {
    var usedPercent: Double
    var windowMinutes: Int?
    var resetsAt: Double?
    var label: String?

    var isValid: Bool {
        usedPercent.isFinite && (0...100).contains(usedPercent)
            && (windowMinutes.map { (1...527040).contains($0) } ?? true)
            && (resetsAt.map { $0.isFinite && $0 > 0 && $0 < Date().timeIntervalSince1970 + 366 * 86400 } ?? true)
            && (label?.count ?? 0) <= 48
    }
    var remaining: Double { 100 - usedPercent }
    var cycle: String {
        switch windowMinutes {
        case 300: return "5 小时"
        case 10_080: return "每周"
        default: break
        }
        if let label { return label }
        guard let windowMinutes else { return "额度" }
        if windowMinutes.isMultiple(of: 1440) { return "\(windowMinutes / 1440) 天" }
        if windowMinutes.isMultiple(of: 60) { return "\(windowMinutes / 60) 小时" }
        return "\(windowMinutes) 分钟"
    }

    func isCurrent(at now: Double) -> Bool { resetsAt.map { $0 > now } ?? true }
}

struct AgentDailyUsagePoint: Codable, Equatable, Hashable {
    let dayKey: String
    let tokens: Int
    let costUSD: Double?

    var isValid: Bool {
        dayKey.utf8.count == 10
            && dayKey.utf8.enumerated().allSatisfy { idx, byte in
                (idx == 4 || idx == 7) ? byte == 45 : (48...57).contains(byte)
            }
            && (0...100_000_000_000_000).contains(tokens)
            && (costUSD.map { $0.isFinite && (0...1_000_000_000).contains($0) } ?? true)
            && (tokens > 0 || (costUSD ?? 0) > 0)
    }
}

struct AgentProviderUsage: Codable, Equatable, Identifiable {
    struct Billing: Codable, Equatable {
        let currencyCode: String
        let used: Double?
        let limit: Double?
        let balance: Double?

        var isValid: Bool {
            let amounts = [used, limit, balance].compactMap { $0 }
            return !amounts.isEmpty && amounts.allSatisfy { $0.isFinite && abs($0) <= 1e12 }
                && (1...12).contains(currencyCode.utf8.count)
                && currencyCode.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) }
        }
    }

    let id: String
    let updatedAt: Double
    let windows: [AgentUsageWindow]
    let billing: Billing?
    let localTokens30Days: Int?
    var planName: String? = nil
    var creditsRemaining: Double? = nil
    var tokens1Day: Int? = nil
    var tokensAllTime: Int? = nil
    var cost1DayUSD: Double? = nil
    var cost30DaysUSD: Double? = nil
    var resetCount: Int? = nil
    var resetExpiresAt: Double? = nil
    var dailyActivity: [AgentDailyUsagePoint]? = nil
    var accountName: String? = nil
    var accountEmail: String? = nil
    var accountAvatarURL: String? = nil
    var isAwaitingSync: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, updatedAt, windows, billing, localTokens30Days
        case planName, creditsRemaining, tokens1Day, tokensAllTime
        case cost1DayUSD, cost30DaysUSD, resetCount, resetExpiresAt, dailyActivity
        case accountName, accountEmail, accountAvatarURL
    }

    static func geminiAwaitingSync(at now: Double = Date().timeIntervalSince1970) -> Self {
        Self(id: "gemini", updatedAt: now, windows: [], billing: nil, localTokens30Days: nil, isAwaitingSync: true)
    }

    static func antigravityAwaitingSync(at now: Double = Date().timeIntervalSince1970) -> Self {
        Self(id: "antigravity", updatedAt: now, windows: [], billing: nil, localTokens30Days: nil, isAwaitingSync: true)
    }

    var isValid: Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            && updatedAt.isFinite && updatedAt > 0 && updatedAt <= Date().timeIntervalSince1970 + 5
            && windows.count <= 8 && windows.allSatisfy(\.isValid)
            && (billing?.isValid ?? true)
            && (localTokens30Days.map { (0...100_000_000_000_000).contains($0) } ?? true)
            && (planName.map { (1...32).contains($0.count) } ?? true)
            && (creditsRemaining.map { $0.isFinite && (0...1_000_000_000_000).contains($0) } ?? true)
            && (tokens1Day.map { (0...100_000_000_000_000).contains($0) } ?? true)
            && (tokensAllTime.map { (0...1_000_000_000_000_000).contains($0) } ?? true)
            && (cost1DayUSD.map { $0.isFinite && (0...1_000_000_000).contains($0) } ?? true)
            && (cost30DaysUSD.map { $0.isFinite && (0...1_000_000_000).contains($0) } ?? true)
            && (resetCount.map { (0...1_000_000).contains($0) } ?? true)
            && (resetExpiresAt.map { $0.isFinite && $0 > 0 && $0 < Date().timeIntervalSince1970 + 732 * 86400 } ?? true)
            && (dailyActivity.map { $0.count <= 365 && $0.allSatisfy(\.isValid) } ?? true)
            && (accountName.map { (1...120).contains($0.count) } ?? true)
            && (accountEmail.map { (3...160).contains($0.count) && $0.contains("@") } ?? true)
            && (accountAvatarURL.map { $0.count <= 512 && ($0.hasPrefix("https://") || $0.hasPrefix("http://")) } ?? true)
            && (!windows.isEmpty || billing != nil || localTokens30Days != nil || tokensAllTime != nil || !(dailyActivity ?? []).isEmpty)
    }

    var isGeminiDualPool: Bool {
        id == "antigravity" || windows.contains(where: Self.isClaudeGPTWindow)
    }

    var name: String {
        switch id {
        case "codex": "Codex"
        case "claude": "Claude"
        case "antigravity": "Antigravity"
        case "gemini": "Gemini"
        case "grok": "Grok"
        case "openai": "OpenAI API"
        case "openrouter": "OpenRouter"
        case "seed", "doubao", "doubao-desktop": "Seed"
        case "glm", "zhipu": "GLM"
        case "qwen-cloud": "通义千问"
        case "deepseek": "DeepSeek"
        case "kimi": "Kimi"
        case "minimax": "MiniMax"
        case "mistral": "Mistral"
        case "cursor": "Cursor"
        case "copilot": "GitHub Copilot"
        case "windsurf": "Windsurf"
        case "cline": "Cline"
        default: id.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    var showsQuotaRings: Bool {
        isGeminiDualPool || (!windows.isEmpty && (billing == nil || windows.contains { $0.windowMinutes == 300 || $0.windowMinutes == 10_080 }))
    }

    static func isClaudeGPTWindow(_ window: AgentUsageWindow) -> Bool {
        guard let raw = window.label?.lowercased(), !raw.isEmpty else { return false }
        return raw.contains("claude") || raw.contains("gpt") || raw.contains("3p")
            || raw.contains("sonnet") || raw.contains("opus")
    }

    struct GeminiDualArcLevels: Hashable {
        let outerMajorGemini: Double?
        let outerMinorClaudeGPT: Double?
        let innerMajorGemini: Double?
        let innerMinorClaudeGPT: Double?

        var hasClaudeGPTPool: Bool {
            outerMinorClaudeGPT != nil || innerMinorClaudeGPT != nil
        }
    }

    func geminiDualArcLevels(at now: Double) -> GeminiDualArcLevels {
        let currentWindows = windows.filter { isCurrent($0, at: now) }
        let claudePool = currentWindows.filter(Self.isClaudeGPTWindow)
        let geminiPool = currentWindows.filter { !Self.isClaudeGPTWindow($0) }

        func resolvePair(_ pool: [AgentUsageWindow]) -> (outer: Double?, inner: Double?) {
            guard !pool.isEmpty else { return (nil, nil) }
            let hasStandardCadence = pool.contains { $0.windowMinutes == 300 || $0.windowMinutes == 10_080 }
            if hasStandardCadence {
                let outer = pool.filter { $0.windowMinutes == 300 }.map(\.remaining).min()
                let inner = pool.filter { $0.windowMinutes == 10_080 }.map(\.remaining).min()
                return (outer, inner)
            }
            let short = pool.first { ($0.windowMinutes ?? 300) < 1440 }
            let long = pool.first { ($0.windowMinutes ?? 0) >= 1440 }
            if short != nil || long != nil {
                let outer = short?.remaining ?? pool.first?.remaining
                let inner = long?.remaining ?? (pool.count > 1 ? pool.dropFirst().first?.remaining : nil)
                return (outer, inner)
            }
            return (pool.first?.remaining, pool.dropFirst().first?.remaining)
        }

        let gem = resolvePair(geminiPool)
        let thirdParty = resolvePair(claudePool)
        return GeminiDualArcLevels(
            outerMajorGemini: gem.outer,
            outerMinorClaudeGPT: thirdParty.outer,
            innerMajorGemini: gem.inner,
            innerMinorClaudeGPT: thirdParty.inner
        )
    }

    static func matchesProviderID(_ providerID: String, query: String) -> Bool {
        let a = providerID.lowercased()
        let b = query.lowercased()
        if a == b { return true }
        let openaiGroup: Set<String> = ["codex", "openai", "gpt"]
        if openaiGroup.contains(a) && openaiGroup.contains(b) { return true }
        let seedGroup: Set<String> = ["seed", "doubao", "doubao-desktop"]
        if seedGroup.contains(a) && seedGroup.contains(b) { return true }
        let glmGroup: Set<String> = ["glm", "zhipu"]
        if glmGroup.contains(a) && glmGroup.contains(b) { return true }
        return false
    }

    func window(minutes: Int, at now: Double) -> AgentUsageWindow? {
        windows.first { $0.windowMinutes == minutes && isCurrent($0, at: now) }
    }

    func isCurrent(_ window: AgentUsageWindow, at now: Double) -> Bool {
        now - updatedAt < 86400 && window.isCurrent(at: now)
    }

    enum Exhaustion: Equatable {
        case depleted
        case beforeReset(Date)
        case lastsUntilReset
        case unavailable
    }

    func exhaustion(for window: AgentUsageWindow, at now: Double) -> Exhaustion {
        guard isCurrent(window, at: now) else { return .unavailable }
        if window.usedPercent >= 100 { return .depleted }
        guard let reset = window.resetsAt, let minutes = window.windowMinutes,
              updatedAt < reset else { return .unavailable }
        let duration = Double(minutes) * 60
        let elapsed = updatedAt - (reset - duration)
        // Give the current cycle time to accumulate a meaningful observation.
        guard elapsed >= max(60, duration * 0.03) else { return .unavailable }
        if window.usedPercent == 0 { return .lastsUntilReset }
        let estimate = updatedAt + elapsed * window.remaining / window.usedPercent
        guard estimate > now else { return .unavailable }
        return estimate < reset ? .beforeReset(Date(timeIntervalSince1970: estimate)) : .lastsUntilReset
    }

    static func selected(from providers: [Self], preferred: String, active: String?) -> Self? {
        if !preferred.isEmpty {
            if let explicit = providers.first(where: { matchesProviderID($0.id, query: preferred) }) {
                return explicit
            }
            if preferred == "antigravity" {
                return antigravityAwaitingSync()
            }
            if preferred == "gemini" {
                return geminiAwaitingSync()
            }
        }
        if preferred.isEmpty, let active, !active.isEmpty {
            if let live = providers.first(where: { matchesProviderID($0.id, query: active) }) {
                return live
            }
            if active == "antigravity" {
                return antigravityAwaitingSync()
            }
            if active == "gemini" {
                return geminiAwaitingSync()
            }
            return Self(id: active == "doubao-desktop" ? "doubao" : active,
                        updatedAt: Date().timeIntervalSince1970, windows: [],
                        billing: nil, localTokens30Days: nil, isAwaitingSync: true)
        }
        let now = Date().timeIntervalSince1970
        let available = providers.filter { provider in
            !provider.isAwaitingSync && now - provider.updatedAt < 86400
                && (provider.windows.contains { $0.isCurrent(at: now) } || provider.billing?.isValid == true)
        }
        return available.first { $0.id == "codex" }
            ?? available.max { $0.updatedAt < $1.updatedAt }
    }
}

private struct AgentUsageSnapshot: Decodable {
    let primary: AgentUsageWindow?
    let secondary: AgentUsageWindow?
    let updatedAt: Double

    var provider: AgentProviderUsage {
        .init(id: "codex", updatedAt: updatedAt, windows: [primary, secondary].compactMap { $0 },
              billing: nil, localTokens30Days: nil)
    }
}


struct IslandActivity: Identifiable, Equatable, Codable {
    var id: String
    var kind: String
    var title: String
    var detail: String
    var symbol: String
    var priority: Int
    var expires: Double
    var source: String? = nil
    var sessionID: String? = nil
    var progress: AgentProgress? = nil
    var sessionTitle: String? = nil
    var conversationID: String? = nil
    var weatherStartsAt: Double? = nil
    /// How many distinct states this one island stands for. Two states of the
    /// same agent belong in a single satellite; the badge says how many are
    /// folded in rather than spawning a second circle.
    var stateCount: Int = 1
    enum CodingKeys: String, CodingKey {
        case id, kind, title, detail, symbol, priority, expires, source, sessionID, progress, sessionTitle, conversationID, weatherStartsAt, stateCount
    }
}

extension IslandActivity {
    var weatherWarningURL: URL? {
        guard kind == "weather-warning", let source, let url = URL(string: source),
              url.scheme == "https", url.host == "nmc.cn", url.path.hasPrefix("/publish/alarm/") else { return nil }
        return url
    }

    var isGeneratingAgentReply: Bool { kind == "agent-reply-generating" }

    /// The island a state belongs to. Every agent surface is keyed by its source
    /// so one CLI can never split itself into a head and a satellite: the split
    /// is per agent, not per session state.
    var groupKey: String {
        switch kind {
        case "agent", "agent-reply-generating", "agent-completion":
            return "agent:" + (source ?? "unknown")
        default:
            return id
        }
    }

    /// Identity that survives a presentation rewriting the id. `headphoneNotice`
    /// re-ids the same AirPods activity for the wing, so `groupKey` alone let the
    /// head's own copy come back as a detached island — one pair of AirPods,
    /// two beads.
    var islandIdentity: String {
        switch kind {
        case "headphones", "headphone-lid": return "headphones"
        default: return groupKey
        }
    }

    var agentCurrentAction: String {
        let fallback = title.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
        guard let progress = progress else { return fallback.isEmpty ? "状态尚未更新" : fallback }
        if progress.islandPhase?.isTerminal != true,
           let live = progress.statusText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        let tool = (progress.recentTools?.last?.tool ?? progress.lastTool ?? "").lowercased()
        if progress.phase == "running_tool" || (progress.phase == "processing" && !tool.isEmpty) {
            if tool.contains("apply_patch") || tool.contains("replace_file") || tool.contains("write_to_file") || ["edit", "write", "multiedit", "str_replace_editor"].contains(tool) { return "正在修改代码文件" }
            if tool.contains("run_command") || tool.contains("exec_command") || tool.contains("command_status") || tool == "bash" || tool.contains("shell") { return "正在执行终端命令" }
            if tool.contains("search") || tool.contains("find_by_name") || ["grep", "glob", "rg"].contains(tool) { return "正在检索代码与文件" }
            if tool.contains("read_file") || tool.contains("view_file") || tool.contains("open_file") || tool == "read" { return "正在读取文件内容" }
            if tool.contains("list_dir") { return "正在浏览目录结构" }
            if tool.contains("browser") || tool.contains("fetch") || tool.contains("web") { return "正在检索网页资料" }
            if tool.contains("spawn_agent") || tool.contains("invoke_subagent") { return "正在启动子 Agent" }
            if tool.contains("wait_agent") { return "正在等待子 Agent" }
            if progress.phase == "running_tool" { return progress.title }
        }
        switch progress.phase {
        case "processing": return "思考中"
        case "running_tool": return progress.title
        default: return progress.title
        }
    }

    var isCompletedAgentSession: Bool {
        kind == "agent" && progress?.islandPhase?.isTerminal == true
    }

    var agentAttentionKey: String? {
        guard kind == "agent", let phase = progress?.islandPhase,
              phase == .waitingForApproval || phase == .waitingForInput else { return nil }
        let request = progress?.requestID.map { ":" + $0 } ?? ""
        return id + ":attention:" + phase.rawValue + request
    }

    var hasPendingAgentApproval: Bool {
        kind == "agent" && progress?.islandPhase == .waitingForApproval
    }

    var needsDoubaoApproval: Bool { source == "doubao" && hasPendingAgentApproval }

    func destinationAgentID(in sessions: [IslandActivity]) -> String? {
        let conversation = conversationID ?? sessionID
        return sessions.first {
            if id == $0.id { return true }
            if isCompletedAgentSession, let stamp = progress?.observedAt,
               id == $0.id + ":completion:" + String(stamp) { return true }
            return conversation != nil && $0.source == source && ($0.conversationID ?? $0.sessionID) == conversation
        }?.id
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        kind = try values.decode(String.self, forKey: .kind)
        title = try values.decode(String.self, forKey: .title)
        detail = try values.decode(String.self, forKey: .detail)
        symbol = try values.decode(String.self, forKey: .symbol)
        priority = try values.decode(Int.self, forKey: .priority)
        expires = try values.decode(Double.self, forKey: .expires)
        source = try? values.decode(String.self, forKey: .source)
        sessionID = try? values.decode(String.self, forKey: .sessionID)
        sessionTitle = try? values.decode(String.self, forKey: .sessionTitle)
        conversationID = try? values.decode(String.self, forKey: .conversationID)
        weatherStartsAt = try? values.decode(Double.self, forKey: .weatherStartsAt)
        // A missing or malformed optional extension must not discard a valid
        // legacy session, or the other sessions in the same snapshot.
        progress = try? values.decode(AgentProgress.self, forKey: .progress)
        stateCount = (try? values.decode(Int.self, forKey: .stateCount)) ?? 1
    }
}

enum AgentReplyMotionSettings {
    static let enabledKey = "agentReplyHeadMotionEnabled"
    static let testedKey = "agentReplyHeadMotionTested"
    static let previewPrefix = "preview:agent-reply-motion:"
}

struct CompactAlertCountdown: Equatable {
    let duration: Duration
    private var budget: Duration
    private var runningSince: ContinuousClock.Instant?

    init(duration: Duration, now: ContinuousClock.Instant, paused: Bool) {
        self.duration = duration
        budget = duration
        runningSince = paused ? nil : now
    }

    var isPaused: Bool { runningSince == nil }

    func remaining(at now: ContinuousClock.Instant) -> Duration {
        let elapsed = runningSince.map { max(.zero, $0.duration(to: now)) } ?? .zero
        return max(.zero, budget - elapsed)
    }

    func fractionRemaining(at now: ContinuousClock.Instant) -> Double {
        duration > .zero ? remaining(at: now) / duration : 0
    }

    mutating func setPaused(_ paused: Bool, at now: ContinuousClock.Instant) {
        guard paused != isPaused else { return }
        budget = remaining(at: now)
        runningSince = paused ? nil : now
    }
}

enum AgentCompletionHaloSettings {
    static let durationKey = "agentCompletionHaloDuration"
    static let defaultDuration = 8.0
    static let durationRange: ClosedRange<Double> = 0...20

    // A Settings demo must work when the user has turned off real notifications,
    // without overwriting their choice. A changed duration keeps the original start.
    struct Pulse: Equatable {
        let start: Date
        let preview: Bool
        init(start: Date = .now, preview: Bool = false) {
            self.start = start
            self.preview = preview
        }

        func duration(_ preference: Double) -> TimeInterval {
            let value = AgentCompletionHaloSettings.normalizedDuration(preference)
            return preview && value == 0 ? 6 : value
        }

        func end(_ preference: Double) -> Date {
            start.addingTimeInterval(duration(preference))
        }
    }

    static func readyTime(afterClosingAt closedAt: Date, reduceMotion: Bool) -> Date {
        // Wait for the compact close spring and its content transition to settle.
        closedAt.addingTimeInterval(reduceMotion ? 0 : 0.48)
    }

    static func normalizedDuration(_ value: Double) -> Double {
        guard value.isFinite else { return defaultDuration }
        return min(durationRange.upperBound, max(durationRange.lowerBound, value))
    }
}

struct AgentCompletionHoverReplay {
    static let popupDuration: Duration = .seconds(2)

    static func replyPopupDuration(headphonesConnected: Bool, headControlEnabled: Bool) -> Duration {
        headphonesConnected || headControlEnabled ? .seconds(5) : popupDuration
    }

    let activity: IslandActivity
    let dismissedAt: ContinuousClock.Instant

    func activity(at hoverStartedAt: ContinuousClock.Instant) -> IslandActivity? {
        let elapsed = dismissedAt.duration(to: hoverStartedAt)
        return elapsed >= .zero && elapsed < .seconds(15) ? activity : nil
    }
}

@MainActor
final class UnifiedActivities: ObservableObject {
    static let shared = UnifiedActivities()
    @Published private(set) var activities: [IslandActivity] = []
    @Published private(set) var completedAgentSessions: [IslandActivity] = []
    var onAgentTurnFinished: ((IslandActivity) -> Void)?
    @Published private(set) var agentUsage: [AgentProviderUsage] = []
    private var cachedBridgeDeepSeekUsage: AgentProviderUsage?
    private var nativeBalanceObservation: AnyCancellable?
    @Published var showPanel = false
    @Published var showDashboard = false
    @Published var lidDetectionEnabled = UserDefaults.standard.object(forKey: "airPodsLidDetection") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(lidDetectionEnabled, forKey: "airPodsLidDetection")
            lidMonitor?.setEnabled(lidDetectionEnabled)
        }
    }
    @Published private(set) var lidDetectionStatus = "开盖检测未启动"
    private var lidMonitor: AirPodsLidMonitor?
    private var proximityIdentity: UUID?
    private var recentWear: (identity: UUID, counter: UInt8)?
    private var audioCueID: UUID?
    private var headphoneLookup: Task<Void, Never>?
    @Published private(set) var headphoneAlert: DeviceAlert?
    @Published private var audioDeviceSnapshot: DeviceAlert?
    private var audioDeviceAddress: String?
    private var audioLookupStartedAt = Date.distantPast
    var connectedAirPods: DeviceAlert? {
        audioDeviceSnapshot.flatMap { $0.isAirPods ? $0 : nil }
    }

    func airPodsOutputDevice(for snapshotID: UUID) -> AudioDeviceID? {
        guard connectedAirPods?.id == snapshotID, lastOutput != kAudioObjectUnknown,
              currentOutput() == lastOutput else { return nil }
        return lastOutput
    }
    private let observeDevices: Bool
    @Published private(set) var bridgeAvailable = false
    private var dismissed: [String: Double] = [:]
    private var expiry: Task<Void, Never>?
    private var expiryDeadline: TimeInterval?
    private var agentObserver: NSObjectProtocol?
    private var usageObserver: NSObjectProtocol?
    private var audioListener: AudioObjectPropertyListenerBlock?
    private var lastOutput: AudioDeviceID = 0
    private var lastHeadphoneNotice = Date.distantPast
    private var lastHeadphoneName = ""
    private let directory: URL
    @Published private(set) var selectedActivityID: String?

    var primary: IslandActivity? {
        if let urgent = activities.first, urgent.priority >= 75 { return urgent }
        return activities.first(where: { $0.id == selectedActivityID }) ?? activities.first
    }
    func selectActivity(_ id: String) { selectedActivityID = selectedActivityID == id ? nil : id }

    var hasActivity: Bool { primary != nil }
    @Published private var completionNotices: [IslandActivity] = []
    @Published private var generatingReplyWings: [String: IslandActivity] = [:]
    private var completionExpiry: Task<Void, Never>?

    private var recentCompletionNotices: [String: Double] = [:]

    func beginAgentReplyGeneration(_ original: IslandActivity, turn: Double) -> String {
        var wing = original
        wing.id = original.id + ":reply-generation:" + String(turn)
        wing.kind = "agent-reply-generating"
        wing.detail = "正在生成快捷回复"
        wing.symbol = "sparkles"
        generatingReplyWings[wing.id] = wing
        return wing.id
    }

    func endAgentReplyGeneration(_ id: String) {
        generatingReplyWings.removeValue(forKey: id)
    }

    @Published private var completionSummaries: [String: String] = [:]

    /// 供侧边栏等外部视图读取的只读快照（原字典保持私有，避免被任意写入）。
    var completionSummaryCount: Int { completionSummaries.count }

    var completionSummaryIDs: Dictionary<String, String>.Keys { completionSummaries.keys }

    func setAgentCompletionSummary(_ summary: String, session: IslandActivity) {
        guard let stamp = session.progress?.observedAt else { return }
        let id = session.id + ":completion:" + String(stamp)
        if completionSummaries.count >= 24 {
            completionSummaries = completionSummaries.filter { recentCompletionNotices[$0.key] != nil }
        }
        completionSummaries[id] = summary
    }

    func agentCompletionSummary(for alert: IslandActivity) -> String {
        if let summary = completionSummaries[alert.id] { return summary }
        if let task = alert.sessionTitle, !task.isEmpty {
            return alert.progress?.phase == "failed" ? "「\(task)」本轮异常结束。" : "已完成「\(task)」。"
        }
        return alert.detail
    }

    func announceAgentCompletion(_ original: IslandActivity, hasReplies: Bool) {
        let now = Date().timeIntervalSince1970
        guard original.isCompletedAgentSession, let finishedAt = original.progress?.observedAt else { return }
        var notice = original
        notice.id = original.id + ":completion:" + String(finishedAt)
        recentCompletionNotices = recentCompletionNotices.filter { $0.value > now - 300 }
        guard recentCompletionNotices[notice.id] == nil else { return }
        recentCompletionNotices[notice.id] = now
        notice.expires = now + 75
        let agent = original.title.components(separatedBy: " · ").first ?? "Agent"
        let failed = original.progress?.phase == "failed"
        notice.title = agent + (failed ? " 运行异常" : " 已完成")
        let fallback = hasReplies ? "任务已完成，可继续追问。" : (failed ? "查看会话详情" : "本轮任务已结束。")
        notice.detail = completionSummaries[notice.id] ?? original.sessionTitle.map {
            failed ? "「\($0)」本轮异常结束。" : "已完成「\($0)」。"
        } ?? fallback
        notice.symbol = failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill"
        completionNotices.append(notice)
        scheduleNextCompletion()
    }

    func consumeAgentCompletionPopup(_ id: String) -> Bool {
        let now = Date().timeIntervalSince1970
        guard let index = completionNotices.firstIndex(where: { $0.id == id && $0.expires > now }) else {
            return false
        }
        completionNotices.remove(at: index)
        scheduleNextCompletion()
        return true
    }

    private func scheduleNextCompletion() {
        completionExpiry?.cancel()
        guard let next = completionNotices.first?.expires else { return }
        completionExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next - Date().timeIntervalSince1970)))
            guard !Task.isCancelled, let self else { return }
            let now = Date().timeIntervalSince1970
            self.completionNotices.removeAll { $0.expires <= now }
            self.scheduleNextCompletion()
        }
    }

    @Published private var codexApprovals: [CodexApprovalRequest] = []

    // These can change independently of the session list, including when
    // approval is resolved in the desktop app and no step follows it.
    var agentAlertChanges: AnyPublisher<Void, Never> {
        Publishers.Merge(
            $codexApprovals.dropFirst().map { _ in () },
            $completionNotices.dropFirst().map { _ in () }
        ).eraseToAnyPublisher()
    }

    private var codexApprovalObserver: NSObjectProtocol?
    private var codexApprovalPoll: Task<Void, Never>?

    private var refreshingCodexApprovals = false
    private var needsCodexApprovalRefresh = false

    private func refreshCodexApprovals() async {
        if refreshingCodexApprovals {
            needsCodexApprovalRefresh = true
            return
        }
        refreshingCodexApprovals = true
        defer { refreshingCodexApprovals = false }
        repeat {
            needsCodexApprovalRefresh = false
            let data = await XPCHelperClient.shared.pendingCodexApprovals()
            guard !Task.isCancelled else { return }
            if let pending = try? JSONDecoder().decode([CodexApprovalRequest].self, from: data),
               pending != codexApprovals {
                codexApprovals = pending
            }
        } while needsCodexApprovalRefresh && !Task.isCancelled
    }

    private func monitorDesktopApprovals() {
        let hookFolder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".multiagent-notch/notch-harbor-approvals", isDirectory: true)
        codexApprovalPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let desktopRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty
                let hookWaiting = !desktopRunning && ((try? FileManager.default.contentsOfDirectory(atPath: hookFolder.path))?
                    .contains { $0.hasSuffix(".json") } == true)
                if desktopRunning || hookWaiting || !self.codexApprovals.isEmpty {
                    await self.refreshCodexApprovals()
                }
                try? await Task.sleep(for: .milliseconds(self.codexApprovals.isEmpty ? 750 : 420))
            }
        }
    }

    private var liveCommandApprovalActivities: [IslandActivity] {
        var sessions = Set<String>()
        let now = Date().timeIntervalSince1970
        let ordered = codexApprovals.sorted { left, right in
            if left.canReviewInNotch != right.canReviewInNotch { return left.canReviewInNotch }
            return (left.createdAt, left.id.uuidString) < (right.createdAt, right.id.uuidString)
        }
        return ordered.filter { request in
            // The live request wins over a cached completion from a different turn.
            return request.expires > now && sessions.insert(request.sessionActivityID).inserted
        }.map { request in
            let id = request.sessionID.uuidString.lowercased()
            let pool = activities + agentHistory
            let existing = pool.first {
                $0.source == request.source && ($0.conversationID ?? $0.sessionID)?.lowercased() == id
            }
            let desktopFallback: IslandActivity? = if existing == nil, request.route == "desktop-panel" {
                pool.first { $0.source == request.source && $0.progress?.islandPhase?.isTerminal == false }
                    ?? pool.first { $0.source == request.source }
            } else {
                nil
            }
            return IslandActivity(id: existing?.id ?? request.sessionActivityID, kind: "agent",
                title: request.sourceName + " · 已请求审批",
                detail: request.cwd.isEmpty ? (existing?.detail ?? desktopFallback?.detail ?? "Codex 桌面会话") : URL(fileURLWithPath: request.cwd).lastPathComponent,
                symbol: "hand.raised.fill", priority: 95, expires: request.expires, source: request.source,
                sessionID: request.source == "codex" && request.route != "desktop-panel" ? id : nil,
                progress: AgentProgress(phase: "waiting_for_approval", observedAt: request.createdAt, children: [],
                    lastTool: request.route == "desktop" ? "Codex 桌面审批" : request.tool,
                    requestID: request.id.uuidString.lowercased()),
                sessionTitle: existing?.sessionTitle ?? desktopFallback?.sessionTitle,
                conversationID: request.route == "desktop-panel" ? nil : id)
        }
    }

    func codexApproval(for item: IslandActivity) -> CodexApprovalRequest? {
        guard item.hasPendingAgentApproval,
              let id = item.progress?.requestID.flatMap(UUID.init(uuidString:)) else { return nil }
        let session = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:))
        return codexApprovals.first { $0.id == id && ($0.sessionID == session || $0.route == "desktop-panel")
            && $0.source == item.source
            && $0.expires > Date().timeIntervalSince1970 }
    }

    func submitCodexApproval(_ choice: CodexApprovalRequest.Choice, request: CodexApprovalRequest) async -> CodexApprovalRequest.Submission {
        let response = await XPCHelperClient.shared.submitCodexApproval(id: request.id, sessionID: request.sessionID, choice: choice.rawValue)
        let status = CodexApprovalRequest.Submission(rawValue: response) ?? .unconfirmed
        if status == .confirmed {
            await refreshCodexApprovals()
        }
        return status
    }

    var proactiveAlerts: [IslandActivity] {
        let approvals = liveCommandApprovalActivities
        let liveIDs = Set(approvals.map(\.id))
        return approvals + activities.filter { !liveIDs.contains($0.id) && (
            $0.kind == "preview" || $0.kind == "calendar" || $0.kind == "agent-quota-reset"
                || $0.kind == "weather-warning" || $0.kind == "clipboard-copy"
                || $0.agentAttentionKey != nil)
        } + completionNotices + [headphoneLidNotice].compactMap { $0 }
    }

    func currentAgentAttention(for key: String) -> IslandActivity? {
        let now = Date().timeIntervalSince1970
        return proactiveAlerts.first { $0.agentAttentionKey == key && $0.expires > now }
    }

    var proactiveAlert: IslandActivity? { proactiveAlerts.first }
    /// iOS 27 splits extra Live Activities into their own small islands. The
    /// notch row keeps whichever activity owns it; up to two others detach to
    /// the right and left so a second agent never has to wait its turn.
    func satelliteActivities(head: IslandActivity? = nil) -> [IslandActivity] {
        // Only one activity ever owns the notch head; everything else is a
        // candidate for its own island. The head claims its whole *agent*, not
        // just its own row: an agent that already shows in the head must not
        // also grow a satellite for one of its other states.
        var taken = Set<String>()
        var claimed = Set<String>()
        if let headActivity = head ?? primary ?? wingActivity {
            taken.insert(headActivity.id)
            claimed.insert(headActivity.groupKey)
            claimed.insert(headActivity.islandIdentity)
        }
        let now = Date().timeIntervalSince1970
        var candidates: [IslandActivity] = []
        for activity in activities where !taken.contains(activity.id) && !activity.isCompletedAgentSession {
            guard ["agent", "music", "headphones"].contains(activity.kind),
                  activity.expires == 0 || activity.expires > now,
                  !claimed.contains(activity.groupKey),
                  !claimed.contains(activity.islandIdentity) else { continue }
            taken.insert(activity.id)
            claimed.insert(activity.islandIdentity)
            candidates.append(activity)
        }
        // A session that just finished still deserves its moment before the
        // pill disappears, the way a Live Activity lingers after completion.
        for notice in completionNotices where !taken.contains(notice.id) && !claimed.contains(notice.groupKey) {
            guard notice.expires > now else { continue }
            taken.insert(notice.id)
            candidates.append(notice)
        }
        let ranked = candidates.sorted { lhs, rhs in
            let lhsKey = (lhs.hasPendingAgentApproval ? 1 : 0, lhs.kind == "agent" ? 1 : 0, lhs.priority, lhs.expires)
            let rhsKey = (rhs.hasPendingAgentApproval ? 1 : 0, rhs.kind == "agent" ? 1 : 0, rhs.priority, rhs.expires)
            if lhsKey.0 != rhsKey.0 { return lhsKey.0 > rhsKey.0 }
            if lhsKey.1 != rhsKey.1 { return lhsKey.1 > rhsKey.1 }
            if lhsKey.2 != rhsKey.2 { return lhsKey.2 > rhsKey.2 }
            return lhsKey.3 > rhsKey.3
        }
        // Fold every further state of the same agent into the island that
        // already exists for it. The winner keeps its own face — approval
        // outranks running, running outranks idle — and the badge counts the
        // states it absorbed.
        var folded: [IslandActivity] = []
        var slots: [String: Int] = [:]
        for activity in ranked {
            let key = activity.groupKey
            if let slot = slots[key] {
                folded[slot].stateCount += 1
                if activity.progress?.islandPhase != nil,
                   folded[slot].progress?.islandPhase == nil {
                    folded[slot].symbol = activity.symbol
                    folded[slot].progress = activity.progress
                }
            } else {
                slots[key] = folded.count
                folded.append(activity)
            }
        }
        return Array(folded.prefix(2))
    }

    var wingActivity: IslandActivity? {
        let now = Date().timeIntervalSince1970
        let recentCompletion = completionNotices.first { $0.expires > now }
        return proactiveAlerts.first { $0.kind != "headphone-lid" && $0.kind != "agent-quota-reset" && $0.kind != "weather-warning" && !$0.isCompletedAgentSession }
            ?? headphoneNotice
            ?? generatingReplyWings.values.max { ($0.progress?.observedAt ?? 0) < ($1.progress?.observedAt ?? 0) }
            ?? runningAgent
            ?? recentCompletion
    }

    private var headphoneNotice: IslandActivity? {
        guard let alert = headphoneAlert, !alert.isBanner,
              var activity = activities.first(where: { $0.kind == "headphones" }) else { return nil }
        activity.id = "headphone-wings:" + alert.id.uuidString
        return activity
    }

    private var headphoneLidNotice: IslandActivity? {
        guard let alert = headphoneAlert, alert.isBanner,
              var activity = activities.first(where: { $0.kind == "headphones" }) else { return nil }
        activity.id = "headphone-lid:" + alert.id.uuidString
        activity.kind = "headphone-lid"
        return activity
    }
    @Published private(set) var currentWeather: IslandActivity?
    @Published private(set) var weatherWarnings: [IslandActivity] = []
    private var weatherWarningExpiry: Task<Void, Never>?
    @Published private(set) var weatherUpdatedAt: Date?
    @Published private(set) var weatherRefreshMessage: String?
    private var requestedWeatherCity: String?

    func beginWeatherRefresh(city: String) {
        if requestedWeatherCity != city {
            currentWeather = nil
            updateWeatherWarnings([])
            weatherUpdatedAt = nil
            requestedWeatherCity = city
        }
        weatherRefreshMessage = "正在更新"
    }

    func endWeatherRefresh(message: String) {
        weatherRefreshMessage = message
    }

    func previewAgentReplyMotion() {
        let prefix = AgentReplyMotionSettings.previewPrefix
        let preview = IslandActivity(id: prefix + UUID().uuidString, kind: "preview",
            title: "AirPods 头动测试", detail: "测试不会发送消息", symbol: "airpodspro",
            priority: 100, expires: Date().timeIntervalSince1970 + 90)
        publish(activities.filter { !$0.id.hasPrefix(prefix) } + [preview])
    }

    func previewCompactAlert(rain: Bool = false) {
        let prefix = rain ? "preview:rain:" : "preview:"
        publish(activities + [IslandActivity(id: prefix + UUID().uuidString, kind: "preview",
            title: rain ? "测试 · 暴雨橙色预警" : "测试提醒",
            detail: rain ? "这是一条模拟预警" : "这是普通灵动岛宽度的弹窗预览",
            symbol: rain ? "cloud.heavyrain" : "bell.badge",
            priority: 91, expires: Date().timeIntervalSince1970 + 45)])
    }

    func retainCalendarAlerts(_ ids: Set<String>) {
        let remaining = activities.filter {
            $0.kind != "calendar" || $0.id.hasPrefix("agenda:preview-") || ids.contains($0.id)
        }
        if remaining.count != activities.count { publish(remaining) }
    }

    func showCalendarAlert(id: String, title: String, date: Date) {
        let alert = IslandActivity(id: "agenda:" + id, kind: "calendar", title: title,
            detail: date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened),
            symbol: "calendar.badge.clock",
            priority: 70, expires: Date().timeIntervalSince1970 + 45)
        publish(activities.filter { $0.id != alert.id } + [alert])
    }

    private func recentlyPresentedWeatherWarnings(now: Double) -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: "seenNotchWeatherWarnings") as? [String: Double] ?? [:])
            .filter { $0.value > now - 24 * 3600 }
    }

    private func recentlyPresentedWeatherHazards(now: Double) -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: "seenNotchWeatherWarningHazards") as? [String: Double] ?? [:])
            .filter { $0.value > now - 6 * 3600 }
    }

    private func weatherHazardKey(_ title: String) -> String {
        title.replacingOccurrences(of: "预警信号", with: "预警")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var weatherWarningPopupsEnabled = true

    func setWeatherWarningPopupsEnabled(_ enabled: Bool) {
        guard weatherWarningPopupsEnabled != enabled else { return }
        weatherWarningPopupsEnabled = enabled
        if !enabled { updateWeatherWarnings(weatherWarnings) }
    }

    func updateWeatherWarnings(_ warnings: [IslandActivity], popupIDs: Set<String> = []) {
        let now = Date().timeIntervalSince1970
        let latest = warnings.filter { $0.expires > now }
        if weatherWarnings != latest {
            weatherWarnings = latest
            weatherWarningExpiry?.cancel()
            if let expiry = latest.map(\.expires).min() {
                weatherWarningExpiry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0.05, expiry - now)))
                    guard !Task.isCancelled, let self else { return }
                    self.updateWeatherWarnings(self.weatherWarnings)
                }
            }
        }
        guard weatherWarningPopupsEnabled else {
            let cleared = activities.filter { $0.kind != "weather-warning" }
            if cleared != activities { publish(cleared) }
            return
        }
        let warningIDs = Set(latest.map(\.id))
        let seen = recentlyPresentedWeatherWarnings(now: now)
        let seenHazards = recentlyPresentedWeatherHazards(now: now)
        let retained = activities.filter {
            $0.kind != "weather-warning" || (
                warningIDs.contains($0.id)
                && seen[weatherReceiptKey($0.id)] == nil
                && seenHazards[weatherHazardKey($0.title)] == nil
            )
        }
        // Cap proactive weather popups to 1 active alert at a time; older/additional alerts remain visible in the Weather badge.
        let hasActiveWeatherPopup = retained.contains { $0.kind == "weather-warning" && $0.expires > now }
        var additions: [IslandActivity] = []
        if !hasActiveWeatherPopup,
           let candidate = latest.first(where: {
               popupIDs.contains($0.id)
               && seen[weatherReceiptKey($0.id)] == nil
               && seenHazards[weatherHazardKey($0.title)] == nil
           }) {
            var queued = candidate
            queued.expires = min(candidate.expires, now + 180)
            additions.append(queued)
        }
        if retained != activities || !additions.isEmpty { publish(retained + additions) }
    }

    private func weatherReceiptKey(_ activityID: String) -> String {
        String(activityID.dropFirst("weather-warning:".count))
    }

    func consumeWeatherPopup(_ activityID: String) -> Bool {
        let now = Date().timeIntervalSince1970
        var seen = recentlyPresentedWeatherWarnings(now: now)
        var seenHazards = recentlyPresentedWeatherHazards(now: now)
        let key = weatherReceiptKey(activityID)
        guard seen[key] == nil, let match = activities.first(where: {
            $0.id == activityID && $0.kind == "weather-warning" && $0.expires > now
        }) else { return false }
        let hazard = weatherHazardKey(match.title)
        seen[key] = now
        if !hazard.isEmpty {
            seenHazards[hazard] = now
        }
        UserDefaults.standard.set(seen, forKey: "seenNotchWeatherWarnings")
        UserDefaults.standard.set(seenHazards, forKey: "seenNotchWeatherWarningHazards")
        publish(activities.filter { $0.id != activityID && ($0.kind != "weather-warning" || weatherHazardKey($0.title) != hazard) })
        return true
    }

    func setWeather(city: String?, summary: String = "", symbol: String = "cloud") {
        guard let city else {
            currentWeather = nil
            updateWeatherWarnings([])
            weatherUpdatedAt = nil
            weatherRefreshMessage = nil
            requestedWeatherCity = nil
            return
        }
        let alert = IslandActivity(id: "weather:" + UUID().uuidString, kind: "weather", title: city,
            detail: summary, symbol: symbol, priority: 30, expires: Date().timeIntervalSince1970 + 20)
        currentWeather = alert
        weatherUpdatedAt = Date()
        weatherRefreshMessage = nil
    }
    var lastViewedAgentID: String?
    var resumableAgentDetailID: String? {
        agentSessions.first {
            $0.id == lastViewedAgentID
                && ["processing", "running_tool", "compacting"].contains($0.progress?.phase ?? "")
        }?.id
    }
    var runningAgent: IslandActivity? {
        activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }
            .max {
                let lhs = $0.progress
                let rhs = $1.progress
                return (lhs?.islandPhase?.attentionPriority ?? 0, lhs?.observedAt ?? 0)
                    < (rhs?.islandPhase?.attentionPriority ?? 0, rhs?.observedAt ?? 0)
            }
    }

    @Published private(set) var autoQuotaProviderID: String?
    private var lastQuotaFingerprints: [String: String] = [:]
    private var lastQuotaChangedAt: [String: Double] = [:]
    private var lastAutoQuotaEvaluatedAt: Double = 0

    var activeQuotaAgentSource: String? {
        let now = Date().timeIntervalSince1970
        return activities.filter { activity in
            activity.kind == "agent" && activity.expires > now
                && ["processing", "running_tool", "compacting"].contains(activity.progress?.phase ?? "")
                && !(activity.source ?? "").isEmpty
        }.max { ($0.progress?.observedAt ?? 0) < ($1.progress?.observedAt ?? 0) }?.source
    }

    /// 每 5 分钟自动切换到最近额度发生变动的 Agent；若尚无变动则回退到当前活跃 Agent
    var effectiveAutoQuotaSource: String? {
        if let autoQuotaProviderID,
           agentUsage.contains(where: { AgentProviderUsage.matchesProviderID($0.id, query: autoQuotaProviderID) }) {
            return autoQuotaProviderID
        }
        return activeQuotaAgentSource
    }

    private func recordQuotaChangesAndRotate(_ providers: [AgentProviderUsage], now: Double) {
        var anyChanged = false
        for p in providers {
            let winSig = p.windows.map { w in
                "\(w.windowMinutes ?? -1):\(w.label ?? ""):\(Int((w.usedPercent * 10).rounded()))"
            }.joined(separator: "|")
            let billSig = p.billing.map { b in
                "\(b.currencyCode):\(Int(((b.balance ?? b.used ?? 0) * 100).rounded()))"
            } ?? ""
            let sig = "\(winSig)#\(billSig)"
            if let old = lastQuotaFingerprints[p.id] {
                if old != sig {
                    lastQuotaFingerprints[p.id] = sig
                    lastQuotaChangedAt[p.id] = now
                    anyChanged = true
                }
            } else {
                lastQuotaFingerprints[p.id] = sig
            }
        }
        let validIDs = Set(providers.map(\.id))
        let elapsed = now - lastAutoQuotaEvaluatedAt
        guard elapsed >= 300 || (autoQuotaProviderID == nil && anyChanged) else { return }
        lastAutoQuotaEvaluatedAt = now
        if let freshest = lastQuotaChangedAt
            .filter({ validIDs.contains($0.key) })
            .max(by: { $0.value < $1.value })?.key {
            if autoQuotaProviderID != freshest {
                autoQuotaProviderID = freshest
            }
        }
    }

    static let retainedAgentSessions = 2
    static let agentSessionLifetime: TimeInterval = 15 * 60
    @Published private var recentDoubaoSessions: [IslandActivity] = []
    @Published private var recentlyEndedSessions: [IslandActivity] = []

    func setRecentDoubaoSessions(_ sessions: [IslandActivity]) {
        let recent = Self.recentAgentHistory(sessions + recentDoubaoSessions, now: Date().timeIntervalSince1970)
        if recent != recentDoubaoSessions { recentDoubaoSessions = recent }
        scheduleExpiry()
    }

    var hasPendingAgentApprovals: Bool {
        proactiveAlerts.contains { $0.hasPendingAgentApproval && $0.expires > Date().timeIntervalSince1970 }
    }

    private static func recentAgentHistory(_ sessions: [IslandActivity], now: Double) -> [IslandActivity] {
        var seen = Set<String>()
        return sessions.sorted(by: newerSession).filter { item in
            let stamp = item.progress?.observedAt ?? 0
            return stamp.isFinite && stamp > 0 && stamp + agentSessionLifetime > now
                && seen.insert(item.id).inserted
        }
    }

    private static func newerSession(_ lhs: IslandActivity, _ rhs: IslandActivity) -> Bool {
        let left = lhs.progress?.observedAt ?? 0
        let right = rhs.progress?.observedAt ?? 0
        if left != right { return left > right }
        if lhs.id != rhs.id { return lhs.id < rhs.id }
        return lhs.isCompletedAgentSession && !rhs.isCompletedAgentSession
    }

    private var agentHistory: [IslandActivity] {
        completedAgentSessions + recentlyEndedSessions + recentDoubaoSessions
    }

    private static func canonicalAgentKey(for item: IslandActivity) -> String? {
        guard let rawConv = (item.conversationID ?? item.sessionID)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawConv.isEmpty else { return nil }
        let rawSrc = (item.source ?? "").lowercased()
        let brand = (rawSrc == "doubao-desktop" || rawSrc == "doubao") ? "doubao" : rawSrc
        return "\(brand)|\(rawConv.lowercased())"
    }

    var agentSessions: [IslandActivity] {
        let now = Date().timeIntervalSince1970
        let approvals = liveCommandApprovalActivities
        var seenIDs = Set<String>()
        var seenConvKeys = Set<String>()
        var current: [IslandActivity] = []
        for item in approvals + activities.filter({
            $0.kind == "agent" && !$0.isCompletedAgentSession && $0.expires > now
        }) {
            if !seenIDs.insert(item.id).inserted { continue }
            if let key = Self.canonicalAgentKey(for: item), !seenConvKeys.insert(key).inserted { continue }
            current.append(item)
        }
        var inactiveCounts: [String: Int] = [:]
        let retained = Self.recentAgentHistory(agentHistory, now: now).filter { item in
            let provider = item.source ?? ""
            guard !seenIDs.contains(item.id) else { return false }
            if let key = Self.canonicalAgentKey(for: item), seenConvKeys.contains(key) { return false }
            guard inactiveCounts[provider, default: 0] < Self.retainedAgentSessions else { return false }
            seenIDs.insert(item.id)
            if let key = Self.canonicalAgentKey(for: item) { seenConvKeys.insert(key) }
            inactiveCounts[provider, default: 0] += 1
            return true
        }
        return (current + retained).sorted { left, right in
            if left.hasPendingAgentApproval != right.hasPendingAgentApproval { return left.hasPendingAgentApproval }
            return Self.newerSession(left, right)
        }
    }

    func agentSession(for id: String) -> IslandActivity? {
        let now = Date().timeIntervalSince1970
        return liveCommandApprovalActivities.first { $0.id == id }
            ?? activities.first { $0.id == id && $0.kind == "agent" && $0.expires > now }
            ?? Self.recentAgentHistory(agentHistory.filter { $0.id == id }, now: now).first
    }

    init(observeSystem: Bool = true, storageURL: URL? = nil) {
        observeDevices = observeSystem
        directory = storageURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UnifiedActivities", isDirectory: true)
        if observeSystem || storageURL != nil {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: directory.appendingPathComponent("completed-agents.json")),
               let saved = try? JSONDecoder().decode([IslandActivity].self, from: data) {
                let now = Date().timeIntervalSince1970
                completedAgentSessions = Self.recentAgentHistory(saved.filter(\.isCompletedAgentSession), now: now)
                recentlyEndedSessions = Self.recentAgentHistory(
                    saved.filter { $0.kind == "agent" && $0.progress?.phase == "idle" }, now: now
                )
                if completedAgentSessions.count + recentlyEndedSessions.count != saved.count {
                    persistRecentAgentHistory()
                }
                scheduleExpiry()
            }
        }
        guard observeSystem else { return }
        nativeBalanceObservation = DeepSeekBalanceStore.shared.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshMergedDeepSeekUsage()
            }
        // Warm artwork metadata once; later audio lookups refresh it.
        BluetoothInfo.warmArtworkCacheOnce()
        agentObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.boringnotch.agent-state"), object: nil, queue: .main
        ) { [weak self] notification in
            guard let text = notification.object as? String, let data = text.data(using: .utf8) else { return }
            Task { @MainActor in self?.receiveAgents(data) }
        }
        codexApprovalObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.boringnotch.codex-approval"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.refreshCodexApprovals() }
        }
        monitorDesktopApprovals()
        if let data = try? Data(contentsOf: directory.appendingPathComponent("agent-usage.json")) { receiveUsage(data) }
        usageObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.boringnotch.agent-usage"), object: nil, queue: .main
        ) { [weak self] notification in
            guard let text = notification.object as? String, let data = text.data(using: .utf8) else { return }
            Task { @MainActor in self?.receiveUsage(data) }
        }
        startAudioMonitoring()
        let monitor = AirPodsLidMonitor()
        monitor.onOpen = { [weak self] packet, name, identity in self?.announceLid(packet, name: name, identity: identity) }
        monitor.onWear = { [weak self] packet, name, identity in self?.announceWearing(packet, name: name, identity: identity) }
        monitor.onUpdate = { [weak self] packet, identity in self?.updateLid(packet, identity: identity) }
        monitor.onStatus = { [weak self] status in self?.lidDetectionStatus = status }
        lidMonitor = monitor
        monitor.setEnabled(lidDetectionEnabled)
    }

    private func publish(_ items: [IslandActivity]) {
        let now = Date().timeIntervalSince1970
        dismissed = dismissed.filter { $0.value > now }
        let visible = items.filter { $0.expires > now && dismissed[$0.id] != $0.expires }.sorted {
            $0.priority == $1.priority ? $0.id < $1.id : $0.priority > $1.priority
        }
        let incomingIDs = Set(visible.filter { $0.kind == "agent" }.map(\.id))
        var ended = recentlyEndedSessions.filter { !incomingIDs.contains($0.id) }
        for item in activities where item.kind == "agent" && !incomingIDs.contains(item.id)
            && item.progress?.islandPhase?.isTerminal == false {
            var recent = item
            recent.progress?.phase = "idle"
            recent.progress?.requestID = nil
            recent.progress?.lastTool = nil
            recent.progress?.children = []
            recent.title = item.title.components(separatedBy: " · ").first ?? "Agent"
            ended.append(recent)
        }
        let recentEnded = Self.recentAgentHistory(ended, now: now)
        let previousCompletions = completedAgentSessions
        let recentCompleted = Self.recentAgentHistory(
            items.filter { $0.isCompletedAgentSession && $0.progress?.isValid == true } + completedAgentSessions,
            now: now
        )
        if recentEnded != recentlyEndedSessions || recentCompleted != completedAgentSessions {
            if recentEnded != recentlyEndedSessions { recentlyEndedSessions = recentEnded }
            if recentCompleted != completedAgentSessions { completedAgentSessions = recentCompleted }
            persistRecentAgentHistory()
        }
        let recentDoubao = Self.recentAgentHistory(recentDoubaoSessions, now: now)
        if recentDoubao != recentDoubaoSessions { recentDoubaoSessions = recentDoubao }
        if activities != visible { activities = visible }
        if !activities.contains(where: { $0.id == selectedActivityID }) { selectedActivityID = nil }
        if !activities.contains(where: { $0.kind == "headphones" }) {
            headphoneAlert = nil
            proximityIdentity = nil
            recentWear = nil
            audioCueID = nil
        }
        scheduleExpiry()
        if let onAgentTurnFinished, recentCompleted != previousCompletions {
            for item in recentCompleted where !previousCompletions.contains(where: {
                $0.id == item.id && $0.progress?.observedAt == item.progress?.observedAt
            }) {
                onAgentTurnFinished(item)
            }
        }
    }

    private func scheduleExpiry() {
        let now = Date().timeIntervalSince1970
        let historyDeadlines = agentHistory.compactMap { $0.progress?.observedAt }
            .map { $0 + Self.agentSessionLifetime }
        let next = (activities.map(\.expires) + historyDeadlines).min()
        guard next != expiryDeadline else { return }
        expiry?.cancel()
        expiryDeadline = next
        guard let next else {
            expiry = nil
            return
        }
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.02, next - now)))
            guard !Task.isCancelled, let self else { return }
            self.expiryDeadline = nil
            self.publish(self.activities)
        }
    }

    /// Only a newer provider sample can confirm a quota reset. A countdown
    /// reaching zero alone does not imply that the service restored usage.
    static func quotaResetAlerts(previous: [AgentProviderUsage], current: [AgentProviderUsage],
                                 now: Double) -> [IslandActivity] {
        current.compactMap { provider in
            guard let old = previous.first(where: { $0.id == provider.id }),
                  provider.updatedAt > old.updatedAt,
                  now - provider.updatedAt < 180 else { return nil }
            let resets = provider.windows.compactMap { window -> (String, Double)? in
                guard (window.windowMinutes != nil || window.label != nil),
                      let before = old.windows.first(where: {
                        $0.windowMinutes == window.windowMinutes && $0.label == window.label
                      }) else { return nil }
                if let reset = before.resetsAt, let next = window.resetsAt,
                   next > reset, reset <= provider.updatedAt, now - reset < 1800 {
                    return (window.cycle, next)
                }
                if before.resetsAt == nil, window.resetsAt == nil,
                   provider.updatedAt - old.updatedAt < 86400,
                   before.usedPercent >= 5, window.usedPercent == 0 {
                    return (window.cycle, provider.updatedAt)
                }
                return nil
            }
            guard !resets.isEmpty else { return nil }
            let cycles = Array(Set(resets.map(\.0))).sorted().joined(separator: " · ")
            let identity = resets.map { "\($0.0):\($0.1)" }.sorted().joined(separator: "|")
            return IslandActivity(id: "quota-reset:" + provider.id + ":" + identity,
                                  kind: "agent-quota-reset", title: provider.name + " 额度已重置",
                                  detail: cycles, symbol: "arrow.clockwise", priority: 80,
                                  expires: now + 75, source: provider.id)
        }
    }

    func reloadAgentUsage() {
        if let data = try? Data(contentsOf: directory.appendingPathComponent("agent-usage.json")) {
            receiveUsage(data)
        }
    }

    private static func mergeDeepSeekUsage(bridge: AgentProviderUsage?, native: AgentProviderUsage?) -> AgentProviderUsage? {
        let local = bridge.flatMap { entry -> AgentProviderUsage? in
            let hasLocal = entry.localTokens30Days != nil || entry.tokens1Day != nil
                || entry.tokensAllTime != nil || !(entry.dailyActivity ?? []).isEmpty
            return hasLocal ? entry : nil
        }
        guard let native, native.isValid else {
            guard let local else { return nil }
            let sanitized = AgentProviderUsage(
                id: "deepseek",
                updatedAt: local.updatedAt,
                windows: [],
                billing: nil,
                localTokens30Days: local.localTokens30Days,
                planName: local.planName,
                creditsRemaining: nil,
                tokens1Day: local.tokens1Day,
                tokensAllTime: local.tokensAllTime,
                cost1DayUSD: local.cost1DayUSD,
                cost30DaysUSD: local.cost30DaysUSD,
                resetCount: nil,
                dailyActivity: local.dailyActivity,
                accountName: local.accountName,
                accountEmail: local.accountEmail,
                accountAvatarURL: local.accountAvatarURL
            )
            return sanitized.isValid ? sanitized : nil
        }
        guard let local else { return native }
        let merged = AgentProviderUsage(
            id: "deepseek",
            updatedAt: max(native.updatedAt, local.updatedAt),
            windows: native.windows,
            billing: native.billing,
            localTokens30Days: local.localTokens30Days ?? native.localTokens30Days,
            planName: native.planName ?? local.planName,
            creditsRemaining: native.creditsRemaining,
            tokens1Day: local.tokens1Day ?? native.tokens1Day,
            tokensAllTime: local.tokensAllTime ?? native.tokensAllTime,
            cost1DayUSD: local.cost1DayUSD ?? native.cost1DayUSD,
            cost30DaysUSD: local.cost30DaysUSD ?? native.cost30DaysUSD,
            resetCount: native.resetCount,
            dailyActivity: local.dailyActivity?.isEmpty == false ? local.dailyActivity : native.dailyActivity,
            accountName: native.accountName ?? local.accountName,
            accountEmail: native.accountEmail ?? local.accountEmail,
            accountAvatarURL: native.accountAvatarURL ?? local.accountAvatarURL
        )
        return merged.isValid ? merged : native
    }

    private func refreshMergedDeepSeekUsage() {
        var safe = agentUsage.filter { $0.id != "deepseek" }
        let native = observeDevices ? DeepSeekBalanceStore.shared.snapshot : nil
        if let merged = Self.mergeDeepSeekUsage(bridge: cachedBridgeDeepSeekUsage, native: native) {
            safe.append(merged)
        }
        commitAgentUsage(safe)
    }

    private func commitAgentUsage(_ providers: [AgentProviderUsage]) {
        var safe = providers
        safe.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let nowTs = Date().timeIntervalSince1970
        recordQuotaChangesAndRotate(safe, now: nowTs)
        guard agentUsage != safe else { return }
        let resets = Self.quotaResetAlerts(previous: agentUsage, current: safe, now: nowTs)
        agentUsage = safe
        if !resets.isEmpty {
            let existing = Set(activities.map(\.id))
            publish(activities + resets.filter { !existing.contains($0.id) })
        }
        if let encoded = try? JSONEncoder().encode(safe) {
            try? encoded.write(to: directory.appendingPathComponent("agent-usage.json"), options: .atomic)
        }
    }

    private func receiveUsage(_ data: Data) {
        guard data.count < 262_144 else { return }
        let decoder = JSONDecoder()
        let incoming: [AgentProviderUsage]
        if let providers = try? decoder.decode([AgentProviderUsage].self, from: data) {
            incoming = providers
        } else if let legacy = try? decoder.decode(AgentUsageSnapshot.self, from: data) {
            incoming = [legacy.provider]
        } else {
            return
        }
        let incomingDeepSeek = incoming.prefix(32).first { $0.id == "deepseek" && $0.isValid }
        cachedBridgeDeepSeekUsage = incomingDeepSeek
        var seen = Set<String>()
        var safe = incoming.prefix(32).filter { $0.isValid && $0.id != "deepseek" && seen.insert($0.id).inserted }
        let native = observeDevices ? DeepSeekBalanceStore.shared.snapshot : nil
        if let merged = Self.mergeDeepSeekUsage(bridge: incomingDeepSeek, native: native) {
            safe.append(merged)
        }
        commitAgentUsage(safe)
    }

    private func receiveAgents(_ data: Data) {
        guard data.count < 131072,
              let incoming = try? JSONDecoder().decode([IslandActivity].self, from: data) else { return }
        bridgeAvailable = true
        // The launch agent's regular heartbeat also recovers a missed change notification.
        if observeDevices { Task { [weak self] in await self?.refreshCodexApprovals() } }
        // Only normalized agent metadata is accepted from the read-only helper.
        let valid = incoming.prefix(16).filter {
            $0.kind == "agent" && $0.title.count <= 80 && $0.detail.count <= 160 &&
            $0.expires.isFinite && $0.expires <= Date().timeIntervalSince1970 + 3600
        }.map { item -> IslandActivity in
            var result = item
            result.priority = min(90, max(10, item.priority))
            result.symbol = "terminal"
            result.sessionTitle = item.sessionTitle.map {
                String($0.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
            }
            if result.progress?.isValid != true { result.progress = nil }
            if item.source != "codex" || item.sessionID.flatMap(UUID.init(uuidString:)) == nil {
                result.sessionID = nil
            }
            if AgentConversationSource.resolved(from: item.source) == nil
                || item.conversationID.flatMap(UUID.init(uuidString:)) == nil {
                result.conversationID = nil
            }
            return result
        }
        let now = Date()
        // Only actually completed turns block delayed hook replays; transiently absent sessions must resume cleanly.
        let completedHistory = Dictionary(uniqueKeysWithValues: Self.recentAgentHistory(
            completedAgentSessions, now: now.timeIntervalSince1970
        ).map { ($0.id, $0) })
        let live = Dictionary(activities.filter { $0.kind == "agent" && $0.expires > now.timeIntervalSince1970 }
            .map { ($0.id, $0) }, uniquingKeysWith: { Self.newerSession($0, $1) ? $0 : $1 })
        let newest = Dictionary(valid.map { ($0.id, $0) },
                                uniquingKeysWith: { Self.newerSession($0, $1) ? $0 : $1 })
        let idleHistory = Dictionary(uniqueKeysWithValues: Self.recentAgentHistory(
            recentlyEndedSessions, now: now.timeIntervalSince1970
        ).map { ($0.id, $0.progress?.observedAt ?? 0) })
        let accepted = newest.values.compactMap { item -> IslandActivity? in
            let stamp = item.progress?.observedAt ?? 0
            if let current = live[item.id], (current.progress?.observedAt ?? 0) > stamp { return current }
            if item.agentAttentionKey != nil, let idleStamp = idleHistory[item.id], stamp <= idleStamp { return nil }
            if let prior = completedHistory[item.id], let priorStamp = prior.progress?.observedAt {
                if stamp < priorStamp || (stamp == priorStamp && !item.isCompletedAgentSession) { return nil }
            }
            return item
        }.sorted(by: Self.newerSession)
        let cached = directory.appendingPathComponent("agents.json")
        if let encoded = try? JSONEncoder().encode(accepted),
           (try? JSONDecoder().decode([IslandActivity].self, from: Data(contentsOf: cached))) != accepted {
            try? encoded.write(to: cached, options: .atomic)
        }
        publish(activities.filter { $0.kind != "agent" } + accepted)
    }

    private func persistRecentAgentHistory() {
        let file = directory.appendingPathComponent("completed-agents.json")
        let recent = (completedAgentSessions + recentlyEndedSessions).sorted(by: Self.newerSession)
        if let data = try? JSONEncoder().encode(recent) { try? data.write(to: file, options: .atomic) }
    }

    /// A newly captured pasteboard item parks briefly in the island without
    /// taking over an approval or a running agent. Clicking it opens history.
    func withdrawClipboardAnnouncement() {
        guard activities.contains(where: { $0.id.hasPrefix("clipboard-new:") }) else { return }
        publish(activities.filter { !$0.id.hasPrefix("clipboard-new:") })
    }

    func announceClipboard(kindLabel: String, detail: String) {
        let alert = IslandActivity(
            id: "clipboard-new:" + UUID().uuidString,
            kind: "clipboard-copy",
            title: kindLabel + "已复制",
            detail: detail,
            symbol: "doc.on.clipboard",
            priority: 42,
            expires: Date().timeIntervalSince1970 + 8
        )
        publish(activities.filter { !$0.id.hasPrefix("clipboard-new:") } + [alert])
    }

    func announceAirDrop(success: Bool) {
        publish(activities.filter { $0.id != "airdrop" } + [IslandActivity(
            id: "airdrop", kind: "airdrop", title: success ? "已发送" : "未送达",
            detail: success ? "AirDrop 已发送" : "AirDrop 未送达",
            symbol: "airdrop", priority: 55, expires: Date().timeIntervalSince1970 + 7
        )])
    }

    func dismiss(_ id: String) {
        if let item = activities.first(where: { $0.id == id }) { dismissed[id] = item.expires }
        publish(activities.filter { $0.id != id })
    }

    private func startAudioMonitoring() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.outputChanged() }
        }
        audioListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        outputChanged(showCue: false)
    }
    private func currentOutput() -> AudioDeviceID {
        var result: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &result)
        return result
    }
    private func outputChanged(showCue: Bool = true) {
        let device = currentOutput()
        guard device != lastOutput else { return }
        lastOutput = device
        guard device != 0 else { audioOutputEnded(); return }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { audioOutputEnded(); return }
        guard [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport) else {
            audioOutputEnded(); return
        }
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let name else { audioOutputEnded(); return }
        let deviceName = name.takeRetainedValue() as String
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        let raw = status == noErr ? uid?.takeRetainedValue() as String? : nil
        let bluetoothAddress = BluetoothInfo.address(fromAudioUID: raw)
        announceHeadphones(name: deviceName, address: bluetoothAddress, showCue: showCue)
    }

    func audioOutputEnded() {
        // Routing away is not proof that a nearby case closed. Clear only the audio cue.
        if let id = audioCueID, headphoneAlert?.id == id { dismiss("headphones") }
        audioCueID = nil
        headphoneLookup?.cancel()
        headphoneLookup = nil
        audioDeviceAddress = nil
        audioDeviceSnapshot = nil
        lastHeadphoneName = ""
        lastHeadphoneNotice = .distantPast
    }

    func announceLid(_ packet: AirPodsProximity, name: String?, identity: UUID? = nil) {
        if let identity, let recentWear, recentWear.identity == identity,
           recentWear.counter == packet.lidCounter, headphoneAlert?.isWearing == true,
           headphoneAlert?.isPreview == false { return }
        recentWear = nil
        let title = String((name?.isEmpty == false ? name! : packet.modelName).prefix(80))
        publish(activities.filter { $0.id != "headphones" } + [IslandActivity(
            id: "headphones", kind: "headphones", title: title, detail: "附近耳机 · 充电盒已打开",
            symbol: "airpodspro", priority: 75, expires: Date().timeIntervalSince1970 + 6)])
        let alert = DeviceAlert(symbol: packet.modelName.contains("Pro") ? "airpodspro" : "airpods",
            name: title, productID: packet.productID, battery: [packet.left, packet.right].compactMap { $0 }.min(),
            leftBattery: packet.left, rightBattery: packet.right, caseBattery: packet.caseLevel,
            leftCharging: packet.leftCharging, rightCharging: packet.rightCharging, caseCharging: packet.caseCharging,
            status: "附近 · 充电盒已打开", approximateBattery: true,
            spin: ProductSpin.url(productID: packet.productID),
            caseSpin: ProductSpin.url(productID: packet.productID, caseArtwork: true))
        headphoneAlert = alert
        proximityIdentity = identity
    }

    func announceWearing(_ packet: AirPodsProximity, name: String?, identity: UUID? = nil, preview: Bool = false) {
        let title = String((name?.isEmpty == false ? name! : packet.modelName).prefix(80))
        publish(activities.filter { $0.id != "headphones" } + [IslandActivity(
            id: "headphones", kind: "headphones", title: title, detail: preview ? "佩戴动画预览 · 模拟数据" : "检测到耳机佩戴",
            symbol: "airpodspro", priority: 75, expires: Date().timeIntervalSince1970 + 5)])
        if !preview, var connected = audioDeviceSnapshot, connected.name == title,
           connected.productID == nil || connected.productID == packet.productID {
            connected.symbol = packet.modelName.contains("Pro") ? "airpodspro" : "airpods"
            connected.productID = packet.productID
            connected.spin = ProductSpin.url(productID: packet.productID) ?? connected.spin
            connected.leftBattery = connected.leftBattery ?? packet.left
            connected.rightBattery = connected.rightBattery ?? packet.right
            connected.caseBattery = connected.caseBattery ?? packet.caseLevel
            if connected.battery == nil {
                connected.battery = [packet.left, packet.right].compactMap { $0 }.min()
                connected.approximateBattery = true
            }
            connected.isWearing = true
            audioDeviceSnapshot = connected
            headphoneAlert = connected
            audioCueID = connected.id
        } else {
            headphoneAlert = DeviceAlert(symbol: packet.modelName.contains("Pro") ? "airpodspro" : "airpods",
                name: title, productID: packet.productID, battery: [packet.left, packet.right].compactMap { $0 }.min(),
                leftBattery: packet.left, rightBattery: packet.right, caseBattery: packet.caseLevel,
                status: preview ? "佩戴动画预览 · 模拟数据" : "检测到耳机佩戴", approximateBattery: true,
                spin: ProductSpin.url(productID: packet.productID), isBanner: false, isWearing: true, isPreview: preview)
        }
        proximityIdentity = identity
        recentWear = preview ? nil : identity.map { ($0, packet.lidCounter) }
    }

    func previewHeadphones(wearing: Bool) {
        let packet = AirPodsProximity(productID: 0x2014, left: 80, right: 80, caseLevel: 60,
                                     lidOpen: !wearing, lidCounter: 0, leftInEar: wearing, rightInEar: wearing)
        if wearing { announceWearing(packet, name: "AirPods Pro · 预览", preview: true) }
        else {
            announceLid(packet, name: "AirPods Pro · 预览")
            headphoneAlert?.isPreview = true
            headphoneAlert?.status = "开盖动画预览 · 模拟数据"
        }
    }

    /// Update the existing card without changing its UUID or extending its lifetime.
    func updateLid(_ packet: AirPodsProximity, identity: UUID) {
        guard proximityIdentity == identity, var alert = headphoneAlert, alert.approximateBattery else { return }
        guard alert.isBanner, !alert.isWearing else { return }
        if packet.lidOpen == false { dismiss("headphones"); return }
        guard packet.lidOpen == true else { return }
        alert.leftBattery = packet.left
        alert.rightBattery = packet.right
        alert.caseBattery = packet.caseLevel
        alert.battery = [packet.left, packet.right].compactMap { $0 }.min()
        alert.leftCharging = packet.leftCharging
        alert.rightCharging = packet.rightCharging
        alert.caseCharging = packet.caseCharging
        if headphoneAlert != alert { headphoneAlert = alert }
    }

    func announceHeadphones(name: String, address: String? = nil, showCue: Bool = true) {
        let title = String(name.prefix(80))
        let sameAddress = BluetoothInfo.normalizedAddress(address) == BluetoothInfo.normalizedAddress(audioDeviceAddress)
        guard title != lastHeadphoneName || !sameAddress || Date().timeIntervalSince(lastHeadphoneNotice) > 10 else { return }
        lastHeadphoneName = title
        lastHeadphoneNotice = Date()
        let cached = BluetoothArtworkCache.shared.match(address: address, name: title)
        let knownSymbol = cached?.productID.flatMap { BluetoothInfo.symbol(forProductID: $0) }
            ?? BluetoothInfo.symbol(named: title)
        let cachedSpin = cached?.spin

        // Convert the matching wear cue in place (including custom-named AirPods whose product ID or name confirms AirPods).
        let isKnownAirPodsDevice = knownSymbol.hasPrefix("airpods")
        let previous: DeviceAlert? = showCue ? headphoneAlert.flatMap {
            guard !$0.isPreview,
                  $0.id != audioDeviceSnapshot?.id || sameAddress,
                  cached?.productID == nil || $0.productID == cached?.productID else { return nil }
            let exactNameMatch = $0.isWearing && $0.name == title
            let renamedAirPodsMatch = ($0.isWearing || $0.isBanner) && $0.isAirPods && isKnownAirPodsDevice
            guard exactNameMatch || renamedAirPodsMatch else { return nil }
            return $0
        } : nil
        var alert = previous ?? DeviceAlert(symbol: knownSymbol, name: title, productID: cached?.productID,
                    awaitingBattery: observeDevices, artworkLoading: observeDevices && cachedSpin == nil,
                    spin: cachedSpin, caseSpin: cached?.productID.flatMap { ProductSpin.url(productID: $0, caseArtwork: true) },
                    isBanner: false)
        alert.name = title
        alert.isBanner = false
        alert.status = "已连接"
        audioDeviceAddress = address
        audioDeviceSnapshot = alert
        audioCueID = nil
        if showCue {
            if previous == nil || previous?.isBanner == true { proximityIdentity = nil }
            publish(activities.filter { $0.id != "headphones" } + [IslandActivity(
                id: "headphones", kind: "headphones", title: title, detail: "已连接 · 正在用于音频输出",
                symbol: alert.symbol, priority: 75, expires: Date().timeIntervalSince1970 + 6)])
            headphoneAlert = alert
            audioCueID = alert.id
        }
        startHeadphoneLookup(retry: true)
    }

    func refreshConnectedAirPods() {
        guard connectedAirPods != nil, headphoneLookup == nil,
              Date().timeIntervalSince(audioLookupStartedAt) >= 12 else { return }
        startHeadphoneLookup(retry: false)
    }

    private func startHeadphoneLookup(retry: Bool) {
        headphoneLookup?.cancel()
        guard observeDevices, let alert = audioDeviceSnapshot else { headphoneLookup = nil; return }
        let address = audioDeviceAddress
        audioLookupStartedAt = Date()
        headphoneLookup = Task { [weak self] in
            for attempt in 0..<(retry ? 2 : 1) {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                guard !Task.isCancelled, let self, self.audioDeviceSnapshot?.id == alert.id else { return }
                let result: (BluetoothInfo.Device?, URL?) = await withCheckedContinuation { continuation in
                    BluetoothInfo.lookup(address: address, name: alert.name) { continuation.resume(returning: ($0, $1)) }
                }
                guard !Task.isCancelled, self.audioDeviceSnapshot?.id == alert.id else { return }
                self.applyHeadphoneLookup(result.0, spin: result.1, cueID: alert.id)
                if self.audioDeviceSnapshot?.battery != nil && self.audioDeviceSnapshot?.spin != nil { break }
            }
            guard !Task.isCancelled, let self, self.finishHeadphoneLookup(cueID: alert.id) else { return }
            self.headphoneLookup = nil
        }
    }

    /// The audio snapshot outlives the cue. A result updates the cue only if it still matches.
    @discardableResult
    func applyHeadphoneLookup(_ device: BluetoothInfo.Device?, spin: URL?, cueID: UUID) -> Bool {
        guard var report = audioDeviceSnapshot, report.id == cueID else { return false }
        if let device {
            if let product = device.productID {
                report.productID = product
                if let corrected = BluetoothInfo.symbol(forProductID: product) { report.symbol = corrected }
                report.caseSpin = ProductSpin.url(productID: product, caseArtwork: true)
            }
            if let value = device.level {
                report.battery = value
                report.approximateBattery = false
            }
            if let value = device.left { report.leftBattery = value }
            if let value = device.right { report.rightBattery = value }
            if let value = device.caseLevel { report.caseBattery = value }
        }
        if let spin { report.spin = spin }
        updateAudioSnapshot(report)
        return true
    }

    @discardableResult
    func finishHeadphoneLookup(cueID: UUID) -> Bool {
        guard var report = audioDeviceSnapshot, report.id == cueID else { return false }
        report.awaitingBattery = false
        report.artworkLoading = false
        updateAudioSnapshot(report)
        return true
    }

    private func updateAudioSnapshot(_ report: DeviceAlert) {
        if audioDeviceSnapshot != report { audioDeviceSnapshot = report }
        if headphoneAlert?.id == report.id, headphoneAlert != report { headphoneAlert = report }
    }

}

private enum AgentActivityFilter: String, CaseIterable, Identifiable {
    case all = "全部", attention = "待处理", running = "运行中"
    var id: String { rawValue }
    func includes(_ activity: IslandActivity) -> Bool {
        guard activity.kind == "agent" else { return false }
        switch self {
        case .all: return true
        case .attention: return activity.priority >= 85
        case .running: return activity.priority < 50
        }
    }
    var emptyMessage: String {
        switch self {
        case .all: return "暂无活动提醒"
        case .attention: return "没有需要处理的提醒"
        case .running: return "暂无正在运行的会话"
        }
    }
}

/// Compact viewport inside Boring Notch’s existing page geometry.
struct NotchWingActivityView: View {
    @ObservedObject private var music = MusicManager.shared
    @ObservedObject private var hub = UnifiedActivities.shared
    let activity: IslandActivity
    let signal: MusicSpectrumSignal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let headphone: DeviceAlert?
    let centerWidth: CGFloat
    let height: CGFloat
    let reveal: CGFloat
    var forcePreviewSpin: Bool = false
    let open: () -> Void
    private var isAgentLike: Bool {
        activity.kind == "agent" || activity.kind == "agent-completion" || activity.isGeneratingAgentReply
    }
    private var action: String {
        if isAgentLike {
            let phase = activity.progress?.islandPhase
            if phase == .finished || activity.isCompletedAgentSession { return "已完成" }
            if phase == .failed { return "执行失败" }
            return ThinkingOrbDesign.resolveForActivity(activity).chineseLabel
        }
        return activity.detail
    }
    private var name: String { activity.title.components(separatedBy: " · ").first ?? "Agent" }
    /// Which agent app this satellite belongs to, used to fetch its icon.
    private var source: String { activity.source ?? name }

    private var liveAgents: [IslandActivity] {
        hub.activities.filter { $0.kind == "agent" && $0.progress?.islandPhase?.isTerminal == false }
    }

    /// 区分多品牌并发（图标叠加）与同品牌多会话（数字下标）
    private var stackedAgentBrands: (primary: NativeIslandAgentBrand, secondary: NativeIslandAgentBrand?, primaryCount: Int) {
        let primaryBrand = NativeIslandAgentBrand(source: source)
        guard isAgentLike else { return (primaryBrand, nil, 1) }
        var orderedBrands: [NativeIslandAgentBrand] = [primaryBrand]
        var counts: [NativeIslandAgentBrand: Int] = [:]
        for item in liveAgents {
            let b = NativeIslandAgentBrand(source: item.source)
            counts[b, default: 0] += 1
            if !orderedBrands.contains(b) {
                orderedBrands.append(b)
            }
        }
        let secondary = orderedBrands.dropFirst().first
        let primaryCount = max(1, counts[primaryBrand] ?? 1)
        return (primaryBrand, secondary, primaryCount)
    }

    @State private var leftHovered = false
    @State private var rightHovered = false

    private static let musicFallbackWeights: [CGFloat] = [0.46, 0.72, 0.92, 0.86, 0.68, 0.44]
    private static let musicBandGroups: [ClosedRange<Int>] = [0...1, 2...4, 5...7, 8...10, 11...13, 14...15]

    var body: some View {
        let isHidden = reveal < 0.05
        let agentStack = stackedAgentBrands
        HStack(spacing: 0) {
            Button(action: open) {
                Group {
                    if activity.kind == "music" {
                        RotatingAlbumDisc(image: music.albumArt, isPlaying: forcePreviewSpin || music.isPlaying, showSpindle: true)
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: [.white.opacity(0.48), .white.opacity(0.10)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 0.75
                                    )
                            )
                            .shadow(color: Color(nsColor: wingAccent).opacity(0.42), radius: 4, y: 1)
                    } else if activity.kind == "clipboard-copy" {
                        HarborIcon(systemName: "clipboard")
                            .foregroundStyle(.white.opacity(0.92))
                    } else if activity.kind == "headphones", let headphone {
                        DeviceArt(alert: headphone, size: 27)
                    } else if isAgentLike {
                        if let secondary = agentStack.secondary {
                            // 多个不同 Agent 同时运行时叠加显示
                            ZStack {
                                AgentHUDDynamicQuotaAvatar(brand: secondary, size: 18, showRing: true)
                                    .offset(x: -5.5, y: 0.5)
                                    .opacity(0.92)
                                AgentHUDDynamicQuotaAvatar(
                                    brand: agentStack.primary,
                                    size: 20,
                                    showRing: true,
                                    subscriptCount: liveAgents.count > 2 ? liveAgents.count : 0
                                )
                                .overlay {
                                    Circle().stroke(.black, lineWidth: 1.4).padding(-0.7)
                                }
                                .offset(x: 5.5, y: 0)
                            }
                            .frame(width: 32, height: 22)
                            .shadow(color: .white.opacity(0.16), radius: 3)
                        } else {
                            AgentHUDDynamicQuotaAvatar(
                                brand: agentStack.primary,
                                size: 21,
                                showRing: true,
                                subscriptCount: agentStack.primaryCount
                            )
                            .shadow(color: .white.opacity(0.18), radius: 3)
                        }
                    } else {
                        ActivityAvatar(activity: activity, size: 20)
                            .shadow(color: .white.opacity(0.18), radius: 3)
                    }
                }
                    .scaleEffect(leftHovered && !reduceMotion ? 1.09 : 1.0)
                    .animation(reduceMotion ? nil : HarborMotion.snappy, value: leftHovered)
                    .accessibilityHidden(true)
                    .frame(width: SystemIslandHoverGeometry.agentWingWidth, height: height)
                    .modifier(NotchWingVisibility(progress: reveal, side: -1))
                    .clipped()
                    .contentShape(Rectangle())
            }
            .onHover { leftHovered = $0 }
            .accessibilityLabel("展开 \(name)")
            .accessibilityIdentifier("agent-island-left-wing")
            Group {
                Color.clear.frame(width: centerWidth, height: height).allowsHitTesting(false)
                Button(action: open) {
                    Group {
                        if activity.kind == "music" {
                            let accent = Color(nsColor: wingAccent)
                            let playing = forcePreviewSpin || music.isPlaying
                            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: reduceMotion || isHidden || !playing)) { context in
                                let bands = signal.lightResponse()
                                let hasLiveAudio = signal.audible
                                let t = context.date.timeIntervalSinceReferenceDate
                                Canvas { context, size in
                                    let count = 6
                                    let barWidth: CGFloat = 2.1
                                    let spacing: CGFloat = 1.6
                                    let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
                                    let startX = (size.width - totalWidth) / 2
                                    let shading = GraphicsContext.Shading.linearGradient(
                                        Gradient(colors: [.white.opacity(0.95), accent]),
                                        startPoint: CGPoint(x: 0, y: 0),
                                        endPoint: CGPoint(x: 0, y: size.height)
                                    )
                                    for i in 0..<count {
                                        let barHeight: CGFloat
                                        if !playing {
                                            barHeight = 3.0
                                        } else if reduceMotion {
                                            barHeight = 3.5 + Self.musicFallbackWeights[i] * 7.0
                                        } else if hasLiveAudio {
                                            let range = Self.musicBandGroups[i]
                                            var peak: Float = 0
                                            for idx in range { peak = max(peak, bands[idx]) }
                                            let curved = pow(CGFloat(min(1, max(0, peak))), 0.78)
                                            barHeight = max(3.2, min(size.height, 3.2 + curved * (size.height - 3.2)))
                                        } else {
                                            // 系统音频捕获不可用或静音过渡时启用自然律动波，避免波动条卡死
                                            let soft = 0.5 + 0.5 * sin(t * (3.8 + Double(i) * 0.55) + Double(i) * 1.1)
                                            barHeight = 3.2 + CGFloat(soft) * (size.height - 5.0) * Self.musicFallbackWeights[i]
                                        }
                                        let rect = CGRect(
                                            x: startX + CGFloat(i) * (barWidth + spacing),
                                            y: (size.height - barHeight) / 2,
                                            width: barWidth,
                                            height: barHeight
                                        )
                                        context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: shading)
                                    }
                                }
                                .frame(width: 22, height: 16)
                                .shadow(color: accent.opacity(0.45), radius: 3)
                            }
                        } else if activity.kind == "clipboard-copy" {
                            HarborIcon(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.white.opacity(0.92))
                        } else if activity.kind == "headphones", let headphone {
                            HeadphoneBatteryRing(level: headphone.battery, size: 18, showsValue: false)
                        } else if activity.isGeneratingAgentReply {
                            ThinkingOrbLiveView(
                                design: .composing,
                                size: .small,
                                diameter: 20,
                                tint: .white,
                                darkBackground: true,
                                isPaused: reduceMotion || isHidden
                            )
                        } else if isAgentLike {
                            let phase = activity.progress?.islandPhase
                            if phase == .finished || activity.isCompletedAgentSession {
                                HarborIcon(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.white.opacity(0.94))
                                    .shadow(color: .white.opacity(0.32), radius: 3)
                            } else if phase == .failed {
                                HarborIcon(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.38))
                                    .shadow(color: Color.red.opacity(0.4), radius: 3)
                            } else {
                                // 全面覆盖 9 种 Agent 思考球动画（含待审批/等待输入的 listening 琥珀态与启动默认 working 态）
                                let orbDesign = ThinkingOrbDesign.resolveForActivity(activity)
                                let needsAttention = activity.hasPendingAgentApproval || phase == .waitingForApproval || phase == .waitingForInput
                                let orbTint: Color = needsAttention
                                    ? Color(red: 1.0, green: 0.68, blue: 0.24)
                                    : .white
                                ThinkingOrbLiveView(
                                    design: orbDesign,
                                    size: .small,
                                    diameter: 20,
                                    tint: orbTint,
                                    darkBackground: true,
                                    isPaused: reduceMotion || isHidden
                                )
                            }
                        } else {
                            HarborIcon(systemName: "chevron.down").foregroundStyle(.white.opacity(0.84))
                        }
                    }
                    .harborFont(11, weight: .semibold)
                    .scaleEffect(rightHovered && !reduceMotion ? 1.09 : 1.0)
                    .animation(reduceMotion ? nil : HarborMotion.snappy, value: rightHovered)
                    .accessibilityHidden(true)
                        .frame(width: SystemIslandHoverGeometry.agentWingWidth, height: height)
                        .modifier(NotchWingVisibility(progress: reveal, side: 1))
                        .clipped()
                        .contentShape(Rectangle())
                }
                .onHover { rightHovered = $0 }
                .accessibilityLabel("\(action)，展开详情")
                .accessibilityIdentifier("agent-island-right-wing")
            }
        }
        .buttonStyle(NotchControlStyle()).foregroundStyle(.white)
        .help("\(name) · \(action)" + (liveAgents.count > 1 ? " · \(liveAgents.count) 个运行中" : ""))
        .accessibilityElement(children: .contain)
    }

    private var wingAccent: NSColor {
        guard let color = music.artworkAccentColor.usingColorSpace(.deviceRGB) else { return .white }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return NSColor(hue: hue, saturation: saturation, brightness: max(0.58, brightness), alpha: 1)
    }
}

/// The detached minimal activity: a plain black circle, the same fill and the
/// same height as the island, with a small glyph inside. No border, no ring, no
/// shadow — anything added here is what makes it stop reading as system UI.
struct NotchSatelliteIsland: View {
    let activity: IslandActivity
    let height: CGFloat
    let side: CGFloat
    let open: () -> Void

    @ObservedObject private var music = MusicManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var name: String { activity.title.components(separatedBy: " · ").first ?? "Agent" }
    private var diameter: CGFloat { SystemIslandHoverGeometry.SplitIsland.diameter(for: height) }

    private var isActiveAgent: Bool {
        activity.kind == "agent" && activity.progress?.islandPhase?.isTerminal != true
    }

    private var needsAttention: Bool {
        activity.hasPendingAgentApproval || activity.progress?.islandPhase == .waitingForApproval || activity.progress?.islandPhase == .waitingForInput
    }

    var body: some View {
        Button(action: open) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.black, Color(white: 0.07)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        Circle().strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(hovered ? 0.38 : 0.22), .clear, .white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    }
                    .overlay {
                        if isActiveAgent {
                            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 30), paused: reduceMotion)) { ctx in
                                let t = ctx.date.timeIntervalSinceReferenceDate
                                let angle = reduceMotion ? 0 : (t.truncatingRemainder(dividingBy: 2.2) / 2.2) * 360.0
                                let pulse = reduceMotion ? 0.75 : (0.45 + 0.45 * (0.5 + 0.5 * sin(t * 4.5)))
                                Circle()
                                    .trim(from: 0, to: needsAttention ? 1.0 : 0.32)
                                    .stroke(
                                        needsAttention
                                            ? Color(red: 1.0, green: 0.68, blue: 0.24).opacity(pulse)
                                            : Color.white.opacity(0.72),
                                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                                    )
                                    .rotationEffect(.degrees(angle))
                                    .padding(1.2)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                emblem
                    .frame(width: diameter - 12, height: diameter - 12)
            }
            .frame(width: diameter, height: diameter)
            .scaleEffect(hovered && !reduceMotion ? 1.07 : 1.0)
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: hovered)
            // One island per agent, never one per state: folded states are
            // counted here instead, the way a Live Activity stacks updates.
            .overlay(alignment: .bottomTrailing) {
                if activity.stateCount > 1 {
                    Text("\(activity.stateCount)")
                        .harborFont(7, weight: .bold)
                        .contentTransition(.numericText())
                        .harborAnimation(HarborMotion.snappy, value: activity.stateCount)
                        .foregroundStyle(.black)
                        .frame(width: 11, height: 11)
                        .background(Color.white, in: Circle())
                        .overlay(Circle().strokeBorder(.black, lineWidth: 1.4))
                        .offset(x: 1, y: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Circle())
        }
        .onHover { hovered = $0 }
        .buttonStyle(NotchControlStyle())
        .foregroundStyle(.white)
        .help("\(name) · \(activity.kind == "agent" ? activity.agentCurrentAction : activity.detail)"
              + (activity.stateCount > 1 ? " · \(activity.stateCount) 个状态" : ""))
        .accessibilityLabel("\(name)，单独展开")
        .accessibilityIdentifier(side < 0 ? "split-island-left" : "split-island-right")
    }

    @ViewBuilder
    private var emblem: some View {
        if activity.kind == "music" {
            RotatingAlbumDisc(image: music.albumArt, isPlaying: music.isPlaying, showSpindle: true)
        } else if activity.kind == "clipboard-copy" {
            HarborIcon(systemName: "clipboard").harborFont(11, weight: .medium)
        } else if activity.kind == "headphones" {
            HarborIcon(systemName: "airpods").harborFont(12, weight: .medium)
        } else if activity.kind == "agent" {
            // A detached agent island is the agent itself, so it wears the
            // agent's app icon the way a Live Activity wears its source icon —
            // no tool glyphs or spinners riding on top of a face.
            ActivityAvatar(activity: activity, size: diameter - 13)
        } else if activity.isGeneratingAgentReply {
            AgentReplyGenerationSparkle()
        } else {
            ActivityAvatar(activity: activity, size: 14)
        }
    }
}

enum AgentSessionListMetrics {
    static let rowHeight: CGFloat = 37
    static let compactCount = 2
    static let expandedCount = 4
    static let headingHeight: CGFloat = 18
    static let listInset: CGFloat = 2
    static let inlinePreviewHeight: CGFloat = 88

    static func height(for rowCount: Int) -> CGFloat {
        headingHeight + listInset * 2 + CGFloat(rowCount) * rowHeight
    }

    static func visibleRows(total: Int, expanded: Bool, previewIndex: Int?, minimum: Int = 0) -> Int {
        let visible = min(total, max(minimum, expanded ? expandedCount : compactCount))
        guard let previewIndex, previewIndex + 1 < total else { return visible }
        // An expanded list can be scrolled, so any hovered row might be at its bottom edge.
        let needsNextRow = expanded || previewIndex == visible - 1
        return needsNextRow ? min(total, visible + 1) : visible
    }
}

/// Reports where a row sits inside the list container. Lifted out of the row
/// expression: inlined, the geometry reader plus the row transition pushed the
/// compiler past its type-check budget.
private struct AgentRowFrameProbe: View {
    let id: String
    let space: String

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: AgentRowFrameKey.self,
                value: [id: proxy.frame(in: .named(space))]
            )
        }
    }
}

private struct AgentRowFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private struct AgentSessionsPage: View {
    @Binding var selectedID: String?
    var viewportHeight: CGFloat
    let listHeightChanged: (CGFloat) -> Void
    @ObservedObject private var hub = UnifiedActivities.shared
    @EnvironmentObject private var vm: BoringViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredSessionID: String?
    @AppStorage("largerPanel") private var largerPanel = false
    @State private var listExpanded = false
    @State private var previewHovered = false
    @State private var revealedApproval: String?
    private var sessions: [IslandActivity] { hub.agentSessions }
    private var newestDoubaoSession: UUID? {
        sessions.first { AgentConversationSource.resolved(from: $0.source) == .doubao && $0.conversationID != nil }?
            .conversationID.flatMap(UUID.init(uuidString:))
    }

    // Agent Notch SessionListMetrics / ClaudeInstancesView (Apache-2.0).
    private let rowHeight = AgentSessionListMetrics.rowHeight
    private let headingHeight = AgentSessionListMetrics.headingHeight
    private let listInset = AgentSessionListMetrics.listInset

    /// Detail comes in from the trailing edge; the list it covered comes back
    /// from the leading one. Kept as properties because inline ternaries of
    /// combined transitions pushed the type checker over its limit.
    private var detailEnterTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }

    private var listReturnTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity)
    }

    var body: some View {
        Group {
            if let selectedID, let selected = hub.agentSession(for: selectedID) {
                detailsPage(selected)
                    // Opening a task used to replace the list on a single
                    // frame, as if the list had been overwritten. Detail comes
                    // in from the side you would swipe toward; the list slides
                    // back the other way when you leave.
                    .transition(detailEnterTransition)
            } else if sessions.isEmpty {
                VStack(spacing: 6) {
                    HarborIcon(systemName: "text.bubble")
                        .harborFont(20, weight: .light).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("任务会在这里出现").harborFont(13.5, weight: .semibold)
                    Text("在已连接的 Agent 中开始一段会话。")
                        .harborFont(11.5).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 88, maxHeight: .infinity)
                .transition(listReturnTransition)
                .overlay(alignment: .topTrailing) {
                    AgentUsageSummary(hub: hub)
                        .padding(.top, 4)
                        .padding(.trailing, 12)
                }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 7) {
                        Text("任务").harborFont(13, weight: .semibold)
                        Text("\(sessions.count)")
                            .harborFont(11, weight: .medium).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .animation(HarborMotion.snappy, value: sessions.count)
                        if sessions.count > visibleRows && !listExpanded {
                            Text("下滑展开")

                                .harborFont(10, weight: .medium)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        AgentUsageSummary(hub: hub)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: headingHeight)
                    rowsScroll
                }
                .contentShape(Rectangle())
                .frame(height: min(viewportHeight, listHeight), alignment: .top)
                .transition(listReturnTransition)
            }
        }
        // Going from "no tasks yet" to a populated list (or back) used to
        // swap groups on a single frame while the island resized around it.
        .animation(reduceMotion ? nil : HarborMotion.settle, value: sessions.isEmpty)
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: selectedID)
        .task(id: selectedID == nil ? listHeight : 0) {
            let extra = extraListHeight
            withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
                vm.agentListPreviewHeightHeld = previewIndex != nil
                listHeightChanged(extra)
            }
        }
        .onDisappear { vm.agentListPreviewHeightHeld = false }
        .task {
            while !Task.isCancelled {
                let result = try? await AgentInteraction.shared.recentDoubaoSessions()
                if let result, !Task.isCancelled { hub.setRecentDoubaoSessions(result) }
                do { try await Task.sleep(for: .seconds(90)) }
                catch { return }
            }
        }
        .task(id: newestDoubaoSession) {
            guard let id = newestDoubaoSession else { return }
            _ = try? await AgentInteraction.shared.doubaoHistory(id)
        }
        // Rows are hovered long before anyone decides to stay on one. Warm the
        // transcripts for the rows that can open a preview as soon as the list
        // settles, so the popover paints on its first frame instead of showing
        // a spinner.
        .task(id: sessions.map(\.id)) {
            await prefetchPreviews()
        }
        .onChange(of: selectedID.flatMap { hub.agentSession(for: $0) } != nil) { _, isAvailable in
            if !isAvailable { selectedID = nil }
        }
        .onChange(of: sessions.map(\.id)) { _, ids in
            if let hoveredSessionID, !ids.contains(hoveredSessionID) { self.hoveredSessionID = nil }
        }
    }

    /// The scrolling rows. Kept separate so the list body stays simple enough
    /// for the type checker now that each row also animates in.
    private var rowsScroll: some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(Array(sessions.enumerated()), id: \.element.id) { index, item in
                    taskRow(item, index: index)
                }
            }
            .padding(.vertical, listInset)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        .background(AgentListExpandOnScroll(enabled: !listExpanded && sessions.count > visibleRows) {
            withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
                listExpanded = true
            }
        })
    }

    /// One row of the task list. Split out of the scroll body so the list
    /// expression stays inside the type checker's budget once each row also
    /// carries an entrance transition.
    private func taskRow(_ item: IslandActivity, index: Int) -> some View {
        AgentNotchTaskRow(
            item: item, name: agentName(item), title: sessionName(item),
            activity: currentAction(item, fallback: fallbackStatus(item)),
            rowHeight: rowHeight, hoveredSessionID: $hoveredSessionID,
            previewHovered: $previewHovered, revealedApproval: $revealedApproval,
            request: hub.codexApproval(for: item)
        ) { open(item.id) }
        .id(item.id)
        .transition(.harborListRow(index: index))
    }

    /// Preloads what a hover would need: disk transcripts for the Claude/Codex
    /// rows plus the newest Doubao transcript. Bounded to the rows that are
    /// actually on screen so a long history does not trigger a read storm.
    private func prefetchPreviews() async {
        let rows = min(max(visibleRows, AgentSessionListMetrics.compactCount), sessions.count)
        guard rows > 0 else { return }
        var disk: [(AgentConversationSource, UUID)] = []
        var warmedDoubao = false
        for item in sessions.prefix(rows) {
            guard let source = AgentConversationSource.resolved(from: item.source),
                  let id = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:)) else { continue }
            if source == .doubao {
                // Doubao goes through the helper, so one warm call covers the
                // row a hover is most likely to land on first.
                guard !warmedDoubao, item.id == sessions.first(where: { AgentConversationSource.resolved(from: $0.source) == .doubao })?.id else { continue }
                warmedDoubao = true
                if AgentInteraction.shared.cachedDoubaoHistory(id) == nil {
                    _ = try? await AgentInteraction.shared.doubaoHistory(id)
                }
            } else {
                disk.append((source, id))
            }
        }
        guard !disk.isEmpty else { return }
        AgentPreviewCache.shared.warmList(disk)
    }

    private var previewIndex: Int? {
        guard selectedID == nil, let id = vm.agentConversationPreviewID else { return nil }
        return sessions.firstIndex(where: { $0.id == id })
    }
    private var visibleRows: Int {
        guard listExpanded else { return min(sessions.count, AgentSessionListMetrics.compactCount) }
        // Keep the shell and its hit region within the visible display and window.
        let screenHeight = getScreenFrame(vm.screenUUID)?.height ?? 900
        let shellLimit = min(vm.requiredWindowHeight - 20, screenHeight - 40)
        let reserved = vm.expandedHeaderSize.height + BoringViewModel.expandedPageTopInset
            + BoringViewModel.expandedBottomInset + AgentSessionListMetrics.headingHeight
            + AgentSessionListMetrics.listInset * 2 + (largerPanel ? 32 : 0)
            + (revealedApproval == nil ? (previewIndex == nil ? 0 : AgentSessionListMetrics.inlinePreviewHeight) : 120)
        let capacity = max(AgentSessionListMetrics.compactCount,
                           Int(max(0, shellLimit - reserved) / rowHeight))
        return min(sessions.count, capacity)
    }

    private var listHeight: CGFloat {
        let reviewing = previewIndex.map { sessions[$0].agentAttentionKey == revealedApproval && revealedApproval != nil } ?? false
        let showingInlinePreview = previewIndex != nil && !reviewing
        return AgentSessionListMetrics.height(for: max(AgentSessionListMetrics.compactCount, visibleRows))
            + (reviewing ? 120 : (showingInlinePreview ? AgentSessionListMetrics.inlinePreviewHeight : 0))
    }

    private var extraListHeight: CGFloat {
        guard selectedID == nil else { return 0 }
        return max(0, listHeight - AgentSessionListMetrics.height(for: AgentSessionListMetrics.compactCount))
    }

    private func open(_ id: String?) {
        selectedID = id
    }

    private func agentName(_ item: IslandActivity) -> String {
        item.title.components(separatedBy: " · ").first ?? "Agent"
    }

    private func projectName(_ item: IslandActivity) -> String {
        item.detail.components(separatedBy: " · ").first ?? ""
    }

    private func sessionName(_ item: IslandActivity) -> String {
        let project = projectName(item)
        return item.sessionTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? (project.isEmpty || project == "本地会话" ? agentName(item) : project)
    }

    private func fallbackStatus(_ item: IslandActivity) -> String {
        item.title.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
    }

    private func detailsPage(_ item: IslandActivity) -> some View {
        Group {
            if let source = AgentConversationSource.resolved(from: item.source),
               let id = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:)) {
                AgentConversationSection(source: source, sessionID: id, updatedAt: item.progress?.observedAt,
                                         viewportHeight: viewportHeight, waitingForApproval: item.hasPendingAgentApproval,
                                         isLiveSession: item.progress?.islandPhase?.isTerminal == false,
                                         liveActionText: item.progress?.islandPhase?.isTerminal == false ? item.agentCurrentAction : nil) {
                    detailHeader(item)
                }
                .id(item.id)
                .padding(.horizontal, 12)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    detailHeader(item)
                    if !item.hasPendingAgentApproval {
                        Text("暂无可读取的对话").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .accessibilityIdentifier("agent-session-detail")
    }

    private func detailHeader(_ item: IslandActivity) -> some View {
        VStack(spacing: 3) {
            Button { open(nil) } label: {
                HStack(spacing: 8) {
                    HarborIcon(systemName: "chevron.left").harborFont(12, weight: .semibold)
                        .foregroundStyle(.secondary).frame(width: 20, height: 20)
                    AgentNotchBadge(activity: item, name: agentName(item))
                    Text(sessionName(item)).notchReadableText().harborFont(13, weight: .semibold).lineLimit(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(NotchControlStyle())
            .accessibilityLabel("返回任务列表")
            .accessibilityIdentifier("agent-back-to-tasks")
            if item.agentAttentionKey != nil { AgentSessionAttention(item: item) }
        }
        .padding(.vertical, 4)
    }

    private func currentAction(_ item: IslandActivity, fallback: String) -> String { item.agentCurrentAction }

}

struct AgentApprovalButtonStyle: ButtonStyle {
    enum Role { case allow, deny, neutral }
    let role: Role
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    init(_ role: Role) { self.role = role }

    private var fill: Color {
        switch role {
        case .allow: Color(red: 0.98, green: 0.75, blue: 0.36)
        case .deny: Color(red: 0.68, green: 0.24, blue: 0.26)
        case .neutral: colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.075)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let textColor: Color = {
            if !isEnabled { return isDark ? Color.white.opacity(0.55) : Color.secondary }
            switch role {
            case .allow: return Color.black.opacity(0.92)
            case .deny: return .white
            case .neutral: return isDark ? .white : Color.primary
            }
        }()
        let borderColor: Color = {
            if role == .neutral {
                return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
            }
            return Color.white.opacity(0.10)
        }()
        HarborPressEnvelope(pressed: configuration.isPressed) {
            configuration.label
                .harborFont(11, weight: .semibold)
                .foregroundStyle(textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    isEnabled ? fill : (isDark ? Color(white: 0.26) : Color.black.opacity(0.10)),
                    in: Capsule()
                )
                .overlay {
                    Capsule().strokeBorder(borderColor, lineWidth: 0.75)
                }
                .harborButtonMotion(pressed: configuration.isPressed, pressedScale: 0.97)
                .contentShape(Capsule())
        }
    }
}

struct AgentCommandApprovalControls: View {
    let item: IslandActivity
    let request: CodexApprovalRequest
    let compact: Bool
    @ObservedObject private var activities = UnifiedActivities.shared
    @State private var sending = false
    @State private var submission: CodexApprovalRequest.Submission?

    private var hasHeadline: Bool {
        !request.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var usesProseFont: Bool {
        request.route == "desktop-panel" || request.reviewSymbol != "terminal"
    }

    private var allowLabel: String {
        if request.route == "desktop-panel" { return "允许一次" }
        return request.tool == "本轮权限" ? "仅允许本轮" : "仅允许这次"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 6) {
            if !compact {
                HStack(spacing: 6) {
                    HarborLabel(request.reviewTitle, systemImage: request.reviewSymbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .fixedSize()
                    Spacer(minLength: 2)
                    if !request.cwd.isEmpty {
                        Text(verbatim: request.cwd).notchReadableText()
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(request.cwd)
                    }
                }
            }

            VStack(alignment: .leading, spacing: hasHeadline ? 4 : 0) {
                if hasHeadline {
                    Text(verbatim: request.reason)
                        .notchReadableText()
                        .harborFont(12.5, weight: .semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !compact, !request.cwd.isEmpty {
                    EmptyView()
                } else if compact, !request.cwd.isEmpty {
                    Text(verbatim: request.cwd)
                        .notchReadableText()
                        .harborFont(10.5, design: .monospaced)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if compact {
                    Text(verbatim: request.command ?? "")
                        .notchReadableText()
                        .font(usesProseFont
                              ? .system(size: 11.5, weight: .regular)
                              : .system(size: 11, design: .monospaced))
                        .foregroundStyle(hasHeadline ? .secondary : .primary)
                        .lineSpacing(2)
                        .lineLimit(hasHeadline ? 2 : 3)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, minHeight: hasHeadline ? 32 : 44, alignment: .topLeading)
                } else {
                    ScrollView(.vertical) {
                        Text(verbatim: request.command ?? "")
                            .notchReadableText()
                            .font(usesProseFont
                                  ? .system(size: 11.5, weight: .regular)
                                  : .system(size: 11, design: .monospaced))
                            .foregroundStyle(hasHeadline ? .secondary : .primary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: hasHeadline ? 44 : 56)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
            }

            VStack(alignment: .leading, spacing: 4) {
                if sending {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("正在同步审批…")
                            .notchReadableText()
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if let submission {
                    HStack(spacing: 4) {
                        HarborIcon(systemName: submission == .confirmed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .harborFont(10.5, weight: .semibold)
                            .foregroundStyle(submission == .confirmed ? Color.green : Color.orange)
                        Text(submission == .confirmed ? "已完成审批"
                             : submission == .notSent ? "未送达，可重试或切回窗口" : "请核对原窗口状态")
                            .notchReadableText()
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(submission == .confirmed ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 5) {
                    Spacer(minLength: 0)

                    if request.route == "desktop-panel", submission == .notSent || submission == .unconfirmed {
                        Button("切回窗口") { AgentApplicationIcons.open(activity: item) }
                            .buttonStyle(AgentApprovalButtonStyle(.neutral))
                    }
                    if request.route == nil && decisionEnabled {
                        Button("交回终端") { send(.native) }
                            .buttonStyle(AgentApprovalButtonStyle(.neutral))
                            .accessibilityIdentifier("agent-approval-native")
                    }
                    if decisionEnabled {
                        Button(request.denialCancelsTurn == true ? "拒绝并取消" : "拒绝") { send(.deny) }
                            .buttonStyle(AgentApprovalButtonStyle(.deny))
                            .accessibilityIdentifier("agent-codex-deny")
                        Button(allowLabel) { send(.allow) }
                            .buttonStyle(AgentApprovalButtonStyle(.allow))
                            .accessibilityIdentifier("agent-codex-allow-once")
                    }
                }
                .frame(height: 25)
            }
            .disabled(sending)
        }
        .accessibilityIdentifier("agent-approval-controls")
    }

    private var decisionEnabled: Bool { submission == nil || submission == .notSent || submission == .unconfirmed }

    private func send(_ choice: CodexApprovalRequest.Choice) {
        guard !sending, decisionEnabled, request.canReviewInNotch else { return }
        guard activities.codexApproval(for: item)?.id == request.id else {
            submission = .notSent
            return
        }
        sending = true
        submission = nil
        Task { @MainActor in
            submission = await activities.submitCodexApproval(choice, request: request)
            sending = false
        }
    }
}

private struct AgentSessionAttention: View {
    let item: IslandActivity
    var openDetails: (() -> Void)? = nil
    @ObservedObject private var activities = UnifiedActivities.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showCommand = true

    private var needsApproval: Bool { item.progress?.islandPhase == .waitingForApproval }

    var body: some View {
        let request = activities.codexApproval(for: item)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                HarborLabel(needsApproval ? "需要审批" : "等待你的回复",
                      systemImage: needsApproval ? "hand.raised.fill" : "questionmark.bubble.fill")
                    .harborFont(11, weight: .semibold)
                    .foregroundStyle(.orange)
                if needsApproval, let tool = item.progress?.lastTool {
                    Text(tool).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let request, request.canReviewInNotch {
                    Button(openDetails == nil && showCommand ? "收起详情" : "查看并审批") {
                        if let openDetails { openDetails() }
                        else { withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) { showCommand.toggle() } }
                    }
                    .buttonStyle(AgentNotchTaskButtonStyle())
                    .accessibilityIdentifier("agent-codex-review")
                } else if request?.route == "desktop" {
                    Text("仅收到通知").font(.caption).foregroundStyle(.secondary)
                } else if item.needsDoubaoApproval || (needsApproval && item.source == "gemini") {
                    Text(item.needsDoubaoApproval ? "请在豆包原终端确认" : "请在 Gemini 原终端确认")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if needsApproval && item.source?.hasPrefix("mcp-") == true {
                    Text("请在原会话审批")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        if let request, request.route != "desktop" {
                            Task { @MainActor in
                                _ = await activities.submitCodexApproval(.native, request: request)
                                AgentApplicationIcons.open(activity: item)
                            }
                        } else {
                            AgentApplicationIcons.open(activity: item)
                        }
                    } label: {
                        HarborLabel(request?.route == "desktop" ? "在 Codex 审批" : needsApproval ? "前往审批" : "打开原会话", systemImage: "arrow.up.right")
                            .harborFont(11, weight: .semibold)
                    }
                    .buttonStyle(AgentApprovalButtonStyle(.neutral))
                }
            }
            .frame(height: 25)
            if openDetails == nil, showCommand, let request, request.canReviewInNotch {
                if !request.reason.isEmpty {
                    Text(request.reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                AgentCommandApprovalControls(item: item, request: request, compact: false).id(request.id)
            }
        }
        .onChange(of: request?.id) { showCommand = true }
    }
}

private struct AgentListExpandOnScroll: NSViewRepresentable {
    let enabled: Bool
    let expand: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) {
        view.enabled = enabled
        view.expand = expand
    }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var enabled = false
        var expand: (() -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.enabled, event.momentumPhase.isEmpty,
                      NotchScrollHitRegion.contains(eventWindow: event.window,
                                                    locationInWindow: event.locationInWindow, in: self),
                      event.scrollingDeltaY < -0.5,
                      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return event }
                self.enabled = false
                self.expand?()
                return nil
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Hover previews reopen every time the pointer crosses a row. Keeping the last
/// four messages for a short window makes a re-hover instant and avoids
/// re-reading (and re-parsing) the agent log each time.
final class AgentPreviewCache {
    static let shared = AgentPreviewCache()

    struct Snapshot {
        var messages: [AgentConversationMessage]
        var file: URL?
        var at: Date
    }

    private let lock = NSLock()
    private var snapshots: [String: Snapshot] = [:]
    private var warming: Set<String> = []

    func key(_ source: AgentConversationSource, _ id: UUID) -> String {
        "\(source.rawValue):\(id.uuidString)"
    }

    func snapshot(for key: String) -> Snapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshots[key]
    }

    func store(_ snapshot: Snapshot, for key: String) {
        lock.lock(); snapshots[key] = snapshot; lock.unlock()
    }

    /// Fired while the pointer is still on a row so the popover opens populated.
    func warm(_ source: AgentConversationSource, _ id: UUID, maxAge: TimeInterval = 25) {
        let key = key(source, id)
        if let snapshot = snapshot(for: key), Date().timeIntervalSince(snapshot.at) < maxAge { return }
        Task.detached(priority: .utility) { [weak self] in self?.readNow(source, id, maxAge: maxAge) }
    }

    /// Warms the rows the list is about to show, before the pointer lands on
    /// any of them. Serialised with a short spacing on purpose: transcript
    /// reads touch the disk, and firing them all at once stalls the panel while
    /// its own open animation is running.
    func warmList(_ targets: [(AgentConversationSource, UUID)], limit: Int = 4) {
        let picked = Array(targets.prefix(limit))
        guard !picked.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for (source, id) in picked {
                if Task.isCancelled { return }
                self?.readNow(source, id, maxAge: 25)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// Synchronous read used by both the hover warm and the list prefetch so a
    /// key is never read twice at the same time.
    private func readNow(_ source: AgentConversationSource, _ id: UUID, maxAge: TimeInterval) {
        let key = key(source, id)
        if let snapshot = snapshot(for: key), Date().timeIntervalSince(snapshot.at) < maxAge { return }
        lock.lock()
        if warming.contains(key) { lock.unlock(); return }
        warming.insert(key)
        lock.unlock()
        let bookmark = UserDefaults.standard.data(forKey: "agentConversationRoot.\(source.rawValue)")
        let result = try? AgentConversationHistory.read(bookmark: bookmark, source: source, id: id,
                                                        before: nil, knownFile: nil)
        if let result {
            store(.init(messages: Array(result.page.messages.suffix(4)),
                        file: result.file, at: Date()), for: key)
        }
        finishWarming(key)
    }

    private func finishWarming(_ key: String) {
        lock.lock(); warming.remove(key); lock.unlock()
    }
}

/// Inline non-scrollable conversation snippet expanded directly inside a task row.
/// Clicking it (or the row) navigates into the full scrollable transcript.
private struct AgentInlineConversationPreview: View {
    let item: IslandActivity
    let name: String
    let openDetails: () -> Void
    @State private var previewBusy = false
    @State private var recentMessages: [AgentConversationMessage] = []
    @State private var historyFile: URL?

    private var previewTarget: (AgentConversationSource, UUID)? {
        guard let source = AgentConversationSource.resolved(from: item.source),
              let id = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:)) else { return nil }
        return (source, id)
    }

    private var displayedMessages: [AgentConversationMessage] {
        Array(recentMessages.suffix(2))
    }

    var body: some View {
        Button(action: openDetails) {
            VStack(alignment: .leading, spacing: 4) {
                if displayedMessages.isEmpty {
                    HStack(spacing: 6) {
                        if previewBusy {
                            ProgressView().controlSize(.mini)
                            Text("正在读取对话摘要…")
                                .harborFont(11)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("暂无可读取的对话")
                                .harborFont(11)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                    }
                } else {
                    ForEach(displayedMessages) { message in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(message.role == "user" ? "你" : name)
                                .harborFont(10, weight: .semibold)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Text(compactSnippet(message.text))
                                .notchReadableText()
                                .harborFont(11)
                                .foregroundStyle(.primary.opacity(0.88))
                                .lineLimit(displayedMessages.count == 1 ? 2 : 1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Text("点击查看完整对话")
                        .harborFont(9.5, weight: .medium)
                        .foregroundStyle(.tertiary)
                    HarborIcon(systemName: "chevron.right")
                        .harborFont(8, weight: .semibold)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: AgentSessionListMetrics.inlinePreviewHeight - 8, maxHeight: AgentSessionListMetrics.inlinePreviewHeight - 8, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.primary.opacity(0.10), lineWidth: 0.6)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .accessibilityIdentifier("agent-conversation-inline-preview")
        .task(id: item.id) {
            guard let (source, id) = previewTarget else { return }
            let key = AgentPreviewCache.shared.key(source, id)
            var painted = false
            if let snapshot = AgentPreviewCache.shared.snapshot(for: key) {
                recentMessages = snapshot.messages
                historyFile = snapshot.file
                painted = true
                if Date().timeIntervalSince(snapshot.at) < 30 {
                    previewBusy = false
                    return
                }
            }
            if source == .doubao, let cached = AgentInteraction.shared.cachedDoubaoHistory(id) {
                recentMessages = Array(cached.messages.suffix(4))
                painted = true
            }
            previewBusy = !painted

            if source == .doubao {
                let result = try? await AgentInteraction.shared.doubaoHistory(id)
                guard !Task.isCancelled else { return }
                if let result {
                    recentMessages = Array(result.messages.suffix(4))
                    AgentPreviewCache.shared.store(.init(messages: recentMessages, file: nil, at: Date()), for: key)
                }
                previewBusy = false
                return
            }

            let bookmark = UserDefaults.standard.data(forKey: "agentConversationRoot.\(source.rawValue)")
            let knownFile = historyFile
            let task = Task.detached(priority: .utility) {
                try? AgentConversationHistory.read(bookmark: bookmark, source: source, id: id, before: nil, knownFile: knownFile)
            }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled else { return }
            historyFile = result?.file
            recentMessages = Array(result?.page.messages.suffix(4) ?? [])
            if let result {
                AgentPreviewCache.shared.store(.init(messages: recentMessages, file: result.file, at: Date()), for: key)
            }
            previewBusy = false
        }
    }

    private func compactSnippet(_ raw: String) -> String {
        raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
            .joined(separator: " ")
    }
}

/// InstanceRow and TaskRowButtonStyle from Agent Notch, adapted to IslandActivity.
private struct AgentNotchTaskRow: View {
    let item: IslandActivity
    let name: String
    let title: String
    let activity: String
    let rowHeight: CGFloat
    @Binding var hoveredSessionID: String?
    @Binding var previewHovered: Bool
    @Binding var revealedApproval: String?
    let request: CodexApprovalRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let openDetails: () -> Void
    @EnvironmentObject private var vm: BoringViewModel
    @State private var isHovered = false
    private var previewOpen: Bool { vm.agentConversationPreviewID == item.id }
    private var shouldClosePreview: Bool {
        previewOpen && !reviewing && !isHovered && !previewHovered && hoveredSessionID == nil
    }

    private var phase: String { item.progress?.phase ?? "" }
    private var working: Bool { ["processing", "running_tool", "compacting"].contains(phase) }
    private var waiting: Bool { ["waiting_for_input", "waiting_for_approval"].contains(phase) }
    private var accent: Color { item.source == "claude" ? Color(red: 0.85, green: 0.47, blue: 0.34) : .primary }
    private var status: String {
        switch phase {
        case "processing", "running_tool": ThinkingOrbDesign.resolveForActivity(item).chineseLabel
        case "compacting": "编织整理"
        case "waiting_for_approval": "待审批"
        case "waiting_for_input": "等待输入"
        case "finished": "已完成"
        case "failed": "失败"
        case "idle": "最近会话"
        default: "空闲"
        }
    }
    private var statusSymbol: String {
        switch phase {
        case "waiting_for_approval": "hand.raised"
        case "waiting_for_input": "bubble.left"
        case "finished": "checkmark.circle"
        case "failed": "exclamationmark.circle"
        default: "circle.dotted"
        }
    }
    private var statusColor: Color {
        item.hasPendingAgentApproval ? .red : waiting ? .orange : phase == "finished" ? .green : phase == "failed" ? .red : .secondary
    }

    private var reviewing: Bool {
        item.agentAttentionKey != nil && revealedApproval == item.agentAttentionKey && previewOpen
    }

    private func reveal(_ open: Bool) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.23)) {
            revealedApproval = open ? item.agentAttentionKey : nil
            vm.agentConversationPreviewID = open ? item.id : nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if item.hasPendingAgentApproval {
                rowButton
                    .notchPageSwipe(isEnabled: { true }, acceptsPoint: { $1.contains($0) }) { step in
                        reveal(step > 0)
                        return true
                    }
                    .reservesHorizontalNotchScrolling()
                    .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { value in
                        let delta = value.translation
                        if abs(delta.width) >= 36 && abs(delta.width) > 1.6 * abs(delta.height) {
                            reveal(delta.width < 0)
                        }
                    })
                    .accessibilityAction(named: "查看审批") { reveal(true) }
            } else {
                rowButton
            }
            if reviewing {
                Group {
                    if let request, request.canReviewInNotch {
                        AgentCommandApprovalControls(item: item, request: request, compact: true)
                            .id(request.id)
                    } else {
                        Text("已收到审批通知，正在等待原会话提供可操作的请求。")
                            .font(.caption)
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 120)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            } else if previewOpen {
                AgentInlineConversationPreview(item: item, name: name) {
                    closePreview()
                    openDetails()
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            shape
                .fill(
                    LinearGradient(
                        colors: previewOpen && !reviewing
                            ? [.white.opacity(0.11), .white.opacity(0.04)]
                            : isHovered
                                ? [.white.opacity(0.09), .white.opacity(0.03)]
                                : [.clear, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay {
                    if isHovered || (previewOpen && !reviewing) {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.22), .white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.65
                        )
                    }
                }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(.primary.opacity(0.12)).frame(height: 0.5)
                .padding(.horizontal, 12).allowsHitTesting(false)
        }
        .clipped()
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                hoveredSessionID = item.id
                warmPreview()
            } else if hoveredSessionID == item.id { hoveredSessionID = nil }
        }
        .task(id: isHovered) {
            guard isHovered, !reviewing else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, isHovered, hoveredSessionID == item.id else { return }
            withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                revealedApproval = nil
                vm.agentConversationPreviewID = item.id
            }
        }
        .onChange(of: item.agentAttentionKey) { old, _ in
            if old != nil && revealedApproval == old { reveal(false) }
        }
        .task(id: shouldClosePreview) {
            guard shouldClosePreview else { return }
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, shouldClosePreview else { return }
            closePreview()
        }
        .onChange(of: previewOpen) { _, open in
            if !open {
                previewHovered = false
                if revealedApproval == item.agentAttentionKey { revealedApproval = nil }
            }
        }
        .onDisappear {
            if hoveredSessionID == item.id { hoveredSessionID = nil }
            closePreview()
        }
        .accessibilityElement(children: .contain)
    }

    private var rowButton: some View {
        Button {
            closePreview()
            openDetails()
        } label: {
            HStack(alignment: .center, spacing: 9) {
                ActivityAvatar(activity: item, size: 18).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).notchReadableText().harborFont(13, weight: .semibold).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !waiting && !item.isCompletedAgentSession {
                        Text(activity).notchReadableText().harborFont(12).foregroundStyle(.secondary).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                statusLabel.fixedSize()
                if item.hasPendingAgentApproval, let request, request.canReviewInNotch {
                    Button(reviewing ? "收起" : "审批") {
                        reveal(!reviewing)
                    }
                    .buttonStyle(AgentApprovalButtonStyle(.allow))
                    .accessibilityIdentifier("agent-row-quick-approve")
                }
                HarborIcon(systemName: "chevron.right").harborFont(8, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .accessibilityLabel("\(name)：\(title)")
        .accessibilityValue("\(status)，\(activity)")
        .accessibilityIdentifier("agent-session-summary")
    }

    /// Reads the transcript while the pointer is still deciding to stay, so the
    /// inline snippet opens with content instead of a spinner.
    private func warmPreview() {
        guard let source = AgentConversationSource.resolved(from: item.source),
              let id = (item.conversationID ?? item.sessionID).flatMap(UUID.init(uuidString:)),
              source != .doubao else { return }
        AgentPreviewCache.shared.warm(source, id)
    }

    private func closePreview() {
        guard previewOpen else { return }
        withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
            vm.agentConversationPreviewID = nil
        }
    }

    private var statusLabel: some View {
        HStack(spacing: 5) {
            if working || waiting {
                AgentNotchProcessingSpinner(
                    color: waiting ? statusColor : accent,
                    design: ThinkingOrbDesign.resolveForActivity(item)
                )
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
            } else {
                HarborIcon(systemName: statusSymbol).harborFont(10, weight: .semibold)
                    .accessibilityHidden(true)
            }
            Text(status).harborFont(11, weight: .medium)
        }
        .foregroundStyle(statusColor)
        .accessibilityElement(children: .combine)
    }
}

/// AgentBadge's original sizing, tint and capsule treatment.
private struct AgentNotchBadge: View {
    let activity: IslandActivity
    let name: String

    private var accent: Color {
        activity.source == "claude" ? Color(red: 0.85, green: 0.47, blue: 0.34) : .primary
    }

    var body: some View {
        HStack(spacing: 3) {
            if let icon = activity.source.flatMap({ AgentApplicationIcons.icon(for: $0) }) {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 9, height: 9).harborIconMotion()
            } else {
                HarborIcon(systemName: "terminal").harborFont(8, weight: .bold)
            }
            Text(name).harborFont(9, weight: .semibold)
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(accent.opacity(0.14), in: Capsule())
        .overlay { Capsule().strokeBorder(accent.opacity(0.28), lineWidth: 0.5) }
        .accessibilityLabel("\(name) 会话")
    }
}

private struct AgentNotchTaskButtonStyle: ButtonStyle {
    @State private var isHovered = false
    func makeBody(configuration: Configuration) -> some View {
        HarborPressEnvelope(pressed: configuration.isPressed) {
            configuration.label
                .harborFont(11, weight: .medium)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(.primary.opacity(configuration.isPressed ? 0.22 : (isHovered ? 0.17 : 0.09)))
                }
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .harborButtonMotion(pressed: configuration.isPressed)
                .onHover { isHovered = $0 }
        }
    }
}

// Agent Notch ProcessingSpinner's symbol and timing sequence.
private struct AgentReplyGenerationSparkle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 30), paused: reduceMotion)) { context in
            let pulse = reduceMotion ? 1.0 : (sin(context.date.timeIntervalSinceReferenceDate * 5) + 1) / 2
            HarborIcon(systemName: "sparkles")
                .foregroundStyle(.white.opacity(0.65 + 0.35 * pulse))
                .scaleEffect(0.91 + 0.14 * pulse)
        }
    }
}

private struct AgentNotchProcessingSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    let color: Color
    var design: ThinkingOrbDesign = .working
    var size: CGFloat = 14

    var body: some View {
        ThinkingOrbLiveView(
            design: design,
            size: .small,
            diameter: size,
            tint: color,
            // 浅色玻璃面板上反相，否则近处粒子仍是纯白、几乎融进背景
            darkBackground: scheme == .dark,
            isPaused: reduceMotion
        )
    }
}

/// A nonactivating notch panel only becomes key after a click in this field.
private struct AgentReplyField: NSViewRepresentable {
    @Binding var text: String
    var canSubmit: Bool
    var placeholder = "回复当前会话…"
    var submit: () -> Void
    var submitSuggestion: (() -> Void)?
    var compositionChanged: (Bool) -> Void
    var voiceFocus: UUID?
    var voiceReady: () -> Void


    final class Input: NSTextField {
        weak var editingPanel: BoringNotchSkyLightWindow?

        var pendingVoiceFocus: UUID?
        var deliveredVoiceFocus: UUID?
        var voiceReady: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleVoiceFocus()
        }

        func scheduleVoiceFocus() {
            guard let id = pendingVoiceFocus, deliveredVoiceFocus != id, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingVoiceFocus == id, self.deliveredVoiceFocus != id,
                      let panel = self.window as? BoringNotchSkyLightWindow,
                      panel.beginAgentReplyEditing(self) else { return }
                self.deliveredVoiceFocus = id
                self.editingPanel = panel
                if let editor = self.currentEditor() as? NSTextView, !editor.hasMarkedText() {
                    editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                }
                self.voiceReady?()
            }
        }

        override var needsPanelToBecomeKey: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if let panel = window as? BoringNotchSkyLightWindow {
                guard panel.beginAgentReplyEditing(self) else { return }
                editingPanel = panel
            }
            super.mouseDown(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: AgentReplyField
        init(_ field: AgentReplyField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            guard let input = notification.object as? NSTextField else { return }
            let editor = input.currentEditor() as? NSTextView
            let marked = editor?.hasMarkedText() == true
            field.compositionChanged(marked)
            if !marked { field.text = editor?.string ?? input.stringValue }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let input = notification.object as? Input else { return }
            field.compositionChanged(false)
            let panel = input.window as? BoringNotchSkyLightWindow
            Task { @MainActor [weak input, weak panel] in
                if let input, input.currentEditor() == nil { panel?.endAgentReplyEditing(input) }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard let input = control as? Input, !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.insertTab(_:)), textView.string.isEmpty,
               field.canSubmit, let submitSuggestion = field.submitSuggestion {
                if NSApp.currentEvent?.isARepeat != true { submitSuggestion() }
                return true
            }
            if command == #selector(NSResponder.insertNewline(_:)) {
                if field.canSubmit {
                    field.text = textView.string
                    field.submit()
                }
                return true
            }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                (input.window as? BoringNotchSkyLightWindow)?.endAgentReplyEditing(input)
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Input {
        let input = Input()
        input.delegate = context.coordinator
        input.appearance = NSAppearance(named: .darkAqua)
        input.font = .systemFont(ofSize: 11)
        input.setAccessibilityLabel("回复当前会话")
        input.isBordered = false
        input.isBezeled = false
        input.focusRingType = .none
        input.drawsBackground = false
        input.usesSingleLineMode = true
        input.placeholderString = placeholder
        input.setAccessibilityIdentifier("agent-reply-input")
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return input
    }

    func updateNSView(_ input: Input, context: Context) {
        context.coordinator.field = self
        input.placeholderString = placeholder
        input.pendingVoiceFocus = voiceFocus
        input.voiceReady = voiceReady
        input.scheduleVoiceFocus()
        if let editor = input.currentEditor() as? NSTextView {
            guard !editor.hasMarkedText(), editor.string != text else { return }
            let selection = editor.selectedRange()
            editor.string = text
            let end = (text as NSString).length
            let location = min(selection.location, end)
            editor.setSelectedRange(NSRange(location: location, length: min(selection.length, end - location)))
        } else if input.stringValue != text {
            input.stringValue = text
        }
    }

    static func dismantleNSView(_ input: Input, coordinator: Coordinator) {
        let panel = input.editingPanel ?? input.window as? BoringNotchSkyLightWindow
        Task { @MainActor [weak panel] in panel?.endAgentReplyEditing(input) }
    }
}

@MainActor
private struct AgentConversationSection<Header: View>: View {
    let source: AgentConversationSource
    let sessionID: UUID
    let updatedAt: Double?
    @ObservedObject private var interaction = AgentInteraction.shared
    @AppStorage("agentConversationRoot.codex") private var codexRoot: Data?
    @AppStorage("agentConversationRoot.gemini") private var geminiRoot: Data?
    @AppStorage("agentConversationRoot.antigravity") private var antigravityRoot: Data?
    @AppStorage("agentConversationRoot.claude") private var claudeRoot: Data?
    @State private var messages: [AgentConversationMessage] = []
    @State private var cursor: UInt64?
    @State private var isLoading = true
    @State private var showingOlder = false
    @State private var message: String?
    @State private var fileHint: URL?
    @State private var activeRequest = UUID()
    @State private var hasMoreBelow = false
    @State private var lastLoadedDelivery: Date?

    private var bookmark: Data? {
        switch source {
        case .codex: codexRoot
        case .claude: claudeRoot
        case .gemini: geminiRoot
        case .antigravity: antigravityRoot
        case .doubao: nil
        }
    }
    private struct Refresh: Equatable {
        var bookmark: Data?
        var updatedAt: Double?
        var deliveredAt: Date?
    }

    var viewportHeight: CGFloat
    var waitingForApproval = false
    var isLiveSession = false
    var liveActionText: String? = nil
    @ViewBuilder var header: () -> Header

    var body: some View {
        VStack(spacing: 0) {
            header()
                .padding(.horizontal, 2)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    conversationContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                    if isLiveSession, let action = liveActionText?.trimmingCharacters(in: .whitespacesAndNewlines), !action.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(action)
                                .harborFont(11, weight: .medium)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.top, 4)
                        .transition(.opacity.combined(with: .offset(y: 4)))
                    }
                    Color.clear.frame(height: 4).id("agent-conversation-end")
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: .infinity)
                .modifier(AgentTranscriptEdgeFade(length: 6, onBottomEdgeChange: { hasMoreBelow = $0 }))
                .onChange(of: messages.last?.id) { previous, next in
                    guard next != nil, !showingOlder, previous == nil || !hasMoreBelow else { return }
                    proxy.scrollTo("agent-conversation-end", anchor: .bottom)
                }
                .onChange(of: messages.last?.text.count) { _, _ in
                    guard !showingOlder, !hasMoreBelow else { return }
                    proxy.scrollTo("agent-conversation-end", anchor: .bottom)
                }
                .onChange(of: messages.first?.id) { previous, _ in
                    if showingOlder, let previous { proxy.scrollTo(previous, anchor: .top) }
                }
            }
            AgentConversationComposer(source: source, sessionID: sessionID,
                                      messages: messages, waitingForApproval: waitingForApproval)
                .padding(.horizontal, 3)
                .padding(.vertical, 3)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(height: viewportHeight)
        .task(id: Refresh(bookmark: bookmark, updatedAt: updatedAt,
                          deliveredAt: interaction.state(sessionID).deliveredAt)) {
            guard !showingOlder else { return }
            if !messages.isEmpty { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled else { return }
            let delivered = interaction.state(sessionID).deliveredAt
            let refresh = source == .doubao && (isLiveSession || delivered != lastLoadedDelivery)
            await load(before: nil, refresh: refresh)
            if !Task.isCancelled { lastLoadedDelivery = delivered }
        }
        .task(id: isLiveSession && !showingOlder) {
            guard isLiveSession, !showingOlder else { return }
            let interval: Duration = source == .doubao ? .milliseconds(2200) : .milliseconds(1200)
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) }
                catch { return }
                guard !Task.isCancelled, !showingOlder, !isLoading else { continue }
                await load(before: nil, refresh: source == .doubao)
            }
        }
    }

    private var conversationContent: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            if cursor != nil && !messages.isEmpty {
                Button {
                    guard let cursor else { return }
                    showingOlder = true
                    Task { await load(before: cursor) }
                } label: {
                    HStack(spacing: 4) {
                        HarborIcon(systemName: "arrow.up.circle")
                            .harborFont(10.5, weight: .medium)
                        Text("加载更早的消息")
                            .harborFont(11, weight: .medium)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule(style: .continuous))
                }
                .buttonStyle(NotchControlStyle())
                .frame(maxWidth: .infinity, alignment: .center)
                .disabled(isLoading)
            }
            if let message {
                VStack(spacing: 10) {
                    HarborIcon(systemName: "exclamationmark.bubble")
                        .harborFont(19, weight: .light)
                        .foregroundStyle(.secondary.opacity(0.75))
                    Text(message)
                        .harborFont(12, weight: .medium)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if source == .doubao {
                        Button {
                            Task { await load(before: nil, refresh: true) }
                        } label: {
                            HStack(spacing: 5) {
                                HarborIcon(systemName: "arrow.clockwise")
                                    .harborFont(10.5, weight: .semibold)
                                Text("重试读取")
                                    .harborFont(11.5, weight: .semibold)
                            }
                            .foregroundStyle(.primary.opacity(0.90))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.11), in: Capsule(style: .continuous))
                            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.7))
                        }
                        .buttonStyle(NotchControlStyle())
                    } else {
                        Button(action: chooseFolder) {
                            HStack(spacing: 5) {
                                HarborIcon(systemName: "folder")
                                    .harborFont(10.5, weight: .semibold)
                                Text("选择会话记录目录…")
                                    .harborFont(11.5, weight: .semibold)
                            }
                            .foregroundStyle(.primary.opacity(0.90))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.11), in: Capsule(style: .continuous))
                            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.7))
                        }
                        .buttonStyle(NotchControlStyle())
                    }
                }
                .frame(maxWidth: .infinity, minHeight: max(120, viewportHeight - 108), alignment: .center)
            } else if messages.isEmpty && !isLoading {
                VStack(spacing: 10) {
                    HarborIcon(systemName: "text.bubble")
                        .harborFont(20, weight: .light)
                        .foregroundStyle(.secondary.opacity(0.65))
                    Text("这条会话还没有保存聊天正文")
                        .harborFont(12, weight: .medium)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await load(before: nil) }
                    } label: {
                        HStack(spacing: 5) {
                            HarborIcon(systemName: "arrow.clockwise")
                                .harborFont(10.5, weight: .semibold)
                            Text("重新读取")
                                .harborFont(11.5, weight: .semibold)
                        }
                        .foregroundStyle(.primary.opacity(0.90))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.11), in: Capsule(style: .continuous))
                        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.7))
                    }
                    .buttonStyle(NotchControlStyle())
                }
                .frame(maxWidth: .infinity, minHeight: max(120, viewportHeight - 108), alignment: .center)
            }
            ForEach(messages) { entry in
                conversationRow(entry)
                    .id(entry.id)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            if isLoading && messages.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: max(120, viewportHeight - 108), alignment: .center)
            }
            if showingOlder {
                Button("返回最新消息") {
                    showingOlder = false
                    Task { await load(before: nil) }
                }
                .buttonStyle(NotchControlStyle()).font(.caption)
                .disabled(isLoading)
            }
        }
        .padding(.vertical, 4)
        // Only the newest reply animates. Loading older messages prepends a
        // batch and must not replay entrances down the whole transcript.
        .harborAnimation(HarborMotion.snappy, value: messages.last?.id)
    }

    @ViewBuilder
    private func conversationRow(_ entry: AgentConversationMessage) -> some View {
        if entry.role == "user" {
            HStack {
                Spacer(minLength: 24)
                AgentConversationMessageText(entry: entry)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 16))
            }
        } else {
            HStack(alignment: .top, spacing: 6) {
                Circle().fill((source == .claude
                    ? Color(red: 0.85, green: 0.47, blue: 0.34) : .primary).opacity(0.9))
                    .frame(width: 6, height: 6).padding(.top, 5).accessibilityHidden(true)
                AgentConversationMessageText(entry: entry)
                    .foregroundStyle(.primary.opacity(0.9))
                Spacer(minLength: 24)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "选择 \(source.appName) 的会话日志目录。仅在展开会话时读取对应记录。"
        panel.directoryURL = source.defaultDirectory
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        do {
            let data = try selected.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
            activeRequest = UUID()
            isLoading = false
            fileHint = nil
            showingOlder = false
            messages = []
            cursor = nil
            message = nil
            switch source {
            case .codex: codexRoot = data
            case .claude: claudeRoot = data
            case .gemini: geminiRoot = data
            case .antigravity: antigravityRoot = data
            case .doubao: break
            }
        } catch {
            message = "无法保存该目录的读取授权"
        }
    }

    private func load(before: UInt64?, refresh: Bool = false) async {
        let bookmark = bookmark
        let request = UUID()
        activeRequest = request
        isLoading = true
        defer { if activeRequest == request { isLoading = false } }
        let source = source
        let id = sessionID
        if source == .doubao {
            if before == nil, let cached = interaction.cachedDoubaoHistory(id) {
                messages = cached.messages
                cursor = cached.before
            }
            do {
                let page = try await interaction.doubaoHistory(id, before: before, refresh: refresh)
                guard activeRequest == request, !Task.isCancelled else { return }
                cursor = page.before
                if before == nil {
                    if messages != page.messages { messages = page.messages }
                } else { messages.insert(contentsOf: page.messages, at: 0) }
                interaction.updateContext(id: sessionID, messages: messages)
                message = nil
            } catch {
                if activeRequest == request, !Task.isCancelled, messages.isEmpty { message = error.localizedDescription }
            }
            return
        }
        let knownFile = fileHint
        let worker = Task.detached(priority: .utility) {
            try AgentConversationHistory.read(bookmark: bookmark, source: source, id: id,
                                              before: before, knownFile: knownFile, limit: 10)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                              onCancel: { worker.cancel() })
            guard activeRequest == request, !Task.isCancelled else { return }
            fileHint = result.file
            cursor = result.page.before
            if before == nil {
                if !result.page.messages.isEmpty, messages != result.page.messages { messages = result.page.messages }
            } else { messages.insert(contentsOf: result.page.messages, at: 0) }
            if before == nil { interaction.updateContext(id: sessionID, messages: messages) }
            message = nil
        } catch is CancellationError {
            return
        } catch {
            guard activeRequest == request, !Task.isCancelled else { return }
            switch error as? AgentConversationHistory.AccessError {
            case .noSession:
                message = "在会话日志目录里找不到这条记录"
            case .noAccess:
                message = "无法读取日志目录，请选择对应目录授权"
            default:
                message = "无法读取会话记录"
            }
        }
    }
}

@MainActor
private struct AgentConversationComposer: View {
    let source: AgentConversationSource
    let sessionID: UUID
    let messages: [AgentConversationMessage]
    let waitingForApproval: Bool

    @EnvironmentObject private var vm: BoringViewModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var interaction = AgentInteraction.shared
    @AppStorage(AgentQuickReplySource.preferenceKey) private var quickReplySource = AgentQuickReplySource.current
    @AppStorage(AgentQuickReplySource.customRepliesKey) private var customReplyData = Data()
    @AppStorage(AgentVoiceEngine.preferenceKey) private var voiceEngine = AgentVoiceEngine.onDevice
    @StateObject private var voice = AgentVoiceReply()
    @State private var draft = ""
    @State private var isComposing = false
    @State private var selectedSuggestion: String?

    var body: some View {
        let state = interaction.state(sessionID)
        let replyOptions: [AgentReplyOption] = switch quickReplySource {
        case .standard: AgentInteraction.immediateReplies(messages: messages, title: "")
        case .api: interaction.apiReplies(id: sessionID, messages: messages)
        case .custom: AgentQuickReplySource.customReplies(from: customReplyData)
        }
        let canSubmit = !waitingForApproval && !state.sending && !voice.isActive
        let suggestion = replyOptions.first { $0.body == selectedSuggestion } ?? replyOptions.first
        let inline = canSubmit && draft.isEmpty && !isComposing ? suggestion : nil
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if !waitingForApproval, !replyOptions.isEmpty || quickReplySource == .api {
                    Menu {
                        ForEach(replyOptions, id: \.body) { reply in
                            Button {
                                selectedSuggestion = reply.body
                            } label: {
                                Text(AgentMarkdownFormatting.inline(reply.title))
                            }
                        }
                        if replyOptions.isEmpty {
                            Button(state.generating ? "正在生成回复…" : "生成 API 建议") {
                                Task { await interaction.generateAPIReplies(id: sessionID, messages: messages) }
                            }
                            .disabled(messages.isEmpty || state.generating)
                        }
                    } label: {
                        HarborIcon(systemName: "chevron.down")
                            .harborFont(9, weight: .medium)
                            .frame(width: 14, height: 19)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(state.sending)
                    .help("快捷回复")
                    .accessibilityLabel("快捷回复")
                }
                AgentReplyField(
                    text: Binding(get: { draft }, set: { value in
                        draft = String(value.prefix(8000))
                        interaction.setDraft(draft, for: sessionID)
                    }),
                    canSubmit: canSubmit,
                    placeholder: inline != nil ? "" : waitingForApproval ? "审批后发送，草稿会保留…" : "回复当前会话…",
                    submit: sendDraft,
                    submitSuggestion: inline.map { reply in { sendSuggestion(reply) } },
                    compositionChanged: { isComposing = $0 },
                    voiceFocus: vm.agentVoiceFocus?.sessionID == sessionID ? vm.agentVoiceFocus?.id : nil,
                    voiceReady: startVoiceReply
                )
                .frame(maxWidth: .infinity, minHeight: 22)
                .overlay(alignment: .leading) {
                    if let inline {
                        Text(AgentMarkdownFormatting.inline(inline.title))
                            .notchReadableText()
                            .harborFont(11)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(inline.map { "按 Tab 发送：\($0.body)" } ?? "回复当前会话")
                if inline != nil {
                    Text("Tab")
                        .harborFont(9, weight: .medium, design: .monospaced)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityLabel("按 Tab 发送建议回复")
                }
                Button {
                    vm.agentVoiceFocus = AgentVoiceFocus(sessionID: sessionID)
                } label: {
                    HarborIcon(systemName: voice.isActive ? "stop.fill" : "mic")
                        .harborFont(11, weight: .medium)
                        .frame(width: 20, height: 19)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotchControlStyle())
                .disabled(state.sending)
                .help(voice.isActive ? "结束听写" : "语音回复")
                .accessibilityLabel(voice.isActive ? "结束听写" : "语音回复")
                Button {
                    if let inline { sendSuggestion(inline) }
                    else { sendDraft() }
                } label: {
                    HarborIcon(systemName: "arrow.up")
                        .harborFont(11, weight: .semibold)
                        .frame(width: 20, height: 19)
                        .background(.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(NotchControlStyle())
                .disabled(!canSubmit || (inline == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .accessibilityLabel(inline == nil ? "发送到\(source.appName)" : "发送建议回复")
            }
            .padding(.leading, 8).padding(.trailing, 3)
            .frame(height: 24)
            .background {
                Capsule().fill(.black.opacity(reduceTransparency ? 0.90 : 0.33))
                Capsule().fill(.white.opacity(0.085))
            }
            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            if let status = voice.status {
                Text(status).notchReadableText().harborFont(10).foregroundStyle(.secondary)
                    .lineLimit(1).help(status)
            } else if let status = state.status {
                HStack(spacing: 8) {
                    Text(status).notchReadableText().harborFont(10).foregroundStyle(.secondary).lineLimit(1).help(status)
                    if let text = state.unsentReply {
                        let label: LocalizedStringKey = source == .antigravity ? "复制并打开 Antigravity"
                            : source == .codex ? "复制并打开会话" : "复制引导语"
                        Button(label) {
                            guard AgentInteraction.copyReply(text) else { return }
                            interaction.dismissUnsent(sessionID)
                            if source == .codex, let url = URL(string: "codex://threads/\(sessionID.uuidString.lowercased())") {
                                NSWorkspace.shared.open(url)
                            } else if source == .antigravity {
                                AgentApplicationIcons.open(source: source.rawValue)
                            }
                        }.buttonStyle(NotchControlStyle()).font(.caption)
                    }
                }
            }
        }
        .accessibilityIdentifier("agent-quick-replies")
        .onAppear { draft = interaction.draft(for: sessionID) }
        .onChange(of: voice.isActive) { _, active in vm.isAgentVoiceReplyActive = active }
        .onChange(of: vm.isAgentReplyEditing) { _, editing in
            if !editing, voice.hasStartedRecording || voiceEngine == .doubao { voice.cancel() }
        }
        .onChange(of: state.sending) { _, sending in
            if !sending { draft = interaction.draft(for: sessionID) }
        }
        .onDisappear {
            voice.cancel()
            vm.isAgentVoiceReplyActive = false
            if vm.agentVoiceFocus?.sessionID == sessionID { vm.agentVoiceFocus = nil }
        }
    }

    private func sendSuggestion(_ reply: AgentReplyOption) {
        guard draft.isEmpty, !isComposing, !waitingForApproval, !voice.isActive else { return }
        interaction.send(reply.body, source: source.rawValue, id: sessionID, immediate: true)
    }

    private func startVoiceReply() {
        guard !interaction.state(sessionID).sending else { return }
        let base = draft
        var last = base
        voice.toggle(engine: voiceEngine) { sample in
            guard draft == last else { return false }
            let separator = base.isEmpty || base.last?.isWhitespace == true ? "" : " "
            last = String((base + separator + sample).prefix(8000))
            draft = last
            interaction.setDraft(last, for: sessionID)
            return true
        }
    }

    private func sendDraft() {
        guard !waitingForApproval, !voice.isActive else { return }
        interaction.sendDraft(source: source.rawValue, id: sessionID)
    }

}

// === AGENT_TRANSCRIPT_EDGES_BEGIN ===
private struct AgentTranscriptEdges: Equatable {
    var top: Bool
    var bottom: Bool

    static func visible(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat,
                        topInset: CGFloat, bottomInset: CGFloat) -> Self {
        let hiddenAbove = offset + topInset
        let maximumOffset = max(0, contentHeight + topInset + bottomInset - viewportHeight)
        return Self(top: hiddenAbove > 1, bottom: maximumOffset - hiddenAbove > 1)
    }
}

private struct AgentTranscriptEdgeFade: ViewModifier {
    let length: CGFloat
    var onBottomEdgeChange: ((Bool) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var edges = AgentTranscriptEdges(top: false, bottom: false)

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .onScrollGeometryChange(for: AgentTranscriptEdges.self) { geometry in
                    AgentTranscriptEdges.visible(offset: geometry.contentOffset.y,
                        contentHeight: geometry.contentSize.height, viewportHeight: geometry.containerSize.height,
                        topInset: geometry.contentInsets.top, bottomInset: geometry.contentInsets.bottom)
                } action: { previous, next in
                    if previous.bottom != next.bottom { onBottomEdgeChange?(next.bottom) }
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) { edges = next }
                }
                .mask { gradient(for: edges) }
        } else {
            // Matching end padding keeps fully visible text outside these fades.
            content.mask { gradient(for: .init(top: true, bottom: true)) }
        }
    }

    private func gradient(for edges: AgentTranscriptEdges) -> some View {
        GeometryReader { viewport in
            let inset = min(0.30, length / max(1, viewport.size.height))
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(edges.top ? 0 : 1), location: 0),
                    .init(color: .black, location: inset),
                    .init(color: .black, location: 1 - inset),
                    .init(color: .black.opacity(edges.bottom ? 0 : 1), location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
    }
}
// === AGENT_TRANSCRIPT_EDGES_END ===

private struct AgentConversationMessageText: View {
    let entry: AgentConversationMessage

    var body: some View {
        AgentMarkdownReply(markdown: entry.text, fillWidth: entry.role != "user")
            .equatable()
            .accessibilityIdentifier("agent-conversation-message")
    }
}

enum AgentMarkdownFormatting {
    private static let htmlEntityRegex = try? NSRegularExpression(
        pattern: #"&#(?:x([0-9A-Fa-f]{1,6})|([0-9]{1,7}));|&(amp|lt|gt|quot|apos|nbsp);"#
    )
    private static let looseBoldRegex = try? NSRegularExpression(
        pattern: #"\*\*([^\*\n]+?)\*\*"#
    )

    /// Decodes HTML character references (e.g. `&#x20;`, `&#x8FD9;`) emitted by
    /// rich-text editors like Codex Desktop and fixes whitespace inside `**...**`
    /// so CommonMark bold renders cleanly alongside CJK text.
    static func normalizedMarkdown(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var text = decodeHTMLEntities(raw)
        if text.contains("**"), let regex = looseBoldRegex {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var result = text
                for match in matches.reversed() {
                    let innerRange = match.range(at: 1)
                    let inner = ns.substring(with: innerRange)
                    let trimmed = inner.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, trimmed != inner else { continue }
                    let leadingSpace = inner.prefix(while: { $0 == " " || $0 == "\t" })
                    let trailingSpace = String(inner.reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed())
                    let replacement = "\(leadingSpace)**\(trimmed)**\(trailingSpace)"
                    if let swiftRange = Range(match.range, in: result) {
                        result.replaceSubrange(swiftRange, with: replacement)
                    }
                }
                text = result
            }
        }
        return text
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&"), let regex = htmlEntityRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var output = input
        for match in matches.reversed() {
            var decoded: String?
            if match.range(at: 1).location != NSNotFound {
                let hex = ns.substring(with: match.range(at: 1))
                if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                    decoded = String(scalar)
                }
            } else if match.range(at: 2).location != NSNotFound {
                let dec = ns.substring(with: match.range(at: 2))
                if let code = UInt32(dec, radix: 10), let scalar = UnicodeScalar(code) {
                    decoded = String(scalar)
                }
            } else if match.range(at: 3).location != NSNotFound {
                switch ns.substring(with: match.range(at: 3)) {
                case "amp": decoded = "&"
                case "lt": decoded = "<"
                case "gt": decoded = ">"
                case "quot": decoded = "\""
                case "apos": decoded = "'"
                case "nbsp": decoded = " "
                default: break
                }
            }
            if let decoded, let swiftRange = Range(match.range, in: output) {
                output.replaceSubrange(swiftRange, with: decoded)
            }
        }
        return output
    }

    // A link label is useful in a summary or button, but the enclosing control
    // owns the action.
    static func inline(_ markdown: String) -> AttributedString {
        let normalized = normalizedMarkdown(markdown)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let value = (try? AttributedString(markdown: normalized, options: options)) ?? AttributedString(normalized)
        return value.transformingAttributes(\.link) { $0.value = nil }
    }

    static func permitsLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http"
    }
}

private struct AgentMarkdownReply: View, Equatable {
    let markdown: String
    var fillWidth: Bool = true

    var body: some View {
        let normalized = AgentMarkdownFormatting.normalizedMarkdown(markdown)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(AgentMarkdownBlock.parse(normalized)) { block in
                if !block.tableRows.isEmpty {
                    table(block.tableRows)
                } else if block.isDivider {
                    Divider()
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let marker = block.marker {
                            Text(verbatim: marker)
                                .harborFont(12, weight: .medium).monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Text(block.text).notchReadableText()
                            .font(block.font)
                            .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, block.isCode ? 6 : 0)
                    .padding(.horizontal, block.isCode ? 8 : 0)
                    .background {
                        if block.isCode {
                            RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.08))
                        }
                    }
                    .padding(.leading, block.isQuote ? 8 : 0)
                    .overlay(alignment: .leading) {
                        if block.isQuote {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(.primary.opacity(0.27))
                                .frame(width: 2)
                        }
                    }
                    .padding(.leading, CGFloat(max(0, block.listDepth - 1)) * 11)
                }
            }
        }
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .textSelection(.enabled)
    }

    private func table(_ rows: [[AttributedString]]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                if index == 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                GridRow {
                    ForEach(rows[index].indices, id: \.self) { cell in
                        Text(rows[index][cell])
                            .harborFont(12, weight: index == 0 ? .semibold : .regular)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct AgentMarkdownBlock: Identifiable {
    let id: Int
    var text: AttributedString
    var heading: Int?
    var marker: String?
    var listDepth = 0
    var isCode = false
    var isQuote = false
    var isDivider = false
    var tableRows: [[AttributedString]] = []

    var font: Font {
        if let heading {
            return .system(size: heading == 1 ? 17 : heading == 2 ? 15 : 13, weight: .semibold)
        }
        return .system(size: isCode ? 12 : 13, design: isCode ? .monospaced : .default)
    }

    static func parse(_ markdown: String) -> [Self] {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
        guard let value = try? AttributedString(markdown: markdown, options: options),
              !value.characters.isEmpty else {
            return [.init(id: 0, text: AttributedString(markdown))]
        }

        var blocks: [Self] = []
        var seenItems: Set<Int> = []
        var previousTableRow: Int?
        for run in value.runs {
            var segment = AttributedString(value[run.range])
            if let url = run.link, !AgentMarkdownFormatting.permitsLink(url) {
                segment.link = nil
            }
            let components = run.presentationIntent?.components ?? []
            if components.count >= 3,
               case .tableCell(let column) = components[0].kind,
               case .table(let columns) = components[2].kind,
               columns.indices.contains(column) {
                let rowID = components[1].identity
                let tableID = components[2].identity
                if blocks.last?.id != tableID {
                    blocks.append(.init(id: tableID, text: AttributedString()))
                    previousTableRow = nil
                }
                let tableIndex = blocks.count - 1
                if previousTableRow != rowID {
                    blocks[tableIndex].tableRows.append(Array(repeating: AttributedString(), count: columns.count))
                    previousTableRow = rowID
                }
                let rowIndex = blocks[tableIndex].tableRows.count - 1
                blocks[tableIndex].tableRows[rowIndex][column] += segment
                continue
            }
            let id = components.first?.identity ?? 0
            if blocks.last?.id == id {
                blocks[blocks.count - 1].text += segment
                continue
            }

            var block = Self(id: id, text: segment)
            var item: (id: Int, position: Int)?
            for component in components {
                switch component.kind {
                case .header(let level): block.heading = level
                case .codeBlock: block.isCode = true
                case .blockQuote: block.isQuote = true
                case .thematicBreak: block.isDivider = true
                case .listItem(let ordinal):
                    block.listDepth += 1
                    if item == nil { item = (component.identity, ordinal) }
                case .orderedList, .unorderedList:
                    if let marker = item {
                        if seenItems.insert(marker.id).inserted {
                            block.marker = component.kind == .orderedList ? "\(marker.position)." : "•"
                        }
                        item = nil
                    }
                default: break
                }
            }
            blocks.append(block)
        }
        return blocks
    }
}

private struct AgentUsageSummary: View {
    @ObservedObject var hub: UnifiedActivities
    @ObservedObject private var apiUsage = AgentAPIUsageLedger.shared
    @AppStorage(AgentUsageSelection.key) private var preferred = ""
    @AppStorage(AgentQuickReplySource.preferenceKey) private var quickReplySource = AgentQuickReplySource.current

    var body: some View {
        switch AgentUsageSelection.resolve(hub.agentUsage, preferred: preferred, active: hub.activeQuotaAgentSource,
                                           apiEnabled: quickReplySource == .api, today: apiUsage.today) {
        case .provider(let snapshot):
            providerBadge(snapshot)
        case .replyAPI(let today):
            HarborLabel(AgentUsageSelection.apiLabel(today), systemImage: "number")
                .harborFont(11, weight: .medium).monospacedDigit()
                .accessibilityLabel("快捷回复 API 今日用量")
        case .unavailable:
            EmptyView()
        }
    }

    private func providerBadge(_ snapshot: AgentProviderUsage) -> some View {
        let now = Date().timeIntervalSince1970
        let current = snapshot.windows.filter { snapshot.isCurrent($0, at: now) }
        let detail = ([snapshot.name] + current.map { "\($0.cycle)剩余 \(Int($0.remaining))%" }).joined(separator: " · ")
        return HStack(spacing: 5) {
            if let icon = AgentApplicationIcons.icon(for: snapshot.id) {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 16, height: 16).harborIconMotion()
            } else {
                HarborIcon(systemName: "terminal").harborFont(11).frame(width: 16, height: 16)
            }
            if snapshot.showsQuotaRings {
                Image(nsImage: AgentQuotaRings.image(for: snapshot, at: now)).frame(width: 18, height: 18)
                    .harborIconMotion()
            } else if let usage = AgentUsageSelection.compactBilling(snapshot) {
                Text(usage).harborFont(11, weight: .medium).monospacedDigit()
            }
        }
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agent 用量 · \(snapshot.name)")
        .accessibilityValue(detail)
    }
}

struct UnifiedActivityPanel: View {
    @Binding var selectedID: String?
    var viewportHeight: CGFloat
    var previewColorScheme: ColorScheme
    var listHeightChanged: (CGFloat) -> Void = { _ in }
    var body: some View {
        AgentSessionsPage(selectedID: $selectedID, viewportHeight: viewportHeight,
                          listHeightChanged: listHeightChanged)
    }
}


private struct ActivityActionButton: View {
    var symbol: String
    var label: String
    var selected = false
    var action: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button(action: action) {
            HarborIcon(systemName: symbol)
                .harborFont(12, weight: .medium)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 32, height: 32)
                .background {
                    NotchControlSurface(
                        shape: RoundedRectangle(cornerRadius: 8), emphasized: selected, isHovered: hovered
                    )
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: hovered)
        .accessibilityLabel(label).help(label)
    }
}


extension ThinkingOrbDesign {
    @MainActor
    static func resolveForActivity(_ item: IslandActivity) -> ThinkingOrbDesign {
        let phase = item.progress?.islandPhase
        let lastTool = item.progress?.recentTools?.last?.tool ?? item.progress?.lastTool
        let hasChildren = item.progress?.children.contains(where: \.active) == true
        let requiresAttention = item.hasPendingAgentApproval || phase == .waitingForApproval || phase == .waitingForInput || phase == .failed
        let isTerminal = phase == .finished || item.kind == "agent-completion"
        return ThinkingOrbDesign.resolveSemantic(
            phase: item.progress?.phase,
            kind: item.kind,
            lastTool: lastTool,
            hasActiveChildren: hasChildren,
            requiresAttention: requiresAttention,
            isTerminal: isTerminal,
            isThinkingOnly: phase == .processing
        )
    }
}

struct AgentHUDDynamicQuotaAvatar: View {
    let brand: NativeIslandAgentBrand
    var size: CGFloat = 20
    var showRing: Bool = true
    var subscriptCount: Int = 0
    @ObservedObject private var hub = UnifiedActivities.shared

    private var quotaPair: (Double?, Double?) {
        let now = Date().timeIntervalSince1970
        guard let provider = hub.agentUsage.first(where: {
            AgentProviderUsage.matchesProviderID($0.id, query: brand.rawValue)
        }) else {
            return (nil, nil)
        }
        if provider.isGeminiDualPool {
            let dual = provider.geminiDualArcLevels(at: now)
            let p1 = dual.outerMajorGemini.map { min(1.0, max(0.0, $0 / 100.0)) }
            let p2 = dual.outerMinorClaudeGPT.map { min(1.0, max(0.0, $0 / 100.0)) }
            if p1 != nil || p2 != nil { return (p1, p2) }
        }
        let current = provider.windows.filter { provider.isCurrent($0, at: now) }
        if let first = current.first {
            let p1 = min(1.0, max(0.0, first.remaining / 100.0))
            let p2 = current.dropFirst().first.map { min(1.0, max(0.0, $0.remaining / 100.0)) }
            return (p1, p2)
        }
        return (nil, nil)
    }

    private var innerIconScale: CGFloat {
        switch brand {
        case .doubao: return 1.12
        case .gemini: return 1.04
        case .codebuddy, .opencode, .cursor: return 0.98
        default: return 0.74
        }
    }

    var body: some View {
        let q = quotaPair
        let lineW = max(1.3, size * 0.095)
        let backingSize = showRing ? size * 0.80 : size * 0.94
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                if showRing {
                    if let q1 = q.0, let q2 = q.1 {
                        Circle().stroke(Color.primary.opacity(0.14), lineWidth: lineW)
                        Circle()
                            .trim(from: 0, to: max(0.04, min(1, q1)) * 0.46)
                            .stroke(ringColor(q1), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                            .rotationEffect(.degrees(98))
                        Circle()
                            .trim(from: 0, to: max(0.04, min(1, q2)) * 0.46)
                            .stroke(ringColor(q2, secondary: true), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                            .rotationEffect(.degrees(-82))
                    } else if let q1 = q.0 {
                        Circle().stroke(Color.primary.opacity(0.14), lineWidth: lineW)
                        Circle()
                            .trim(from: 0, to: max(0.04, min(1, q1)))
                            .stroke(ringColor(q1), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    } else {
                        Circle().stroke(brand.brandColor.opacity(0.75), lineWidth: lineW * 0.85)
                    }
                }

                Circle()
                    .fill(Color.white)
                    .frame(width: backingSize, height: backingSize)
                    .overlay {
                        if !showRing {
                            Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
                        }
                    }
                    .shadow(color: .black.opacity(showRing ? 0.14 : 0.08), radius: 1, x: 0, y: 0.5)

                if let img = AgentApplicationIcons.hudAssetImage(for: brand) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: backingSize * innerIconScale, height: backingSize * innerIconScale)
                        .frame(width: backingSize, height: backingSize)
                        .clipShape(Circle())
                } else if let fallback = AgentApplicationIcons.icon(for: brand.rawValue) {
                    Image(nsImage: fallback)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: backingSize * 0.74, height: backingSize * 0.74)
                        .clipShape(Circle())
                } else {
                    Image(systemName: brand.taskSymbolName)
                        .font(.system(size: backingSize * 0.52, weight: .bold))
                        .foregroundStyle(brand.brandColor)
                }
            }
            .frame(width: size, height: size)

            if subscriptCount > 1 {
                Text("\(subscriptCount)")
                    .font(.system(size: max(7, size * 0.38), weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 2.5)
                    .frame(minWidth: max(9, size * 0.48), minHeight: max(9, size * 0.48))
                    .background(Color.black.opacity(0.90), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.7), lineWidth: 0.7))
                    .offset(x: 2, y: 2)
            }
        }
    }

    private func ringColor(_ remaining: Double, secondary: Bool = false) -> Color {
        if remaining <= 0.16 { return Color(red: 0.96, green: 0.28, blue: 0.28) }
        if remaining <= 0.38 { return Color(red: 0.98, green: 0.68, blue: 0.16) }
        return secondary ? Color(red: 0.22, green: 0.78, blue: 0.98) : Color(red: 0.16, green: 0.84, blue: 0.46)
    }
}

struct ActivityAvatar: View {
    var activity: IslandActivity?
    var size: CGFloat
    private var source: String {
        activity?.source?.lowercased() ?? activity?.title.components(separatedBy: " · ").first?.lowercased() ?? ""
    }
    private var isAgentItem: Bool {
        activity?.kind == "agent" || activity?.kind == "agent-completion"
            || activity?.kind == "agent-quota-reset" || activity?.isGeneratingAgentReply == true
    }
    var body: some View {
        Group {
            if isAgentItem {
                AgentHUDDynamicQuotaAvatar(
                    brand: NativeIslandAgentBrand(source: source),
                    size: size,
                    showRing: true
                )
            } else {
                Image(systemName: activity?.symbol ?? "circle")
                    .resizable().scaledToFit().padding(3)
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: size, height: size)
        .harborIconMotion()
        .accessibilityLabel(isAgentItem ? source : activity?.title ?? "活动")
    }
}

@MainActor
enum AgentApplicationIcons {
    static var cache: [String: NSImage] = [:]
    static var hudAssetCache: [NativeIslandAgentBrand: NSImage] = [:]
    static var agentNotchURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.github.lihao505.AgentNotch")
    }
    static func hudAssetImage(for brand: NativeIslandAgentBrand) -> NSImage? {
        guard brand != .generic else { return nil }
        if let hit = hudAssetCache[brand] { return hit }
        if let url = Bundle.main.url(forResource: brand.iconFileName, withExtension: "png", subdirectory: "BrandIcons"),
           let img = NSImage(contentsOf: url) {
            hudAssetCache[brand] = img
            return img
        }
        return nil
    }
    @discardableResult
    static func open(activity: IslandActivity) -> Bool {
        let source = activity.source ?? ""
        if source == "codex", let id = activity.sessionID ?? activity.conversationID,
           UUID(uuidString: id) != nil,
           let url = URL(string: "codex://threads/\(id)"),
           NSWorkspace.shared.open(url) { return true }
        return open(source: source)
    }

    @discardableResult
    static func open(source: String) -> Bool {
        let identifiers = ["doubao-desktop": "com.bot.pc.doubao", "codex": "com.openai.codex", "gpt": "com.openai.codex", "claude": "com.anthropic.claudefordesktop", "codebuddy": "com.tencent.codebuddy", "workbuddy": "com.workbuddy.workbuddy-ai", "antigravity": "com.google.antigravity"]
        guard let id = identifiers[source.lowercased()],
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return false }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
    static func icon(for source: String) -> NSImage? {
        if let image = cache[source] { return image }
        let identifiers = [
            "codex": "com.openai.codex", "gpt": "com.openai.codex",
            "claude": "com.anthropic.claudefordesktop",
            "codebuddy": "com.tencent.codebuddy", "workbuddy": "com.workbuddy.workbuddy-ai",
            "antigravity": "com.google.antigravity",
            "doubao-desktop": "com.bot.pc.doubao", "gemini": "com.google.gemini", "doubao": "com.bot.pc.doubao"
        ]
        guard let identifier = identifiers[source],
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache[source] = image
        return image
    }
}
