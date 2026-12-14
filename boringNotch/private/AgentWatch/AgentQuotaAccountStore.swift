import Foundation
import SwiftUI

/// 用户在设置页添加的自定义 OpenAI 兼容平台条目。
struct AgentCustomQuotaEntry: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var short: String
    var baseURL: String

    init(id: String, name: String, short: String, baseURL: String) {
        self.id = id
        self.name = name
        self.short = short
        self.baseURL = baseURL
    }
}

/// API 平台实时余额或连通性读数（用于 Kimi、OpenRouter 及其他带密钥的 API 平台）。
struct AgentAPIQuotaReading: Equatable {
    let balance: Double?
    let currencyCode: String
    let statusText: String
    let isHealthy: Bool
    let updatedAt: TimeInterval
}

/// 统一管理多 Agent 额度目录的自定义平台、本机安装扫描与按平台隔离的 API 密钥/余额刷新。
/// 密钥以 0600 权限保存在 ~/Library/Application Support/NotchHarbor/agent-keys/，
/// 避免 ad-hoc 重编译导致 Keychain ACL 弹窗或读取失败；DeepSeek 继续直接代理到 DeepSeekBalanceStore.shared。
@MainActor
final class AgentQuotaAccountStore: ObservableObject {
    static let shared = AgentQuotaAccountStore()

    private static let customAgentsKey = "harborAgentQuotaCustomAgents"
    private static let keysDirectoryName = "agent-keys"

    @Published private(set) var customAgents: [AgentCustomQuotaEntry] = []
    @Published private(set) var readings: [String: AgentAPIQuotaReading] = [:]
    @Published private(set) var refreshingIDs: Set<String> = []
    @Published private(set) var detectedLocalIDs: Set<String> = []
    @Published private(set) var lastScanSummary: String? = nil

    private var keyPresenceCache: [String: Bool] = [:]

    private init() {
        loadCustomAgents()
        scanLocalAgents(silent: true)
    }

    // MARK: - Custom OpenAI-Compatible Agents

    func addCustomAgent(name: String, short: String, baseURL: String) -> AgentCustomQuotaEntry? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let trimmedShort = short.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalShort = trimmedShort.isEmpty ? String(trimmedName.prefix(4)) : String(trimmedShort.prefix(6))
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = trimmedName
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let baseID = slug.isEmpty ? "custom" : "custom-\(slug)"
        var uniqueID = baseID
        var suffix = 2
        while customAgents.contains(where: { $0.id == uniqueID }) || AgentQuotaCatalog.descriptor(for: uniqueID) != nil {
            uniqueID = "\(baseID)-\(suffix)"
            suffix += 1
        }
        let entry = AgentCustomQuotaEntry(
            id: uniqueID,
            name: trimmedName,
            short: finalShort,
            baseURL: trimmedURL.isEmpty ? "https://api.openai.com/v1" : trimmedURL
        )
        customAgents.append(entry)
        saveCustomAgents()
        AgentQuotaPreferences.toggle(entry.id, enabled: true)
        return entry
    }

    func removeCustomAgent(id: String) {
        customAgents.removeAll { $0.id == id }
        saveCustomAgents()
        _ = removeKey(for: id)
        readings.removeValue(forKey: id)
        AgentQuotaPreferences.toggle(id, enabled: false)
    }

    func customAgent(for id: String) -> AgentCustomQuotaEntry? {
        customAgents.first { $0.id == id }
    }

    func displayName(for id: String) -> String {
        if let custom = customAgent(for: id) {
            return custom.name
        }
        return AgentQuotaCatalog.displayName(for: id)
    }

    func shortTitle(for id: String) -> String? {
        if let custom = customAgent(for: id) {
            return custom.short
        }
        return AgentQuotaCatalog.descriptor(for: id)?.short
    }

    func allDescriptors() -> [AgentQuotaDescriptor] {
        AgentQuotaCatalog.all + customAgents.map {
            AgentQuotaDescriptor(id: $0.id, name: $0.name, short: $0.short, category: .api)
        }
    }

    private func loadCustomAgents() {
        guard let data = UserDefaults.standard.data(forKey: Self.customAgentsKey),
              let decoded = try? JSONDecoder().decode([AgentCustomQuotaEntry].self, from: data) else {
            return
        }
        customAgents = decoded
    }

    private func saveCustomAgents() {
        if let data = try? JSONEncoder().encode(customAgents) {
            UserDefaults.standard.set(data, forKey: Self.customAgentsKey)
        }
    }

    // MARK: - Per-Agent API Capabilities & Endpoints

    func supportsAPIKey(for id: String) -> Bool {
        let lower = AgentQuotaCatalog.canonicalID(for: id)
        if customAgent(for: lower) != nil { return true }
        switch lower {
        case "codex", "claude", "deepseek", "kimi", "openrouter", "qwen-cloud", "glm", "seed", "minimax", "mistral", "gemini", "grok":
            return true
        default:
            return false
        }
    }

    func defaultBaseURL(for id: String) -> String {
        let lower = AgentQuotaCatalog.canonicalID(for: id)
        if let custom = customAgent(for: lower) {
            return custom.baseURL
        }
        switch lower {
        case "deepseek": return "https://api.deepseek.com"
        case "kimi": return "https://api.moonshot.cn/v1"
        case "openrouter": return "https://openrouter.ai/api/v1"
        case "codex", "openai": return "https://api.openai.com/v1"
        case "claude": return "https://api.anthropic.com/v1"
        case "qwen-cloud": return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case "glm": return "https://open.bigmodel.cn/api/paas/v4"
        case "seed", "doubao": return "https://ark.cn-beijing.volces.com/api/v3"
        case "minimax": return "https://api.minimax.chat/v1"
        case "mistral": return "https://api.mistral.ai/v1"
        case "grok": return "https://api.x.ai/v1"
        case "gemini": return "https://generativelanguage.googleapis.com/v1beta/openai"
        default: return "https://api.openai.com/v1"
        }
    }

    // MARK: - API Key Persistence (0600 file under Application Support)

    private func keyFileURL(for id: String) -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport
            .appendingPathComponent("NotchHarbor", isDirectory: true)
            .appendingPathComponent(Self.keysDirectoryName, isDirectory: true)
        let safe = id.lowercased().replacingOccurrences(of: #"[^a-z0-9._-]+"#, with: "_", options: .regularExpression)
        return dir.appendingPathComponent("\(safe).key")
    }

    func hasKey(for id: String) -> Bool {
        let lower = id.lowercased()
        if lower == "deepseek" {
            return DeepSeekBalanceStore.shared.hasKey
        }
        if let cached = keyPresenceCache[lower] {
            return cached
        }
        let exists = !(loadKey(for: lower) ?? "").isEmpty
        keyPresenceCache[lower] = exists
        return exists
    }

    func loadKey(for id: String) -> String? {
        let lower = id.lowercased()
        if let url = keyFileURL(for: lower),
           let raw = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let envName = envKeyName(for: lower),
           let envVal = ProcessInfo.processInfo.environment[envName]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envVal.isEmpty {
            return envVal
        }
        return nil
    }

    @discardableResult
    func saveKey(_ rawKey: String, for id: String) -> Bool {
        let lower = id.lowercased()
        if lower == "deepseek" {
            let ok = DeepSeekBalanceStore.shared.saveKey(rawKey)
            objectWillChange.send()
            return ok
        }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = keyFileURL(for: lower) else { return false }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try trimmed.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            keyPresenceCache[lower] = true
            objectWillChange.send()
            Task { await refresh(id: lower) }
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func removeKey(for id: String) -> Bool {
        let lower = id.lowercased()
        if lower == "deepseek" {
            let ok = DeepSeekBalanceStore.shared.removeKey()
            objectWillChange.send()
            return ok
        }
        if let url = keyFileURL(for: lower), FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return false
            }
        }
        keyPresenceCache[lower] = false
        readings.removeValue(forKey: lower)
        objectWillChange.send()
        return true
    }

    private func envKeyName(for id: String) -> String? {
        switch AgentQuotaCatalog.canonicalID(for: id) {
        case "deepseek": return "DEEPSEEK_API_KEY"
        case "kimi": return "MOONSHOT_API_KEY"
        case "openrouter": return "OPENROUTER_API_KEY"
        case "codex": return "OPENAI_API_KEY"
        case "claude": return "ANTHROPIC_API_KEY"
        case "qwen-cloud": return "DASHSCOPE_API_KEY"
        case "glm": return "ZHIPU_API_KEY"
        case "seed": return "ARK_API_KEY"
        case "minimax": return "MINIMAX_API_KEY"
        case "mistral": return "MISTRAL_API_KEY"
        case "grok": return "XAI_API_KEY"
        case "gemini": return "GEMINI_API_KEY"
        default: return nil
        }
    }

    // MARK: - Live Balance / Status Refresh

    func refreshAllEnabled() {
        for id in AgentQuotaPreferences.ids where supportsAPIKey(for: id) && hasKey(for: id) {
            Task { await refresh(id: id) }
        }
    }

    func refresh(id: String) async {
        let lower = id.lowercased()
        if lower == "deepseek" {
            DeepSeekBalanceStore.shared.restart()
            return
        }
        guard let apiKey = loadKey(for: lower), !apiKey.isEmpty else { return }
        guard !refreshingIDs.contains(lower) else { return }
        refreshingIDs.insert(lower)
        defer { refreshingIDs.remove(lower) }

        let now = Date().timeIntervalSince1970
        switch lower {
        case "kimi":
            readings[lower] = await fetchKimiBalance(apiKey: apiKey, now: now)
        case "openrouter":
            readings[lower] = await fetchOpenRouterCredits(apiKey: apiKey, now: now)
        default:
            readings[lower] = await probeOpenAICompatible(id: lower, apiKey: apiKey, now: now)
        }
    }

    private func fetchKimiBalance(apiKey: String, now: TimeInterval) async -> AgentAPIQuotaReading {
        guard let url = URL(string: "https://api.moonshot.cn/v1/users/me/balance") else {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "CNY", statusText: "地址无效", isHealthy: false, updatedAt: now)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                return AgentAPIQuotaReading(balance: nil, currencyCode: "CNY", statusText: "HTTP \(code)", isHealthy: false, updatedAt: now)
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let payload = json["data"] as? [String: Any] {
                let avail = (payload["available_balance"] as? Double)
                    ?? (payload["available_balance"] as? NSNumber)?.doubleValue
                    ?? (payload["cash_balance"] as? Double)
                if let avail {
                    return AgentAPIQuotaReading(
                        balance: avail,
                        currencyCode: "CNY",
                        statusText: "已更新",
                        isHealthy: avail > 0,
                        updatedAt: now
                    )
                }
            }
            return AgentAPIQuotaReading(balance: nil, currencyCode: "CNY", statusText: "已连接", isHealthy: true, updatedAt: now)
        } catch {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "CNY", statusText: "网络超时", isHealthy: false, updatedAt: now)
        }
    }

    private func fetchOpenRouterCredits(apiKey: String, now: TimeInterval) async -> AgentAPIQuotaReading {
        guard let url = URL(string: "https://openrouter.ai/api/v1/credits") else {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "地址无效", isHealthy: false, updatedAt: now)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "HTTP \(code)", isHealthy: false, updatedAt: now)
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let payload = json["data"] as? [String: Any] {
                let total = (payload["total_credits"] as? Double) ?? (payload["total_credits"] as? NSNumber)?.doubleValue ?? 0
                let usage = (payload["total_usage"] as? Double) ?? (payload["total_usage"] as? NSNumber)?.doubleValue ?? 0
                let remaining = max(0, total - usage)
                return AgentAPIQuotaReading(
                    balance: remaining,
                    currencyCode: "USD",
                    statusText: "已更新",
                    isHealthy: remaining > 0,
                    updatedAt: now
                )
            }
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "已连接", isHealthy: true, updatedAt: now)
        } catch {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "网络超时", isHealthy: false, updatedAt: now)
        }
    }

    private func probeOpenAICompatible(id: String, apiKey: String, now: TimeInterval) async -> AgentAPIQuotaReading {
        let base = defaultBaseURL(for: id).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/models") else {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "地址无效", isHealthy: false, updatedAt: now)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) {
                return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "密钥有效", isHealthy: true, updatedAt: now)
            }
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "HTTP \(code)", isHealthy: false, updatedAt: now)
        } catch {
            return AgentAPIQuotaReading(balance: nil, currencyCode: "USD", statusText: "网络超时", isHealthy: false, updatedAt: now)
        }
    }

    // MARK: - Synthesized Provider Snapshot for Feature Parity

    func synthesizedProvider(for id: String) -> AgentProviderUsage {
        let lower = id.lowercased()
        let reading = readings[lower]
        let billing: AgentProviderUsage.Billing? = reading.flatMap { r in
            guard r.balance != nil else { return nil }
            return AgentProviderUsage.Billing(
                currencyCode: r.currencyCode,
                used: nil,
                limit: nil,
                balance: r.balance
            )
        }
        let isAPICategory = customAgent(for: lower) != nil || AgentQuotaCatalog.descriptor(for: lower)?.category == .api
        let inferredPlan: String? = (isAPICategory && hasKey(for: lower)) ? "API" : nil
        return AgentProviderUsage(
            id: lower,
            updatedAt: reading?.updatedAt ?? 0,
            windows: [],
            billing: billing,
            localTokens30Days: nil,
            planName: inferredPlan
        )
    }

    func statusBadgeText(for id: String) -> String? {
        let lower = id.lowercased()
        if lower == "deepseek" {
            if let bill = DeepSeekBalanceStore.shared.snapshot?.billing, let bal = bill.balance {
                return AgentUsageSelection.amount(bal, bill.currencyCode)
            }
            return DeepSeekBalanceStore.shared.hasKey ? DeepSeekBalanceStore.shared.status : nil
        }
        if let reading = readings[lower] {
            if let bal = reading.balance {
                return AgentUsageSelection.amount(bal, reading.currencyCode)
            }
            return reading.statusText
        }
        if hasKey(for: lower) {
            return "已存密钥"
        }
        if detectedLocalIDs.contains(lower) {
            return "本机已装"
        }
        return nil
    }

    // MARK: - Local Installation & Credential Scanner

    func scanLocalAgents(silent: Bool = false) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let env = ProcessInfo.processInfo.environment
        var found = Set<String>()

        func exists(_ path: String) -> Bool {
            fm.fileExists(atPath: path)
        }

        if exists("\(home)/.codex") || exists("/Applications/Codex.app") { found.insert("codex") }
        if exists("\(home)/.claude") || exists("\(home)/.claude.json") { found.insert("claude") }
        if exists("\(home)/.antigravity") || exists("/Applications/Antigravity.app") { found.insert("antigravity") }
        if exists("\(home)/.gemini") || !(env["GEMINI_API_KEY"] ?? "").isEmpty { found.insert("gemini") }
        if exists("/Applications/Cursor.app") || exists("\(home)/.cursor") { found.insert("cursor") }
        if exists("\(home)/.config/github-copilot") || exists("\(home)/Library/Application Support/GitHub Copilot") { found.insert("copilot") }
        if exists("/Applications/Windsurf.app") || exists("\(home)/.codeium/windsurf") { found.insert("windsurf") }
        if hasVSCodeExtension(prefix: "saoudrizwan.claude-dev", home: home, fm: fm) { found.insert("cline") }
        if exists("\(home)/.qwen") || !(env["DASHSCOPE_API_KEY"] ?? "").isEmpty { found.insert("qwen-cloud") }
        if DeepSeekBalanceStore.shared.hasKey || !(env["DEEPSEEK_API_KEY"] ?? "").isEmpty { found.insert("deepseek") }
        if hasKey(for: "kimi") || !(env["MOONSHOT_API_KEY"] ?? "").isEmpty { found.insert("kimi") }
        if hasKey(for: "glm") || !(env["ZHIPU_API_KEY"] ?? "").isEmpty { found.insert("glm") }
        if hasKey(for: "openrouter") || !(env["OPENROUTER_API_KEY"] ?? "").isEmpty { found.insert("openrouter") }
        if hasKey(for: "codex") || !(env["OPENAI_API_KEY"] ?? "").isEmpty { found.insert("codex") }
        if hasKey(for: "minimax") || !(env["MINIMAX_API_KEY"] ?? "").isEmpty { found.insert("minimax") }
        if hasKey(for: "mistral") || !(env["MISTRAL_API_KEY"] ?? "").isEmpty { found.insert("mistral") }
        if hasKey(for: "seed") || exists("/Applications/Doubao.app") || !(env["ARK_API_KEY"] ?? "").isEmpty { found.insert("seed") }
        if hasKey(for: "grok") || !(env["XAI_API_KEY"] ?? "").isEmpty { found.insert("grok") }

        detectedLocalIDs = found
        if !silent {
            let notEnabledYet = found.subtracting(Set(AgentQuotaPreferences.ids))
            if notEnabledYet.isEmpty {
                lastScanSummary = "扫描完成：已检测到 \(found.count) 个本机 Agent，均已在列表中"
            } else {
                lastScanSummary = "检测到 \(found.count) 个本机 Agent（其中 \(notEnabledYet.count) 个未添加到额度页）"
            }
        }
    }

    private func hasVSCodeExtension(prefix: String, home: String, fm: FileManager) -> Bool {
        let extDir = "\(home)/.vscode/extensions"
        guard let entries = try? fm.contentsOfDirectory(atPath: extDir) else { return false }
        return entries.contains { $0.lowercased().hasPrefix(prefix.lowercased()) }
    }
}
