import AppKit
import Charts
import Collaboration
import Combine
import Darwin
import Defaults
import Observation
import QuartzCore
import Security
import SwiftUI

/// DeepSeek balance is fetched directly by the app. Credentials never enter the activity bridge.
@MainActor
final class DeepSeekBalanceStore: ObservableObject {
    static let shared = DeepSeekBalanceStore()
    @Published private(set) var snapshot: AgentProviderUsage?
    @Published private(set) var status = "请在设置 → Agent 中添加 DeepSeek API 密钥"
    @Published private(set) var hasKey = false
    @Published private(set) var isLoading = false
    private var poll: Task<Void, Never>?
    private let service = "com.notchharbor.deepseek.balance"
    private let account = "api-key"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private var keyFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("NotchHarbor", isDirectory: true)
            .appendingPathComponent("deepseek-api-key")
    }

    private init() {
        // Only lightweight file/env/metadata checks run at launch. Ad-hoc
        // signed builds change CDHash on every rebuild, which breaks Login
        // Keychain ACL reads; storing the key in a private 0600 file inside
        // Application Support avoids repeated Keychain failures across builds.
        hasKey = keyExists()
        status = hasKey ? "打开 Agent 页面可查询余额" : "请在设置 → Agent 中添加 DeepSeek API 密钥"
    }

    private func readKeyFromFile() -> String? {
        guard let raw = try? String(contentsOf: keyFileURL, encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    @discardableResult
    private func writeKeyToFile(_ value: String) -> Bool {
        let fm = FileManager.default
        let dir = keyFileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard let data = value.data(using: .utf8) else { return false }
            try data.write(to: keyFileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFileURL.path)
            return true
        } catch {
            return false
        }
    }

    private func readKeyFromEnvironmentOrSettings() -> String? {
        if let envKey = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }
        let settingsURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = json["env"] as? [String: Any],
              let baseURL = env["ANTHROPIC_BASE_URL"] as? String,
              baseURL.localizedCaseInsensitiveContains("deepseek.com"),
              let token = (env["ANTHROPIC_AUTH_TOKEN"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    private func keychainKeyExists() -> Bool {
        var request = query
        request[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        return SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess
    }

    private func readKeyFromKeychain() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func keyExists() -> Bool {
        readKeyFromFile() != nil || readKeyFromEnvironmentOrSettings() != nil || keychainKeyExists()
    }

    private func readKey() -> String? {
        if let fileKey = readKeyFromFile() {
            return fileKey
        }
        if let envKey = readKeyFromEnvironmentOrSettings() {
            return envKey
        }
        if let keychainKey = readKeyFromKeychain() {
            _ = writeKeyToFile(keychainKey)
            return keychainKey
        }
        return nil
    }

    @discardableResult
    func saveKey(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return false }
        let fileSaved = writeKeyToFile(value)
        var keychainSaved = false
        let code = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if code == errSecSuccess {
            keychainSaved = true
        } else if code == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            keychainSaved = SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        guard fileSaved || keychainSaved else { return false }
        hasKey = true
        restart()
        return true
    }

    @discardableResult
    func removeKey() -> Bool {
        let fm = FileManager.default
        var fileRemoved = true
        if fm.fileExists(atPath: keyFileURL.path) {
            do { try fm.removeItem(at: keyFileURL) } catch { fileRemoved = false }
        }
        let code = SecItemDelete(query as CFDictionary)
        let keychainRemoved = (code == errSecSuccess || code == errSecItemNotFound)
        guard fileRemoved || keychainRemoved else { return false }
        hasKey = keyExists()
        restart()
        return true
    }

    func restart() {
        poll?.cancel()
        snapshot = nil
        hasKey = keyExists()
        guard hasKey else {
            isLoading = false
            status = "请在设置 → Agent 中添加 DeepSeek API 密钥"
            return
        }
        isLoading = true
        status = "正在查询 DeepSeek 余额…"
        poll = Task {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(300)) }
                catch { return }
            }
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Response: Decodable {
        struct Balance: Decodable {
            let currency: String
            let total_balance: String
        }
        let is_available: Bool
        let balance_infos: [Balance]
    }

    private func refresh() async {
        isLoading = true
        defer { isLoading = false }
        guard let key = readKey(), let url = URL(string: "https://api.deepseek.com/user/balance") else {
            snapshot = nil
            status = keychainKeyExists()
                ? "旧版钥匙串密钥因重新编译失效，请在设置 → Agent 重新保存一次"
                : "无法读取 DeepSeek 密钥"
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else { return }
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if response.statusCode == 401 || response.statusCode == 403 {
                snapshot = nil
                status = "DeepSeek 密钥无效或已失效"
                return
            }
            guard response.statusCode == 200, data.count <= 65536 else { throw URLError(.badServerResponse) }
            let result = try JSONDecoder().decode(Response.self, from: data)
            let balances = result.balance_infos.filter { ["CNY", "USD"].contains($0.currency) }
            guard let balance = balances.first(where: { $0.currency == "CNY" }) ?? balances.first,
                  let amount = Double(balance.total_balance), amount.isFinite, abs(amount) <= 1e12 else {
                throw URLError(.cannotParseResponse)
            }
            snapshot = AgentProviderUsage(id: "deepseek", updatedAt: Date().timeIntervalSince1970,
                windows: [], billing: .init(currencyCode: balance.currency, used: nil, limit: nil, balance: amount),
                localTokens30Days: nil)
            status = result.is_available ? "已更新" : "余额可能无法用于 API 调用"
        } catch {
            guard !Task.isCancelled else { return }
            snapshot = nil
            status = "余额查询失败，请检查网络后重试"
        }
    }
}

enum AgentQuotaRings {
    static let outerMinutes = 300
    static let innerMinutes = 10_080
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 32
        return cache
    }()

    struct Levels: Hashable {
        let outer: Double?
        let inner: Double?

        init(usage: AgentProviderUsage, at now: Double) {
            outer = usage.window(minutes: AgentQuotaRings.outerMinutes, at: now)?.remaining
            inner = usage.window(minutes: AgentQuotaRings.innerMinutes, at: now)?.remaining
        }
    }

    static func image(for usage: AgentProviderUsage, at now: Double = Date().timeIntervalSince1970) -> NSImage {
        if usage.isGeminiDualPool {
            return dualArcImage(for: usage.geminiDualArcLevels(at: now))
        }
        return image(for: Levels(usage: usage, at: now))
    }

    static func image(for levels: Levels) -> NSImage {
        let key = "single:\(levels.outer?.bitPattern ?? 0):\(levels.inner?.bitPattern ?? 0):\(levels.outer == nil):\(levels.inner == nil)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            drawRing(center: center, radius: 7.2, remaining: levels.outer)
            drawRing(center: center, radius: 3.85, remaining: levels.inner)
            return true
        }
        image.isTemplate = true
        images.setObject(image, forKey: key)
        return image
    }

    /// Dual-arc concentric rings for Gemini:
    /// - Two concentric circles (outer = 5h / primary, inner = weekly / secondary).
    /// - Major arc (优弧 > 180°): Gemini models quota.
    /// - Minor arc (劣弧 < 180°): Claude & GPT models quota.
    static func dualArcImage(for levels: AgentProviderUsage.GeminiDualArcLevels) -> NSImage {
        let key = [
            "gemini-dual",
            "\(levels.outerMajorGemini?.bitPattern ?? 0):\(levels.outerMajorGemini == nil)",
            "\(levels.outerMinorClaudeGPT?.bitPattern ?? 0):\(levels.outerMinorClaudeGPT == nil)",
            "\(levels.innerMajorGemini?.bitPattern ?? 0):\(levels.innerMajorGemini == nil)",
            "\(levels.innerMinorClaudeGPT?.bitPattern ?? 0):\(levels.innerMinorClaudeGPT == nil)",
        ].joined(separator: "|") as NSString
        if let cached = images.object(forKey: key) { return cached }

        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            // Symmetric dual-pool rings: right 156° = Gemini, left 156° = Claude/GPT (outer = 5h, inner = weekly)
            drawSplitConcentricRing(
                center: center,
                radius: 7.0,
                lineWidth: 1.5,
                majorStart: 78,
                majorSpan: 156,
                majorRemaining: levels.outerMajorGemini,
                minorStart: -102,
                minorSpan: 156,
                minorRemaining: levels.outerMinorClaudeGPT
            )
            drawSplitConcentricRing(
                center: center,
                radius: 3.85,
                lineWidth: 1.35,
                majorStart: 76,
                majorSpan: 152,
                majorRemaining: levels.innerMajorGemini,
                minorStart: -104,
                minorSpan: 152,
                minorRemaining: levels.innerMinorClaudeGPT
            )
            return true
        }
        image.isTemplate = true
        images.setObject(image, forKey: key)
        return image
    }

    private static func drawSplitConcentricRing(
        center: NSPoint,
        radius: CGFloat,
        lineWidth: CGFloat,
        majorStart: CGFloat,
        majorSpan: CGFloat,
        majorRemaining: Double?,
        minorStart: CGFloat,
        minorSpan: CGFloat,
        minorRemaining: Double?
    ) {
        drawArcSegment(center: center, radius: radius, lineWidth: lineWidth,
                       startAngle: majorStart, totalSpan: majorSpan, remaining: majorRemaining)
        drawArcSegment(center: center, radius: radius, lineWidth: lineWidth,
                       startAngle: minorStart, totalSpan: minorSpan, remaining: minorRemaining)
    }

    private static func drawArcSegment(
        center: NSPoint,
        radius: CGFloat,
        lineWidth: CGFloat,
        startAngle: CGFloat,
        totalSpan: CGFloat,
        remaining: Double?
    ) {
        let track = NSBezierPath()
        track.lineWidth = lineWidth
        track.lineCapStyle = .round
        track.appendArc(withCenter: center, radius: radius,
                        startAngle: startAngle, endAngle: startAngle - totalSpan, clockwise: true)
        NSColor.black.withAlphaComponent(remaining == nil ? 0.44 : 0.30).setStroke()
        track.stroke()

        guard let remaining, remaining > 0 else { return }
        let clamped = min(100, max(0, remaining))
        let sweep = totalSpan * CGFloat(clamped / 100.0)
        guard sweep > 0.5 else { return }
        let fill = NSBezierPath()
        fill.lineWidth = lineWidth
        fill.lineCapStyle = .round
        fill.appendArc(withCenter: center, radius: radius,
                       startAngle: startAngle, endAngle: startAngle - sweep, clockwise: true)
        NSColor.black.setStroke()
        fill.stroke()
    }

    private static func drawRing(center: NSPoint, radius: CGFloat, remaining: Double?) {
        let bounds = NSRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        let track = NSBezierPath(ovalIn: bounds)
        track.lineWidth = 1.55
        NSColor.black.withAlphaComponent(remaining == nil ? 0.18 : 0.26).setStroke()
        track.stroke()

        guard let remaining, remaining > 0 else { return }
        let arc = NSBezierPath()
        arc.lineWidth = track.lineWidth
        arc.lineCapStyle = .round
        if remaining >= 100 {
            arc.appendOval(in: bounds)
        } else {
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                          endAngle: 90 - 3.6 * remaining, clockwise: true)
        }
        NSColor.black.setStroke()
        arc.stroke()
    }
}

@MainActor
final class AgentAPIUsageLedger: ObservableObject {
    static let shared = AgentAPIUsageLedger()

    struct DailyUsage: Codable {
        let date: Date
        var requests = 0
        var requestsWithTokens = 0
        var tokens = 0
    }

    private let key = "agentSuggestionAPIUsageToday"
    @Published private var latest: DailyUsage?

    var today: DailyUsage? { latest.flatMap { Calendar.current.isDateInToday($0.date) ? $0 : nil } }

    private init() {
        if let data = UserDefaults.standard.data(forKey: key) {
            latest = try? JSONDecoder().decode(DailyUsage.self, from: data)
        }
    }

    nonisolated static func responseTokens(_ data: Data) -> Int? {
        struct Response: Decodable {
            struct Usage: Decodable {
                var total_tokens: Int?
                var prompt_tokens: Int?
                var completion_tokens: Int?
            }
            var usage: Usage?
        }
        guard data.count <= 500_000,
              let usage = (try? JSONDecoder().decode(Response.self, from: data))?.usage else { return nil }
        func valid(_ value: Int?) -> Int? { value.flatMap { (0...10_000_000_000).contains($0) ? $0 : nil } }
        if let total = valid(usage.total_tokens) { return total }
        guard let input = valid(usage.prompt_tokens), let output = valid(usage.completion_tokens) else { return nil }
        return input + output
    }

    func recordResponse(_ data: Data) {
        var usage = today ?? DailyUsage(date: Date())
        usage.requests += 1
        if let tokens = Self.responseTokens(data) {
            usage.requestsWithTokens += 1
            usage.tokens += tokens
        }
        latest = usage
        if let data = try? JSONEncoder().encode(usage) { UserDefaults.standard.set(data, forKey: key) }
    }
}

enum AgentUsageSelection {
    static let key = "agentUsageMenuProvider"
    static let replyAPIID = "tideislet-reply-api"
    static let replyAPIName = "快捷回复 API"

    case provider(AgentProviderUsage)
    case replyAPI(AgentAPIUsageLedger.DailyUsage?)
    case unavailable

    static func resolve(_ providers: [AgentProviderUsage], preferred: String, active: String?,
                        apiEnabled: Bool, today: AgentAPIUsageLedger.DailyUsage?) -> Self {
        let hasAPI = apiEnabled || today != nil
        if hasAPI && preferred == replyAPIID { return .replyAPI(today) }
        if let provider = AgentProviderUsage.selected(from: providers, preferred: preferred, active: active) {
            return .provider(provider)
        }
        return hasAPI ? .replyAPI(today) : .unavailable
    }

    static func compactBilling(_ usage: AgentProviderUsage) -> String? {
        if let bill = usage.billing {
            if let used = bill.used { return amount(used, bill.currencyCode) }
            if let balance = bill.balance { return amount(balance, bill.currencyCode) }
            if let limit = bill.limit { return amount(limit, bill.currencyCode) }
        }
        return usage.localTokens30Days.map { $0.formatted(.number.notation(.compactName)) + " Tokens" }
    }

    static func apiLabel(_ usage: AgentAPIUsageLedger.DailyUsage?) -> String {
        guard let usage else { return "API" }
        if usage.requestsWithTokens > 0 { return "API " + usage.tokens.formatted(.number.notation(.compactName)) }
        return "API \(usage.requests) 次"
    }

    static func amount(_ value: Double, _ code: String) -> String {
        if Locale.Currency.isoCurrencies.contains(where: { $0.identifier == code.uppercased() }) {
            return value.formatted(.currency(code: code.uppercased()))
        }
        return value.formatted(.number.precision(.fractionLength(0...2))) + " " + code
    }
}

enum HarborMenuMetric: String, CaseIterable {
    static let key = "harborMenuMetric"
    case quota, cpu, wave

    var title: String {
        switch self {
        case .quota: "额度"
        case .cpu: "CPU 负载"
        case .wave: "波形"
        }
    }

    static func applyCPU(to button: NSStatusBarButton, load: Double?) {
        let reading = load.map { Int($0.rounded()).formatted() + "%" } ?? "—"
        button.image = cpuIcon
        button.imagePosition = .imageLeading
        if button.title != reading { button.title = reading }
        let label = "Notch Harbor · CPU 负载 " + reading
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    /// Status item as a live wave: the icon is the metric's own curve, the title
    /// its current reading, so the bar reads like a tiny monitor.
    static func applyWave(to button: NSStatusBarButton, metric: HarborWaveMetric,
                          points: [HarborWavePoint], reading: String) {
        button.image = HarborWaveMenuIcon.image(for: metric, points: points)
        button.imagePosition = .imageLeading
        let title = reading == "—" ? reading : reading + metric.unit
        if button.title != title { button.title = title }
        let label = "Notch Harbor · \(metric.title) \(title) 波形"
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    private static let cpuIcon: NSImage? = {
        let base = NSImage(systemSymbolName: "cpu", accessibilityDescription: "CPU")
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let configured = base?.withSymbolConfiguration(config) ?? base
        configured?.isTemplate = true
        return configured
    }()
}

@MainActor
final class MenuCPUMonitor: ObservableObject {
    struct Point: Identifiable {
        let date: Date
        let load: Double
        var id: Date { date }
    }

    static let shared = MenuCPUMonitor()
    static let history: TimeInterval = 60
    @Published private(set) var points: [Point] = []
    private var previous: host_cpu_load_info_data_t?
    private var sampler: Task<Void, Never>?

    private init() {}

    func start() {
        guard sampler == nil else { return }
        sampler = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.sample()
                do { try await Task.sleep(for: .seconds(1)) }
                catch { break }
            }
        }
    }

    func stop() {
        sampler?.cancel()
        sampler = nil
        previous = nil
    }

    private func sample() {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let last = previous
        previous = info
        guard let last else { return }
        let busy = Double(info.cpu_ticks.0 &- last.cpu_ticks.0)
            + Double(info.cpu_ticks.1 &- last.cpu_ticks.1)
            + Double(info.cpu_ticks.3 &- last.cpu_ticks.3)
        let idle = Double(info.cpu_ticks.2 &- last.cpu_ticks.2)
        guard busy + idle > 0 else { return }
        let now = Date()
        points = points.filter { now.timeIntervalSince($0.date) <= Self.history }
            + [Point(date: now, load: busy / (busy + idle) * 100)]
    }
}

enum AgentProviderBrand {
    @MainActor
    static func image(for id: String) -> NSImage? {
        let name: String
        switch id.lowercased() {
        case "deepseek": name = "AgentDeepSeek"
        case "codex", "openai", "gpt": name = "AgentCodex"
        case "claude": name = "AgentClaude"
        case "gemini", "antigravity": name = "AgentGemini"
        case "seed", "doubao", "doubao-desktop": name = "AgentDoubao"
        case "grok": name = "AgentGrok"
        case "openrouter": name = "AgentOpenRouter"
        case "qwen-cloud", "qwen": name = "AgentQwen"
        case "kimi", "moonshot": name = "AgentKimi"
        case "glm", "zhipu", "chatglm": name = "AgentGLM"
        case "minimax": name = "AgentMiniMax"
        case "mistral": name = "AgentMistral"
        case "cursor": name = "AgentCursor"
        case "copilot", "github-copilot": name = "AgentCopilot"
        case "windsurf": name = "AgentWindsurf"
        case "cline": name = "AgentCline"
        default: return AgentApplicationIcons.icon(for: id)
        }
        return NSImage(named: name)
    }

    static var menuDeepSeek: NSImage? = {
        guard let image = NSImage(named: "AgentDeepSeek")?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: 17, height: 17)
        image.isTemplate = true
        return image
    }()
}

enum AgentUsageStatusLabel {
    static let showsNameKey = "agentUsageShowName"
    static func apply(to button: NSStatusBarButton, selection: AgentUsageSelection) {
        let title: String
        let image: NSImage?
        let label: String
        switch selection {
        case .replyAPI(let today):
            title = AgentUsageSelection.apiLabel(today)
            image = nil
            label = "Notch Harbor 快捷回复 API 今日用量"
        case .provider(let provider) where provider.id == "deepseek":
            let balance = AgentUsageSelection.compactBilling(provider) ?? "—"
            let showsName = UserDefaults.standard.object(forKey: showsNameKey) as? Bool ?? true
            // The menu bar stays an entry point, never a wallet readout: the
            // amount lives in the popover, the bar shows only the brand.
            title = showsName ? provider.name : ""
            image = AgentProviderBrand.menuDeepSeek
            label = "\(provider.name) 余额 \(balance)"
        case .provider(let provider) where provider.showsQuotaRings:
            title = (UserDefaults.standard.object(forKey: showsNameKey) as? Bool ?? true) ? provider.name : ""
            image = AgentQuotaRings.image(for: provider)
            label = provider.isGeminiDualPool
                ? "\(provider.name) 额度，双同心圆：优弧 Gemini 模型，劣弧 Claude/GPT 模型（外圈 5 小时，内圈每周）"
                : "\(provider.name) 额度，外圈 5 小时，内圈每周"
        case .provider(let provider):
            title = (UserDefaults.standard.object(forKey: showsNameKey) as? Bool ?? true) ? provider.name : ""
            image = nil
            label = "\(provider.name) 用量 \(AgentUsageSelection.compactBilling(provider) ?? "")"
        case .unavailable:
            title = ""
            image = NSImage(named: "NotchHarborMenu")
            label = "Notch Harbor"
        }
        if button.image !== image { button.image = image }
        button.imagePosition = image == nil ? .noImage : .imageLeading
        if button.title != title { button.title = title }
        if button.accessibilityLabel() != label { button.setAccessibilityLabel(label) }
        button.toolTip = label
    }
}

@MainActor
enum HarborMenuPopoverShortcut {
    static let selectTabNotification = Notification.Name("harborMenuPopoverSelectTab")
    static let stepTabNotification = Notification.Name("harborMenuPopoverStepTab")
    static let refreshNotification = Notification.Name("harborMenuPopoverRefresh")
    static var dismissOverlayIfNeeded: (() -> Bool)? = nil

    static func postSelectTab(_ index: Int) {
        NotificationCenter.default.post(name: selectTabNotification, object: index)
    }

    static func postStepTab(_ delta: Int) {
        NotificationCenter.default.post(name: stepTabNotification, object: delta)
    }

    static func postRefresh() {
        NotificationCenter.default.post(name: refreshNotification, object: nil)
    }
}

struct AgentUsagePopover: View {
    @ObservedObject private var hub = UnifiedActivities.shared
    @ObservedObject private var nativeIsland = NativeDynamicIslandController.shared
    @ObservedObject private var apiUsage = AgentAPIUsageLedger.shared
    @ObservedObject private var deepSeek = DeepSeekBalanceStore.shared
    @ObservedObject private var membershipRegistry = AIAccountMembershipRegistry.shared
    @AppStorage(AgentUsageSelection.key) private var preferred = ""
    @AppStorage(AgentQuickReplySource.preferenceKey) private var quickReplySource = AgentQuickReplySource.current
    @Default(.appAppearance) private var appAppearance
    @Default(.harborPresentationMode) private var presentationMode
    @Default(.floatingDockEdge) private var floatingDockEdge
    @Environment(\.colorScheme) private var colorScheme
    /// Resolve the palette from the stored preference itself instead of waiting
    /// for `.preferredColorScheme` to round-trip through the presentation. That
    /// round-trip is what briefly painted dark text on the dark quota page.
    private var resolvedScheme: ColorScheme { appAppearance.colorScheme ?? colorScheme }
    private var palette: HarborPalette { HarborPalette(scheme: resolvedScheme) }
    private var apiEnabled: Bool { quickReplySource == .api }

    @Namespace private var quotaTabNamespace
    @State private var page: Page = .overview
    @State private var pageStep: Int = 1
    @ObservedObject private var quotaAccounts = AgentQuotaAccountStore.shared
    @AppStorage(AgentQuotaPreferences.key) private var enabledQuotaAgentsRaw = AgentQuotaPreferences.defaultIDs.joined(separator: ",")
    @State private var overviewAgentsExpanded = false
    @State private var inspectedTabID: String? = nil
    @State private var draggingPillID: String? = nil
    @State private var dragStartIndex: Int? = nil
    @State private var dragPillTranslationX: CGFloat = 0
    @State private var pillBarWidth: CGFloat = 310
    @State private var selectedWindowIndex: Int = 0
    @State private var heatmapMode: QuotaHeatmapMode = .daily
    @State private var isRefreshingUsage = false
    @State private var expandedAccountProvider: AgentProviderUsage? = nil
    @State private var quotaDetail: QuotaDetailKind? = nil
    @State private var showResetExpiryDetail = false
    @State private var activeCardCeremony: AIAccountCeremony? = nil
    @State private var ceremonyTiltY: Double = 0
    @State private var ceremonyTiltX: Double = 0
    @State private var ceremonyLiftScale: CGFloat = 1.0
    @State private var ceremonyGeneration: Int = 0
    @State private var manualProviderPlans: [String: String] = (
        UserDefaults.standard.dictionary(forKey: "notchHarbor.manualProviderPlans") as? [String: String]
    ) ?? [:]
    @AppStorage(PageMemory.pageKey) private var recentPage = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measured = false
    @State private var sample: MenuPowerSample?

    private enum PageMemory {
        static let pageKey = "agentUsageRecentPage"
    }

    private enum Page: String, CaseIterable {
        case overview, quota, power, face

        var title: LocalizedStringKey {
            switch self {
            case .overview: "总览"
            case .quota: "额度"
            case .power: "功率"
            case .face: "面容"
            }
        }

        var glyph: LucideGlyph {
            switch self {
            case .overview: .layoutGrid
            case .quota: .barChart3
            case .power: .zap
            case .face: .scanFace
            }
        }
    }

    var initialProvider: String? = nil
    var readMemoryApps: () async -> Data = { Data() }
    var readPowerApps: () async -> Data = { Data() }
    let openSettings: () -> Void

    private var effectivePreferred: String {
        if page == .quota, let inspectedTabID {
            return inspectedTabID
        }
        return preferred
    }

    private var selection: AgentUsageSelection {
        AgentUsageSelection.resolve(
            hub.agentUsage,
            preferred: effectivePreferred,
            active: hub.effectiveAutoQuotaSource,
            apiEnabled: apiEnabled,
            today: apiUsage.today
        )
    }

    private var activeProviderForQuota: AgentProviderUsage? {
        if case .provider(let provider) = selection {
            return provider
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            topNavigationBar
                .zIndex(1)

            ZStack(alignment: .topLeading) {
                pageContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .id(page)
                    .transition(pageTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .zIndex(2)
            .animation(reduceMotion ? nil : HarborMotion.glide, value: page)

            footerBar
        }
        .padding(11)
        .scaleEffect(expandedAccountProvider != nil ? 0.974 : 1.0, anchor: .center)
        .opacity(expandedAccountProvider != nil ? 0.80 : 1.0)
        .animation(reduceMotion ? nil : HarborMotion.glide, value: expandedAccountProvider != nil)
        .frame(width: 332, height: 632, alignment: .top)
        .background {
            let radius = CGFloat(Defaults[.liquidGlassCornerRadius])
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            ZStack {
                // 极低不透明度命中吸收层（约 1.3/255 肉眼不可见，彻底阻断 macOS 透明窗口点击穿透到后方应用）
                shape.fill(Color.black.opacity(0.005))
                HarborPopoverLiquidGlassBackground(scheme: resolvedScheme)
            }
            .contentShape(shape)
        }
        .contentShape(RoundedRectangle(cornerRadius: CGFloat(Defaults[.liquidGlassCornerRadius]), style: .continuous))
        .overlay { expandedAccountOverlay }
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(Defaults[.liquidGlassCornerRadius]), style: .continuous))
        .environment(\.colorScheme, resolvedScheme)
        .preferredColorScheme(appAppearance.colorScheme)
        .accessibilityIdentifier("agent-usage-details")
        .onAppear {
            if let pendingDetail = UserDefaults.standard.string(forKey: "harborQuotaPendingDetail") {
                // 供 deep link / 自动化截图直接落到下钻页，省掉一层坐标点击。
                UserDefaults.standard.removeObject(forKey: "harborQuotaPendingDetail")
                page = .quota
                quotaDetail = QuotaDetailKind(rawValue: pendingDetail)
            }
            if let initialProvider {
                inspectedTabID = initialProvider
                page = .quota
            } else if let remembered = Page(rawValue: recentPage) {
                // The panel is a workspace, not a transient popover: opening
                // it again should land exactly where the last visit ended.
                page = remembered
            } else {
                page = .overview
            }
            HarborMenuPopoverShortcut.dismissOverlayIfNeeded = {
                if expandedAccountProvider != nil {
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                        expandedAccountProvider = nil
                        activeCardCeremony = nil
                    }
                    return true
                }
                if quotaDetail != nil {
                    withAnimation(reduceMotion ? nil : HarborMotion.glide) {
                        quotaDetail = nil
                    }
                    return true
                }
                return false
            }
        }
        .onDisappear {
            HarborMenuPopoverShortcut.dismissOverlayIfNeeded = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: HarborMenuPopoverShortcut.selectTabNotification)) { note in
            guard let index = note.object as? Int, Page.allCases.indices.contains(index) else { return }
            switchTo(Page.allCases[index])
        }
        .onReceive(NotificationCenter.default.publisher(for: HarborMenuPopoverShortcut.stepTabNotification)) { note in
            guard let delta = note.object as? Int,
                  let current = Page.allCases.firstIndex(of: page) else { return }
            let count = Page.allCases.count
            let next = (current + delta + count) % count
            switchTo(Page.allCases[next])
        }
        .onReceive(NotificationCenter.default.publisher(for: HarborMenuPopoverShortcut.refreshNotification)) { _ in
            guard !isRefreshingUsage else { return }
            harborAnimate(HarborMotion.smooth) { isRefreshingUsage = true }
            hub.reloadAgentUsage()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(550))
                harborAnimate(HarborMotion.micro) { isRefreshingUsage = false }
            }
        }
        .onChange(of: inspectedTabID) { _, _ in
            selectedWindowIndex = 0
            expandedAccountProvider = nil
        }
        .task(id: "\(page.rawValue)|\(activeQuotaTabID)|\(resolvedScheme == .dark)") {
            guard page == .quota || page == .overview else { return }
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled else { return }
            let targetID = activeQuotaTabID
            guard !targetID.isEmpty, targetID != AgentUsageSelection.replyAPIID else { return }
            let provider = hub.agentUsage.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: targetID) })
                ?? quotaAccounts.synthesizedProvider(for: targetID)
            let tier = AIAccountCardTier.classify(provider: provider, tierTitle: accountTierTitle(for: provider))
            prewarmHoloCardAssets(brandID: provider.id, tier: tier, isDark: resolvedScheme == .dark)
        }
        .task(id: page == .overview || page == .power) {
            guard page == .overview || page == .power else { return }
            let telemetry = MenuPowerTelemetry.shared
            while !Task.isCancelled {
                let reading = await telemetry.read()
                guard !Task.isCancelled else { return }
                if sample != reading { sample = reading }
                if !measured { measured = true }
                let interval: Duration = page == .power ? .seconds(1) : .seconds(2)
                do { try await Task.sleep(for: interval) }
                catch { break }
            }
        }
    }

    private var topNavigationBar: some View {
        HarborSelectionTrack(items: Page.allCases, selection: page, height: 28, spacing: 2.5) {
            Capsule()
                .fill(palette.activeFill)
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
        } item: { destination in
            Button {
                switchTo(destination)
            } label: {
                HStack(spacing: 4) {
                    LucideIcon(glyph: destination.glyph, size: 12, strokeWidth: 1.75)
                    Text(destination.title)
                }
                .harborFont(11, weight: page == destination ? .semibold : .medium)
                .foregroundStyle(page == destination ? palette.primary : palette.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(HarborJellyButtonStyle())
            .accessibilityAddTraits(page == destination ? .isSelected : [])
            .accessibilityIdentifier("menu-harbor-tab-\(destination.rawValue)")
        }
        .padding(3)
        .background(
            Capsule()
                .fill(palette.subtleFill)
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
        )
    }

    private func switchTo(_ destination: Page) {
        guard destination != page else { return }
        expandedAccountProvider = nil
        let order = Page.allCases
        if let from = order.firstIndex(of: page),
           let to = order.firstIndex(of: destination) {
            pageStep = to > from ? 1 : -1
        }
        withAnimation(reduceMotion ? nil : HarborMotion.glide) { page = destination }
        remember(destination)
    }

    private func remember(_ destination: Page) {
        recentPage = destination.rawValue
    }

    private var pageTransition: AnyTransition {
        let step = CGFloat(pageStep)
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(x: step * 20))
                .combined(with: .scale(scale: 0.985, anchor: .top)),
            removal: .opacity
                .combined(with: .offset(x: -step * 12))
                .combined(with: .scale(scale: 0.992, anchor: .top))
        )
    }

    // MARK: - Pages

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .overview:
            overviewPage
        case .quota:
            quotaPage
        case .power:
            MenuPowerFlowDetail(sample: sample, measured: measured, readPowerApps: readPowerApps) { animateEntrance in
                MenuMemoryTrend(readApps: readMemoryApps, animateEntrance: animateEntrance)
            }
        case .face:
            MenuFacePane()
        }
    }

    // MARK: - Overview Page (总览 — 清晰 3 卡片层级)

    private var overviewPage: some View {
        let now = Date().timeIntervalSince1970
        let liveAgents = hub.activities.filter { $0.kind == "agent" && $0.expires > now }
        return VStack(alignment: .leading, spacing: 9) {
            // 1. Primary Agent Hero Card
            Button {
                if case .provider(let provider) = selection {
                    inspectedTabID = provider.id
                }
                switchTo(.quota)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        QuotaBrandSquareBadge(id: selectedBrandID, size: 22)
                        Text(overviewTitle(for: selection))
                            .harborFont(14, weight: .bold)
                            .foregroundStyle(palette.primary)
                        if case .provider(let provider) = selection,
                           let badge = accountTierTitle(for: provider), !badge.isEmpty {
                            Text(badge)
                                .harborFont(10.5, weight: .semibold)
                                .foregroundStyle(palette.tertiary)
                        }
                        Spacer(minLength: 4)
                        LucideIcon(glyph: .chevronRight, size: 12, strokeWidth: 1.75)
                            .foregroundStyle(palette.tertiary)
                    }

                    overviewQuotaBody(now: now)

                    if let featuredAgent = liveAgents.first {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(palette.emerald)
                                .frame(width: 5.5, height: 5.5)
                            Text(featuredAgent.sessionTitle ?? featuredAgent.title)
                                .harborFont(10, weight: .medium)
                                .foregroundStyle(palette.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(liveAgents.count > 1 ? "\(liveAgents.count) 个任务" : featuredAgent.detail)
                                .harborFont(9.5, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .harborLiquidGlassCard(radius: 15, emphasized: true)
                .contentShape(Rectangle())
            }
            .buttonStyle(HarborJellyButtonStyle())

            // 2. Native Dynamic Island Quick Control Card
            if nativeIsland.isSupportedInBuild {
                overviewNativeIslandCard
            }

            // 3. Unified All-Agents Glance Card
            overviewAgentsStrip(now: now)

            // 4. Unified System Power & Hardware Vitals Card
            OverviewSystemSummaryCard(sample: sample, measured: measured) {
                switchTo(.power)
            }

            Spacer(minLength: 0)
        }
        .animation(reduceMotion ? nil : HarborMotion.glide, value: presentationMode)
        .animation(reduceMotion ? nil : HarborMotion.glide, value: floatingDockEdge)
    }

    private var overviewNativeIslandCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(nativeIsland.isActivityActive ? palette.emerald : palette.tertiary)
                    .frame(width: 6, height: 6)
                    .animation(reduceMotion ? nil : HarborMotion.quick, value: nativeIsland.isActivityActive)
                Text("双岛与形态")
                    .harborFont(11, weight: .semibold)
                    .foregroundStyle(palette.primary)
                Text(nativeIsland.statusDescription)
                    .harborFont(9.5, weight: .medium)
                    .foregroundStyle(palette.tertiary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: nativeIsland.statusDescription)
                Spacer(minLength: 4)
                Button {
                    nativeIsland.sendTestAgentNotification()
                } label: {
                    Text("测通知")
                        .harborFont(9.5, weight: .semibold)
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(HarborJellyButtonStyle())
            }

            HStack(spacing: 6) {
                ForEach(HarborPresentationMode.allCases, id: \.rawValue) { mode in
                    let isSelected = presentationMode == mode
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                            presentationMode = mode
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode == .notch ? "dock.rectangle" : "sidebar.left")
                                .font(.system(size: 10, weight: .semibold))
                            Text(mode.displayName)
                                .harborFont(10, weight: isSelected ? .semibold : .medium)
                        }
                        .foregroundStyle(isSelected ? palette.primary : palette.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? palette.activeFill : palette.subtleFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(isSelected ? palette.primary.opacity(0.22) : palette.hairline, lineWidth: 0.7)
                                )
                        )
                        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: isSelected)
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                }
            }

            if presentationMode == .floatingDock {
                HStack(spacing: 4.5) {
                    ForEach(HarborFloatingDockEdge.allCases, id: \.rawValue) { edge in
                        let isSelected = floatingDockEdge == edge
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                                HarborFloatingDockController.shared.snap(to: edge)
                            }
                        } label: {
                            Text(edge.displayName)
                                .harborFont(9.5, weight: isSelected ? .semibold : .medium)
                                .foregroundStyle(isSelected ? palette.primary : palette.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelected ? palette.activeFill : palette.subtleFill)
                                )
                                .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86), value: isSelected)
                        }
                        .buttonStyle(HarborJellyButtonStyle())
                    }
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)).combined(with: .scale(scale: 0.97, anchor: .top)),
                        removal: .opacity.combined(with: .move(edge: .top))
                    )
                )
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .harborLiquidGlassCard(radius: 15)
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: presentationMode)
    }

    private func overviewAgentsStrip(now: Double) -> some View {
        let allItems = quotaPillItems
        let items = allItems
        let needsScroll = items.count > 6
        let colCount: Int = switch items.count {
        case ...1: 1
        case 2, 4: 2
        default: 3
        }
        let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: colCount)

        return VStack(alignment: .leading, spacing: 7) {
            Text("Agent 额度")
                .harborFont(11, weight: .semibold)
                .foregroundStyle(palette.secondary)

            if needsScroll {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(items) { item in
                            overviewAgentTile(item: item, selectedBrandID: selectedBrandID, now: now)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(height: 100)
                .scrollBounceBehavior(.basedOnSize)
            } else {
                LazyVGrid(columns: cols, spacing: 6) {
                    ForEach(items) { item in
                        overviewAgentTile(item: item, selectedBrandID: selectedBrandID, now: now)
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84), value: items.count)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .harborLiquidGlassCard(radius: 15)
    }

    @ViewBuilder
    private func overviewAgentTile(item: ProviderPillItem, selectedBrandID: String, now: Double) -> some View {
        let isCurrent = AgentProviderUsage.matchesProviderID(item.id, query: selectedBrandID)
        let reading = overviewCompactReading(for: item.id, now: now)
        Button {
            inspectedTabID = item.id
            switchTo(.quota)
        } label: {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 4.5) {
                    QuotaBrandCircleBadge(id: item.id, size: 14)
                    Text(item.shortTitle)
                        .harborFont(9.5, weight: isCurrent ? .semibold : .medium)
                        .foregroundStyle(isCurrent ? palette.primary : palette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(reading)
                    .harborFont(13, weight: .bold, design: .rounded)
                    .foregroundStyle(reading == "—" ? palette.tertiary : palette.primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isCurrent ? palette.activeFill : palette.subtleFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isCurrent ? palette.primary.opacity(0.22) : palette.hairline, lineWidth: 0.7)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HarborJellyButtonStyle())
    }

    private func overviewCompactReading(for id: String, now: Double) -> String {
        if id == AgentUsageSelection.replyAPIID {
            return apiUsage.today.map { "\($0.requests)次" } ?? "—"
        }
        if let provider = hub.agentUsage.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: id) }) {
            if let win = heroOrderedWindows(provider).first(where: { provider.isCurrent($0, at: now) }) {
                return "\(Int(win.remaining.rounded()))%"
            }
            if let bill = provider.billing, let balance = bill.balance {
                return AgentUsageSelection.amount(balance, bill.currencyCode)
            }
            if let tok = provider.localTokens30Days, tok > 0 {
                return compactTokens(tok)
            }
        }
        if let reading = quotaAccounts.readings[id.lowercased()] {
            if let balance = reading.balance {
                return AgentUsageSelection.amount(balance, reading.currencyCode)
            }
            return reading.statusText
        }
        if quotaAccounts.hasKey(for: id) {
            return "API"
        }
        return "—"
    }

    @ViewBuilder
    private func overviewQuotaBody(now: Double) -> some View {
        if unavailableQuotaProvider != nil {
            Text("暂无可用额度数据，点击前往配置")
                .harborFont(11, weight: .medium)
                .foregroundStyle(palette.secondary)
        } else {
            switch selection {
            case .provider(let provider) where provider.isGeminiDualPool && !provider.windows.isEmpty:
                geminiDualArcSummaryView(provider, now: now)
            case .provider(let provider):
                let windows = heroOrderedWindows(provider)
                if let primary = windows.first {
                    let current = provider.isCurrent(primary, at: now)
                    let rem = current ? primary.remaining : 0
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(current ? "\(Int(rem.rounded()))%" : "—")
                                .harborFont(24, weight: .bold, design: .rounded)
                                .foregroundStyle(palette.primary)
                                .monospacedDigit()
                            Text("\(windowTitle(primary, provider: provider))剩余")
                                .harborFont(10.5, weight: .medium)
                                .foregroundStyle(palette.secondary)
                            Spacer(minLength: 4)
                            if windows.count > 1 {
                                let sec = windows[1]
                                let secCur = provider.isCurrent(sec, at: now)
                                Text("\(sec.cycle) \(secCur ? "\(Int(sec.remaining.rounded()))%" : "—")")
                                    .harborFont(10, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(palette.subtleFill, in: Capsule())
                            } else {
                                QuotaResetCountdown(window: primary, palette: palette, compact: true)
                            }
                        }

                        emeraldQuotaBar(remaining: rem, height: 6)

                        if provider.tokens1Day != nil || provider.localTokens30Days != nil || provider.cost30DaysUSD != nil {
                            HStack(spacing: 8) {
                                overviewMiniStat("近 1 天", compactTokens(provider.tokens1Day))
                                overviewMiniStat("30 天 Tokens", compactTokens(provider.localTokens30Days))
                                if let cost30 = provider.cost30DaysUSD {
                                    overviewMiniStat("30 天估算", formatUSD(cost30, compact: true))
                                } else {
                                    overviewMiniStat("累计 Tokens", compactTokens(provider.tokensAllTime))
                                }
                            }
                            .padding(.top, 1)
                        }
                    }
                } else if let bill = provider.billing, let balance = bill.balance {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(AgentUsageSelection.amount(balance, bill.currencyCode))
                            .harborFont(22, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                        Text("可用余额")
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(palette.secondary)
                        Spacer()
                    }
                } else {
                    Text(provider.isAwaitingSync ? "正在同步实时额度…" : "暂无额度窗口")
                        .harborFont(11, weight: .medium)
                        .foregroundStyle(palette.secondary)
                }
            case .replyAPI(let today):
                HStack(spacing: 6) {
                    LucideIcon(glyph: .network, size: 14, strokeWidth: 1.75)
                        .foregroundStyle(palette.secondary)
                    Text(AgentUsageSelection.apiLabel(today))
                        .harborFont(13.5, weight: .semibold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                }
            case .unavailable:
                Text("暂无 Agent 用量记录")
                    .harborFont(11, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
        }
    }

    private func overviewMiniStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .harborFont(9, weight: .medium)
                .foregroundStyle(palette.tertiary)
            Text(value)
                .harborFont(12, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Quota Page (额度 — Slender Vertical Strip)

    private struct ProviderPillItem: Identifiable {
        let id: String
        let title: String
        let shortTitle: String
    }

    private func shortQuotaTitle(for id: String, fallback: String) -> String {
        if id == AgentUsageSelection.replyAPIID { return "API" }
        if let short = quotaAccounts.shortTitle(for: id), !short.isEmpty {
            return short
        }
        switch id.lowercased() {
        case "codex": return "Codex"
        case "antigravity": return "AGY"
        case "gemini": return "Gemini"
        case "claude": return "Claude"
        case "deepseek": return "DS"
        default: return fallback
        }
    }

    private var enabledQuotaIDs: [String] {
        AgentQuotaPreferences.enabledIDs(from: enabledQuotaAgentsRaw)
    }

    private var quotaPillItems: [ProviderPillItem] {
        var items: [ProviderPillItem] = []
        var seen = Set<String>()

        // 严格按用户启用的 Agent 列表与顺序展示（允许删减至最少 3 个，不再把已移除的内置 provider 强行回填）。
        for cid in enabledQuotaIDs {
            if let live = hub.agentUsage.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: cid) }) {
                if seen.insert(live.id).inserted {
                    let title = quotaDisplayName(for: live)
                    items.append(.init(id: live.id, title: title, shortTitle: shortQuotaTitle(for: live.id, fallback: title)))
                }
            } else if seen.insert(cid).inserted {
                let title = quotaAccounts.displayName(for: cid)
                items.append(.init(id: cid, title: title, shortTitle: shortQuotaTitle(for: cid, fallback: title)))
            }
        }
        if apiEnabled || apiUsage.today != nil {
            items.append(.init(id: AgentUsageSelection.replyAPIID, title: AgentUsageSelection.replyAPIName, shortTitle: "API"))
        }
        return items
    }

    /// 额度页里参与聚合（成本 / Token 下钻）的全部用量。
    private var quotaAnalyticsProviders: [AgentProviderUsage] {
        QuotaAnalyticsStore.enabled(enabledQuotaIDs, from: hub.agentUsage)
    }

    private var activeQuotaTabID: String {
        if let inspectedTabID, !inspectedTabID.isEmpty {
            return inspectedTabID
        }
        switch selection {
        case .provider(let provider):
            return provider.id
        case .replyAPI:
            return AgentUsageSelection.replyAPIID
        case .unavailable:
            return preferred
        }
    }

    private var quotaPage: some View {
        let now = Date().timeIntervalSince1970
        let detailTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .offset(x: 24).combined(with: .opacity).combined(with: .scale(scale: 0.985, anchor: .center)),
                removal: .offset(x: 16).combined(with: .opacity).combined(with: .scale(scale: 0.988, anchor: .center))
            )
        let mainTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .offset(x: -14).combined(with: .opacity).combined(with: .scale(scale: 0.985, anchor: .center)),
                removal: .offset(x: -10).combined(with: .opacity).combined(with: .scale(scale: 0.985, anchor: .center))
            )
        let tabTransition: AnyTransition = reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.985, anchor: .top)).combined(with: .offset(y: 4))

        return ZStack(alignment: .topLeading) {
            if let quotaDetail {
                ScrollView(.vertical, showsIndicators: false) {
                    detailPage(quotaDetail, now: now)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(quotaDetail)
                .transition(detailTransition)
            } else {
                VStack(alignment: .leading, spacing: quotaPillItems.count >= 5 ? 12 : 8) {
                    quotaPillBar
                        .zIndex(20)
                    ZStack(alignment: .topLeading) {
                        quotaDashboardBody(now: now)
                            .id(activeQuotaTabID)
                            .transition(tabTransition)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: activeQuotaTabID)
                    .zIndex(1)
                }
                .transition(mainTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: quotaDetail)
        .accessibilityIdentifier("menu-quota-detail")
    }

    @ViewBuilder
    private func detailPage(_ kind: QuotaDetailKind, now: Double) -> some View {
        let providers = quotaAnalyticsProviders
        let focusedID = activeQuotaTabID
        switch kind {
        case .cost:
            QuotaCostAnalyticsView(
                providers: providers,
                focusedProviderID: focusedID,
                palette: palette,
                scheme: resolvedScheme
            ) {
                withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                    quotaDetail = nil
                }
            }
        case .tokens:
            QuotaTokenAnalyticsView(
                providers: providers,
                focusedProviderID: focusedID,
                palette: palette,
                scheme: resolvedScheme
            ) {
                withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                    quotaDetail = nil
                }
            }
        }
    }

    /// 自适应 Agent 切换条：
    /// - 1 个：隐藏切换条
    /// - 2–4 个：等宽胶囊（图标 + 短名）
    /// - 5+ 个：macOS Dock 悬浮放大栏（鼠标划过平滑放大弹出并显示全称；7+ 时右侧附带液态玻璃快速跳转菜单）
    private func openAddAgentSettings() {
        AgentQuotaPreferences.pendingOpenAddSheet = true
        openSettings()
        NotificationCenter.default.post(name: .openAgentQuotaAddSheet, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            NotificationCenter.default.post(name: .openAgentQuotaAddSheet, object: nil)
        }
    }

    private func reorderQuotaAgent(fromID: String, toID: String) {
        guard fromID != toID,
              fromID != AgentUsageSelection.replyAPIID,
              toID != AgentUsageSelection.replyAPIID else { return }
        var ordered = quotaPillItems
            .map { AgentQuotaCatalog.canonicalID(for: $0.id) }
            .filter { $0 != AgentUsageSelection.replyAPIID }
        var seen = Set<String>()
        ordered = ordered.filter { !$0.isEmpty && seen.insert($0).inserted }
        let fromCanon = AgentQuotaCatalog.canonicalID(for: fromID)
        let toCanon = AgentQuotaCatalog.canonicalID(for: toID)
        guard let fromIdx = ordered.firstIndex(of: fromCanon),
              let toIdx = ordered.firstIndex(of: toCanon),
              fromIdx != toIdx else { return }
        let moved = ordered.remove(at: fromIdx)
        ordered.insert(moved, at: toIdx)
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
            enabledQuotaAgentsRaw = ordered.joined(separator: ",")
            AgentQuotaPreferences.setIDs(ordered)
        }
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func removeQuotaAgent(id: String) {
        let targetCanon = AgentQuotaCatalog.canonicalID(for: id)
        guard targetCanon != AgentUsageSelection.replyAPIID else { return }
        var ordered = AgentQuotaPreferences.enabledIDs(from: enabledQuotaAgentsRaw)
        guard ordered.count > AgentQuotaPreferences.minimumCount else { return }
        ordered.removeAll { AgentQuotaCatalog.canonicalID(for: $0) == targetCanon }
        guard ordered.count >= AgentQuotaPreferences.minimumCount else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82)) {
            enabledQuotaAgentsRaw = ordered.joined(separator: ",")
            AgentQuotaPreferences.setIDs(ordered)
            if AgentProviderUsage.matchesProviderID(activeQuotaTabID, query: targetCanon) {
                inspectedTabID = ordered.first
            }
            if !preferred.isEmpty && AgentProviderUsage.matchesProviderID(preferred, query: targetCanon) {
                preferred = ""
            }
        }
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    @ViewBuilder
    private var quotaPillBar: some View {
        let items = quotaPillItems
        if !items.isEmpty {
            let selectedID = activeQuotaTabID
            if items.count >= 5 {
                QuotaDockPillBar(
                    items: items.map { QuotaDockPillItem(id: $0.id, title: $0.title, shortTitle: $0.shortTitle) },
                    selectedID: selectedID,
                    palette: palette,
                    isDark: resolvedScheme == .dark,
                    reduceMotion: reduceMotion,
                    onSelect: { targetID in
                        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)) {
                            inspectedTabID = targetID
                        }
                    },
                    onReorder: { fromID, toID in
                        reorderQuotaAgent(fromID: fromID, toID: toID)
                    },
                    onAddAgent: openAddAgentSettings,
                    onRemoveAgent: { targetID in
                        removeQuotaAgent(id: targetID)
                    }
                )
            } else {
                HStack(spacing: 2) {
                    ForEach(items) { item in
                        quotaAgentPill(item, items: items, showsTitle: true, expandsFullWidth: true)
                    }
                    quotaAddAgentButton
                }
                .padding(3)
                .background(
                    Capsule()
                        .fill(palette.subtleFill)
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
                )
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { pillBarWidth = max(1, geo.size.width) }
                            .onChange(of: geo.size.width) { _, w in pillBarWidth = max(1, w) }
                    }
                }
                .coordinateSpace(name: "quota-pill-bar")
                .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84), value: items.map(\.id))
            }
        }
    }

    private var quotaAddAgentButton: some View {
        Button(action: openAddAgentSettings) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.secondary)
                .frame(width: 24, height: 24)
                .background(palette.activeFill.opacity(0.62), in: Circle())
                .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.7))
                .contentShape(Circle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .fixedSize()
        .help("添加更多 Agent")
        .accessibilityLabel("添加更多 Agent")
    }

    @ViewBuilder
    private func quotaAgentPill(_ item: ProviderPillItem, items: [ProviderPillItem], showsTitle: Bool, expandsFullWidth: Bool) -> some View {
        let selectedID = activeQuotaTabID
        let isSelected = AgentProviderUsage.matchesProviderID(item.id, query: selectedID)
        let isDragging = draggingPillID == item.id
        let canReorder = item.id != AgentUsageSelection.replyAPIID
        let reorderGesture = LongPressGesture(minimumDuration: 0.28)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("quota-pill-bar")))
            .onChanged { value in
                guard canReorder else { return }
                switch value {
                case .second(true, let drag):
                    if draggingPillID == nil {
                        draggingPillID = item.id
                        dragStartIndex = items.firstIndex(where: { $0.id == item.id })
                        if Defaults[.enableHaptics] {
                            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        }
                    }
                    guard draggingPillID == item.id,
                          let startIdx = dragStartIndex,
                          let curIdx = items.firstIndex(where: { $0.id == item.id }) else { return }
                    let slotWidth = max(44, (pillBarWidth - 32) / CGFloat(max(1, items.count)))
                    let rawDX = drag?.translation.width ?? 0
                    dragPillTranslationX = rawDX - CGFloat(curIdx - startIdx) * slotWidth
                    let step = Int((rawDX / slotWidth).rounded())
                    let targetIdx = min(items.count - 1, max(0, startIdx + step))
                    if targetIdx != curIdx, items[targetIdx].id != AgentUsageSelection.replyAPIID {
                        reorderQuotaAgent(fromID: item.id, toID: items[targetIdx].id)
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    draggingPillID = nil
                    dragStartIndex = nil
                    dragPillTranslationX = 0
                }
            }

        Button {
            guard draggingPillID == nil, !isSelected else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)) {
                inspectedTabID = item.id
            }
        } label: {
            HStack(spacing: 3.5) {
                QuotaBrandCircleBadge(id: item.id, size: 13.5)
                if showsTitle {
                    Text(item.shortTitle)
                        .harborFont(9.5, weight: isSelected || isDragging ? .semibold : .medium)
                        .foregroundStyle(isSelected || isDragging ? palette.primary : palette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .transition(.opacity.combined(with: .scale(scale: 0.86, anchor: .leading)))
                }
            }
            .padding(.horizontal, showsTitle ? (expandsFullWidth ? 5 : 10) : 0)
            .frame(maxWidth: expandsFullWidth ? .infinity : nil, minHeight: 28)
            .frame(width: showsTitle ? nil : 28)
            .background {
                if isSelected || isDragging {
                    Capsule()
                        .fill(isDragging ? palette.activeFill.opacity(0.95) : palette.activeFill)
                        .overlay(Capsule().strokeBorder(isDragging ? palette.primary.opacity(0.32) : palette.hairline, lineWidth: isDragging ? 1.0 : 0.8))
                        .matchedGeometryEffect(id: isSelected && !isDragging ? "quota-agent-pill" : "quota-drag-\(item.id)", in: quotaTabNamespace)
                }
            }
            .scaleEffect(isDragging ? 1.06 : 1.0)
            .shadow(color: isDragging ? Color.black.opacity(resolvedScheme == .dark ? 0.42 : 0.16) : .clear, radius: isDragging ? 8 : 0, y: isDragging ? 3 : 0)
            .offset(x: isDragging ? dragPillTranslationX : 0)
            .contentShape(Capsule())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .simultaneousGesture(reorderGesture)
        .contextMenu {
            if canReorder && items.filter({ $0.id != AgentUsageSelection.replyAPIID }).count > AgentQuotaPreferences.minimumCount {
                Button(role: .destructive) {
                    removeQuotaAgent(id: item.id)
                } label: {
                    Label("移除 \(item.title)", systemImage: "trash")
                }
            }
        }
        .zIndex(isDragging ? 30 : (isSelected ? 5 : 1))
        .help(canReorder ? "\(item.title)（长按拖动可调整顺序）" : item.title)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }


    @ViewBuilder
    private func quotaDashboardBody(now: Double) -> some View {
        let targetID = activeQuotaTabID
        if targetID == AgentUsageSelection.replyAPIID {
            replyAPIDashboard(apiUsage.today)
        } else if let missingID = unavailableQuotaProvider {
            unavailableProviderView(id: missingID)
        } else if let live = hub.agentUsage.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: targetID) }) {
            providerDashboard(live, now: now)
        } else if !targetID.isEmpty {
            providerDashboard(quotaAccounts.synthesizedProvider(for: targetID), now: now)
        } else {
            switch selection {
            case .provider(let provider):
                providerDashboard(provider, now: now)
            case .replyAPI(let today):
                replyAPIDashboard(today)
            case .unavailable:
                providerDashboard(quotaAccounts.synthesizedProvider(for: "codex"), now: now)
            }
        }
    }

    private func providerDashboard(_ provider: AgentProviderUsage, now: Double) -> some View {
        let windows = heroOrderedWindows(provider)
        let safeIdx = windows.indices.contains(selectedWindowIndex) ? selectedWindowIndex : 0
        let featuredWindow = windows.isEmpty ? nil : windows[safeIdx]
        let isPinned = !preferred.isEmpty && AgentProviderUsage.matchesProviderID(provider.id, query: preferred)

        return VStack(alignment: .leading, spacing: 8) {
            // 1. Provider Brand Header + Morphicons Pin Toggle
            HStack(spacing: 7) {
                QuotaBrandSquareBadge(id: provider.id, size: 21)
                Text(quotaDisplayName(for: provider))
                    .harborFont(14.5, weight: .bold)
                    .foregroundStyle(palette.primary)

                Spacer(minLength: 6)

                if isPinned || !provider.isAwaitingSync {
                    Button {
                        if isPinned {
                            preferred = ""
                        } else {
                            preferred = provider.id
                            UserDefaults.standard.set(HarborMenuMetric.quota.rawValue, forKey: HarborMenuMetric.key)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            HarborMorphToggleIcon(
                                isActive: isPinned,
                                from: HarborMorphToggleIcon.pinOutline,
                                to: HarborMorphToggleIcon.pinActiveOutline,
                                size: 11,
                                strokeWidth: 1.75
                            )
                            Text(isPinned ? "已固定菜单栏" : "自动跟随变动")
                                .harborFont(9.5, weight: isPinned ? .semibold : .medium)
                        }
                        .foregroundStyle(isPinned ? palette.primary : palette.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(isPinned ? palette.activeFill : palette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                    .help(isPinned ? "点击取消固定，恢复每 5 分钟自动切换最近变动的 Agent" : "每 5 分钟自动切换到最近额度变动的 Agent；点击可固定此项")
                }
            }

            // 2. Full-Width Quota Hero Card (fits slender vertical strip cleanly)
            quotaLeftColumn(provider: provider, windows: windows, featured: featuredWindow, activeIndex: safeIdx, now: now)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .harborLiquidGlassCard(radius: 15, emphasized: true)

            // 3. Compact Horizontal Account Strip
            accountCard(for: provider, windows: windows, now: now)

            // 4. Cost Estimation + 22-Day Vertical Spark-Bars (click card to expand Agent HUD window)
            costEstimationSection(for: provider, now: now)
                .padding(10)
                .harborLiquidGlassCard(radius: 15)
                .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .onHover { hovering in
                    if hovering {
                        QuotaAnalyticsHUDWindowController.shared.prewarmIfNeeded(focusedProviderID: provider.id)
                    }
                }
                .onTapGesture {
                    QuotaAnalyticsHUDWindowController.shared.present(
                        focusedProviderID: provider.id,
                        initialFocus: .cost,
                        scheme: resolvedScheme
                    )
                }
                .help("点击展开大屏详细统计页")

            // 5. Token Activity Heatmap (click card to expand Agent HUD window)
            tokenActivitySection(for: provider)
                .padding(10)
                .harborLiquidGlassCard(radius: 15)
                .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .onHover { hovering in
                    if hovering {
                        QuotaAnalyticsHUDWindowController.shared.prewarmIfNeeded(focusedProviderID: provider.id)
                    }
                }
                .onTapGesture {
                    QuotaAnalyticsHUDWindowController.shared.present(
                        focusedProviderID: provider.id,
                        initialFocus: .tokens,
                        scheme: resolvedScheme
                    )
                }
                .help("点击展开大屏详细统计页")
        }
    }

    @ViewBuilder
    private func quotaLeftColumn(
        provider: AgentProviderUsage,
        windows: [AgentUsageWindow],
        featured: AgentUsageWindow?,
        activeIndex: Int,
        now: Double
    ) -> some View {
        let isAPIProvider = provider.id == "deepseek"
            || provider.billing != nil
            || (provider.windows.isEmpty && accountTierTitle(for: provider) == "API 计费")

        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                if let featured {
                    let current = provider.isCurrent(featured, at: now)
                    let rem = current ? min(100, max(0, featured.remaining)) : 0
                    let used = current ? min(100, max(0, featured.usedPercent)) : 0

                    // Window label + secondary window switcher + reset countdown
                    HStack(spacing: 6) {
                        Text(windowTitle(featured, provider: provider))
                            .harborFont(12, weight: .semibold)
                            .foregroundStyle(palette.primary)
                            .lineLimit(1)

                        if windows.count > 1 {
                            Menu {
                                ForEach(Array(windows.enumerated()), id: \.offset) { idx, win in
                                    Button {
                                        harborAnimate(HarborMotion.quick) { selectedWindowIndex = idx }
                                    } label: {
                                        let winRem = provider.isCurrent(win, at: now) ? "\(Int(win.remaining.rounded()))%" : "—"
                                        Text("\(windowTitle(win, provider: provider))（剩余 \(winRem)）")
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(secondaryWindowBadge(windows: windows, excluding: activeIndex, provider: provider, now: now))
                                        .harborFont(9.5, weight: .semibold, design: .rounded)
                                        .monospacedDigit()
                                    LucideIcon(glyph: .chevronsUpDown, size: 9, strokeWidth: 1.75)
                                }
                                .foregroundStyle(palette.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.subtleFill, in: Capsule())
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }

                        Spacer(minLength: 4)

                        QuotaResetCountdown(window: featured, palette: palette)
                    }

                    // Giant remaining % + used %
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(current ? "\(Int(rem.rounded()))%" : "—")
                            .harborFont(28, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                        Text("剩余")
                            .harborFont(11, weight: .medium)
                            .foregroundStyle(palette.secondary)
                        Spacer(minLength: 4)
                        Text(current ? "已用 \(Int(used.rounded()))%" : "等待刷新")
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(palette.secondary)
                            .monospacedDigit()
                    }

                    emeraldQuotaBar(remaining: rem, height: 6.5)

                    if provider.isGeminiDualPool {
                        let levels = provider.geminiDualArcLevels(at: now)
                        if levels.hasClaudeGPTPool {
                            let cRem = levels.innerMinorClaudeGPT ?? levels.outerMinorClaudeGPT ?? 0
                            HStack(spacing: 6) {
                                Circle().fill(palette.amber).frame(width: 5.5, height: 5.5)
                                Text("Claude / GPT 池")
                                    .harborFont(10, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                                Spacer()
                                Text("剩余 \(Int(cRem.rounded()))%")
                                    .harborFont(10.5, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                            }
                            .padding(.top, 1)
                        }
                    }
                } else if let bill = provider.billing, let balance = bill.balance {
                    let isLowBalance = balance < 5
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text("API 账户余额")
                                .harborFont(12, weight: .semibold)
                                .foregroundStyle(palette.primary)
                            Spacer(minLength: 4)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(isLowBalance ? palette.amber : palette.emerald)
                                    .frame(width: 5, height: 5)
                                Text(provider.id == "deepseek" ? deepSeek.status : "实时账单")
                                    .harborFont(9.5, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.6))
                        }

                        Spacer(minLength: 6)

                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(AgentUsageSelection.amount(balance, bill.currencyCode))
                                .harborFont(30, weight: .bold, design: .rounded)
                                .foregroundStyle(palette.primary)
                                .monospacedDigit()
                            Text("可用余额")
                                .harborFont(11, weight: .medium)
                                .foregroundStyle(palette.secondary)
                            Spacer(minLength: 4)
                            if let used = bill.used {
                                Text("已用 \(AgentUsageSelection.amount(used, bill.currencyCode))")
                                    .harborFont(10.5, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                                    .monospacedDigit()
                            } else {
                                Text(isLowBalance ? "余额偏低" : "按量计费")
                                    .harborFont(10, weight: .medium)
                                    .foregroundStyle(isLowBalance ? palette.amber : palette.tertiary)
                            }
                        }

                        Spacer(minLength: 6)

                        Rectangle()
                            .fill(palette.hairline.opacity(0.65))
                            .frame(height: 0.5)
                    }
                    .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                } else if provider.isAwaitingSync && provider.id != "deepseek" {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            HarborAnimatedSignalBadge(glyph: .barChart3, tint: palette.secondary, size: 22, isSearching: true)
                            Text("正在读取实时额度…")
                                .harborFont(11.5, weight: .semibold)
                                .foregroundStyle(palette.secondary)
                            Spacer(minLength: 4)
                            HarborShimmerBlock(cornerRadius: 4)
                                .frame(width: 46, height: 11)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            HarborShimmerBlock(cornerRadius: 7)
                                .frame(width: 72, height: 26)
                            Spacer(minLength: 4)
                            HarborShimmerBlock(cornerRadius: 4)
                                .frame(width: 50, height: 12)
                        }
                        HarborShimmerBlock(cornerRadius: 3.5)
                            .frame(height: 6.5)
                    }
                    .transition(.opacity)
                } else if isAPIProvider {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text("API 账户余额")
                                .harborFont(12, weight: .semibold)
                                .foregroundStyle(palette.primary)
                            Spacer(minLength: 4)
                            if provider.id == "deepseek" {
                                HStack(spacing: 5) {
                                    if deepSeek.hasKey {
                                        Button {
                                            if Defaults[.enableHaptics] {
                                                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                                            }
                                            deepSeek.restart()
                                        } label: {
                                            HStack(spacing: 4) {
                                                if deepSeek.isLoading {
                                                    ProgressView()
                                                        .controlSize(.mini)
                                                        .scaleEffect(0.75)
                                                }
                                                Text(deepSeek.isLoading ? "查询中" : "查询余额")
                                                    .harborFont(9.5, weight: .semibold)
                                            }
                                            .foregroundStyle(palette.primary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(palette.activeFill, in: Capsule())
                                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                        }
                                        .buttonStyle(HarborJellyButtonStyle())
                                        .disabled(deepSeek.isLoading)
                                        Button("设置", action: openSettings)
                                            .buttonStyle(HarborJellyButtonStyle())
                                            .harborFont(9.5, weight: .medium)
                                            .foregroundStyle(palette.secondary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(palette.subtleFill, in: Capsule())
                                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                    } else {
                                        Button(action: openSettings) {
                                            HStack(spacing: 4) {
                                                Image(systemName: "key.fill")
                                                    .font(.system(size: 9, weight: .semibold))
                                                Text("配置密钥")
                                                    .harborFont(9.5, weight: .semibold)
                                            }
                                            .foregroundStyle(palette.primary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(palette.activeFill, in: Capsule())
                                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                        }
                                        .buttonStyle(HarborJellyButtonStyle())
                                    }
                                }
                            } else {
                                Button {
                                    guard !isRefreshingUsage else { return }
                                    if Defaults[.enableHaptics] {
                                        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                                    }
                                    harborAnimate(HarborMotion.smooth) { isRefreshingUsage = true }
                                    hub.reloadAgentUsage()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                        harborAnimate(HarborMotion.micro) { isRefreshingUsage = false }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        LucideIcon(glyph: .refreshCw, size: 9.5, strokeWidth: 1.75)
                                            .rotationEffect(.degrees(isRefreshingUsage ? 360 : 0))
                                            .animation(
                                                isRefreshingUsage && !reduceMotion
                                                    ? .linear(duration: 0.75).repeatForever(autoreverses: false)
                                                    : .default,
                                                value: isRefreshingUsage
                                            )
                                        Text(isRefreshingUsage ? "查询中" : "刷新余额")
                                            .harborFont(9.5, weight: .semibold)
                                    }
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(palette.activeFill, in: Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                }
                                .buttonStyle(HarborJellyButtonStyle())
                                .disabled(isRefreshingUsage)
                            }
                        }

                        Spacer(minLength: 6)

                        let isQueryingBalance = (provider.id == "deepseek" && deepSeek.isLoading) || isRefreshingUsage
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if isQueryingBalance {
                                HStack(spacing: 6) {
                                    QuotaQueryPulseDots(tint: QuotaBrandInk.color(for: provider.id))
                                    Text("查询中…")
                                        .harborFont(18, weight: .semibold, design: .rounded)
                                        .foregroundStyle(palette.secondary)
                                }
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            } else {
                                Text("—")
                                    .harborFont(30, weight: .bold, design: .rounded)
                                    .foregroundStyle(palette.secondary)
                                    .monospacedDigit()
                                Text(provider.id == "deepseek"
                                     ? (deepSeek.hasKey ? "待查询余额" : "未配置 API 密钥")
                                     : "待查询余额")
                                    .harborFont(11, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text("按量计费")
                                .harborFont(10, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                        }
                        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84), value: isQueryingBalance)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: deepSeek.status)

                        Spacer(minLength: 6)

                        Rectangle()
                            .fill(palette.hairline.opacity(0.65))
                            .frame(height: 0.5)
                    }
                    .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            HarborAnimatedSignalBadge(
                                glyph: .circleDashed,
                                tint: palette.secondary,
                                size: 24,
                                isSearching: false
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text("暂未读取到实时额度")
                                    .harborFont(11.5, weight: .semibold)
                                    .foregroundStyle(palette.primary)
                                Text("可授权读取或稍后重试")
                                    .harborFont(9, weight: .medium)
                                    .foregroundStyle(palette.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if provider.id == "antigravity" || provider.id == "gemini" {
                                Button {
                                    if provider.id == "antigravity" {
                                        AgentGoogleAuthHelper.authorizeAntigravity()
                                    } else {
                                        AgentGoogleAuthHelper.authorizeGemini()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "person.badge.key.fill")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text("登录授权")
                                            .harborFont(9.5, weight: .semibold)
                                    }
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(palette.activeFill, in: Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                }
                                .buttonStyle(HarborJellyButtonStyle())
                            } else {
                                Button {
                                    hub.reloadAgentUsage()
                                } label: {
                                    HStack(spacing: 3.5) {
                                        LucideIcon(glyph: .refreshCw, size: 9.5, strokeWidth: 1.75)
                                        Text("重试")
                                            .harborFont(9.5, weight: .semibold)
                                    }
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(palette.activeFill, in: Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                                }
                                .buttonStyle(HarborJellyButtonStyle())
                            }
                        }
                        emeraldQuotaBar(remaining: 0, height: 6.5)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)

            // 3-Column Token Readout
            let hasTokenData = (provider.tokensAllTime ?? 0) > 0
                || (provider.localTokens30Days ?? 0) > 0
                || (provider.tokens1Day ?? 0) > 0
                || !(provider.dailyActivity ?? []).isEmpty
            if provider.isAwaitingSync && !hasTokenData && provider.id != "deepseek" {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 4) {
                            HarborShimmerBlock(cornerRadius: 3)
                                .frame(width: 52, height: 9)
                            HarborShimmerBlock(cornerRadius: 4)
                                .frame(width: 44, height: 14)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 3)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    tokenMetricColumn(title: "近 1 天 Tokens", value: hasTokenData ? compactTokens(provider.tokens1Day) : "暂无数据")
                    tokenMetricColumn(title: "30 天 Tokens", value: hasTokenData ? compactTokens(provider.localTokens30Days) : "暂无数据")
                    tokenMetricColumn(title: "累计 Tokens", value: hasTokenData ? compactTokens(provider.tokensAllTime ?? provider.localTokens30Days) : "暂无数据")
                }
                .padding(.top, 3)
            }
        }
    }

    private func tokenMetricColumn(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .harborFont(9.5, weight: .medium)
                .foregroundStyle(palette.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .harborFont(14, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accountCard(for provider: AgentProviderUsage, windows: [AgentUsageWindow], now: Double) -> some View {
        let rawTier = accountTierTitle(for: provider)
        let cardTier = AIAccountCardTier.classify(provider: provider, tierTitle: rawTier)
        let isConnectedWithoutTier = cardTier == .locked && (!provider.windows.isEmpty || provider.accountEmail != nil || provider.accountName != nil)
        let tierLabel = cardTier == .locked ? (isConnectedWithoutTier ? "选择方案" : "待解锁") : (rawTier ?? "—")
        let pendingBadge = membershipRegistry.pendingCeremonyBadge(for: provider, tierTitle: rawTier)
        let isBalanceOnly = provider.billing?.balance != nil && provider.windows.isEmpty
        let creditsText: String? = {
            if isBalanceOnly { return "正常" }
            if let credits = provider.creditsRemaining, credits > 0 {
                return credits == floor(credits)
                    ? "\(Int(credits))"
                    : credits.formatted(.number.precision(.fractionLength(0...2)))
            }
            return nil
        }()
        let resetsText = provider.resetCount.map { "\($0)次" }

        return Button {
            let ceremony = membershipRegistry.evaluate(
                provider: provider,
                displayName: quotaDisplayName(for: provider),
                tierLabel: tierLabel
            )
            showResetExpiryDetail = false
            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84)) {
                expandedAccountProvider = provider
            }
            if let ceremony {
                triggerCardCeremony(ceremony)
            }
        } label: {
            HoloFloatAccountCard(brandID: provider.id, tier: cardTier) {
                HStack(spacing: 10) {
                    QuotaMetallicMiniCard(id: provider.id, tier: cardTier)

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 5) {
                            Text("账户方案")
                                .harborFont(8.5, weight: .semibold)
                                .foregroundStyle(palette.tertiary)
                                .tracking(0.4)
                            if let pendingBadge {
                                Text(pendingBadge)
                                    .harborFont(7.5, weight: .bold)
                                    .foregroundStyle(cardTier.badgeInkColor)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1)
                                    .background(cardTier.badgeAccentGradient, in: Capsule())
                            } else if cardTier != .locked {
                                Text(cardTier.editionTag)
                                    .harborFont(7.0, weight: .bold, design: .rounded)
                                    .tracking(0.5)
                                    .foregroundStyle(cardTier.badgeInkColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(cardTier.badgeAccentGradient, in: Capsule())
                            }
                        }
                        HStack(spacing: 4.5) {
                            if cardTier == .locked {
                                Image(systemName: isConnectedWithoutTier ? "sparkles" : "lock.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(isConnectedWithoutTier ? palette.secondary : palette.tertiary)
                            }
                            Text(tierLabel)
                                .harborFont(15.5, weight: .bold, design: .rounded)
                                .foregroundStyle(cardTier == .locked ? palette.secondary : palette.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }

                    Spacer(minLength: 4)

                    if let creditsText {
                        VStack(alignment: .trailing, spacing: 1.5) {
                            Text(isBalanceOnly ? "状态" : "积分")
                                .harborFont(8.5, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                            Text(creditsText)
                                .harborFont(11.5, weight: .bold, design: .rounded)
                                .foregroundStyle(palette.primary)
                                .monospacedDigit()
                        }
                    }

                    if let resetsText {
                        VStack(alignment: .trailing, spacing: 1.5) {
                            Text("剩余重置")
                                .harborFont(8.5, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                            Text(resetsText)
                                .harborFont(11.5, weight: .bold, design: .rounded)
                                .foregroundStyle(palette.primary)
                                .monospacedDigit()
                        }
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(cardTier.accentTextColor(isDark: resolvedScheme == .dark).opacity(0.82))
                        .frame(width: 18, height: 18)
                        .background(Color.primary.opacity(resolvedScheme == .dark ? 0.08 : 0.05), in: Circle())
                        .overlay(Circle().strokeBorder(cardTier.accentGlow.opacity(0.28), lineWidth: 0.65))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                prewarmHoloCardAssets(brandID: provider.id, tier: cardTier, isDark: resolvedScheme == .dark)
            }
        }
        .accessibilityLabel(cardTier == .locked ? (isConnectedWithoutTier ? "选择或解锁会员方案" : "展开待解锁会员卡片") : "展开完整会员卡片")
        .zIndex(2)
    }

    private func prewarmHoloCardAssets(brandID: String, tier: AIAccountCardTier, isDark: Bool) {
        _ = HoloCardTierPatternImageCache.image(tier: tier, isDark: isDark, isBackFace: false)
        _ = HoloCardTierPatternImageCache.image(tier: tier, isDark: isDark, isBackFace: true)
        _ = CardMascotMetaStore.meta(for: brandID)
    }

    private func triggerCardCeremony(_ ceremony: AIAccountCeremony) {
        ceremonyGeneration += 1
        let gen = ceremonyGeneration
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
            activeCardCeremony = ceremony
        }
        if !reduceMotion {
            // Smooth continuous glint tilt from current rest pose (no pre-animation snap/jitter)
            withAnimation(.spring(response: 0.48, dampingFraction: 0.82)) {
                ceremonyTiltY = 7.5
                ceremonyTiltX = -2.5
                ceremonyLiftScale = 1.022
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(420))
                guard ceremonyGeneration == gen else { return }
                withAnimation(.spring(response: 0.68, dampingFraction: 0.86)) {
                    ceremonyTiltY = 0
                    ceremonyTiltX = 0
                    ceremonyLiftScale = 1.0
                }
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2400))
            guard ceremonyGeneration == gen else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.40)) {
                activeCardCeremony = nil
            }
        }
    }

    @ViewBuilder
    private var expandedAccountOverlay: some View {
        if let provider = expandedAccountProvider {
            let now = Date().timeIntervalSince1970
            let rawTier = accountTierTitle(for: provider)
            let cardTier = AIAccountCardTier.classify(provider: provider, tierTitle: rawTier)
            let isConnectedWithoutTier = cardTier == .locked && (!provider.windows.isEmpty || provider.accountEmail != nil || provider.accountName != nil)
            let tierLabel = cardTier == .locked ? (isConnectedWithoutTier ? "选择方案" : "待解锁") : (rawTier ?? "—")
            let showsManualSelector = provider.planName == nil && provider.id != "deepseek"
            let overlayRadius = CGFloat(Defaults[.liquidGlassCornerRadius])
            ZStack {
                Button {
                    withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                        expandedAccountProvider = nil
                        activeCardCeremony = nil
                    }
                } label: {
                    RoundedRectangle(cornerRadius: overlayRadius, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: resolvedScheme == .dark
                                    ? [Color.black.opacity(0.84), Color.black.opacity(0.68)]
                                    : [Color.black.opacity(0.10), Color.black.opacity(0.05)],
                                center: .center,
                                startRadius: 30,
                                endRadius: 340
                            )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .zIndex(0)

                if let ceremony = activeCardCeremony, !reduceMotion {
                    HoloCardCelebrationBurst(tier: ceremony.tier, isUpgrade: ceremony.isUpgrade, token: ceremonyGeneration)
                        .allowsHitTesting(false)
                        .zIndex(1)
                }

                VStack(spacing: 14) {
                    if let ceremony = activeCardCeremony {
                        HoloCardCeremonyBanner(ceremony: ceremony, isDark: resolvedScheme == .dark)
                            .transition(
                                .asymmetric(
                                    insertion: .opacity.combined(with: .move(edge: .top)).combined(with: .scale(scale: 0.94)),
                                    removal: .opacity.combined(with: .scale(scale: 0.96))
                                )
                            )
                    }

                    expandedAccountCardView(for: provider, tier: cardTier, tierLabel: tierLabel, now: now)
                        .frame(width: 292, height: 202)

                    if showsManualSelector {
                        manualTierSelectorStrip(for: provider)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .zIndex(2)
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.90))
                            .combined(with: .offset(y: 16)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.93))
                            .combined(with: .offset(y: 8))
                    )
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(expandedAccountProvider != nil)
            .transition(.opacity)
            .zIndex(50)
        }
    }

    private func currentMonthTokens(for provider: AgentProviderUsage, now: Double) -> Int? {
        guard let activity = provider.dailyActivity, !activity.isEmpty else { return nil }
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: Date(timeIntervalSince1970: now))
        guard let year = comps.year, let month = comps.month else { return nil }
        let prefix = String(format: "%04d-%02d-", year, month)
        var hasCurrentMonthActivity = false
        let sum = activity.reduce(0) { acc, pt in
            guard pt.dayKey.hasPrefix(prefix) else { return acc }
            hasCurrentMonthActivity = true
            return acc + pt.tokens
        }
        return hasCurrentMonthActivity ? sum : nil
    }

    private func expandedAccountCardView(
        for provider: AgentProviderUsage,
        tier: AIAccountCardTier,
        tierLabel: String,
        now: Double
    ) -> some View {
        let record = membershipRegistry.record(for: provider, tier: tier, tierLabel: tierLabel)
        let sheenToken = activeCardCeremony != nil ? ceremonyGeneration : 0
        let isLocked = tier == .locked
        let isPinned = !preferred.isEmpty && AgentProviderUsage.matchesProviderID(provider.id, query: preferred)
        let isBalanceOnly = provider.billing?.balance != nil && provider.windows.isEmpty
        let balanceText: String? = {
            guard let bill = provider.billing, let balance = bill.balance else { return nil }
            return AgentUsageSelection.amount(balance, bill.currencyCode)
        }()
        let monthlyTokens = currentMonthTokens(for: provider, now: now)
        let monthlyLabel = "本月用量"
        let monthlyValue: String = {
            if let monthlyTokens {
                return compactTokens(monthlyTokens) + " Tokens"
            }
            return isLocked ? "待同步" : "暂无记录"
        }()
        let resetsText = provider.resetCount.map { "\($0) 次" }

        let holderName: String = {
            if let remote = provider.accountName?.trimmingCharacters(in: .whitespacesAndNewlines), !remote.isEmpty {
                return remote
            }
            let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
            if !full.isEmpty { return full }
            let short = NSUserName().trimmingCharacters(in: .whitespacesAndNewlines)
            return short.isEmpty ? "Member" : short
        }()
        let identitySubtitle: String = {
            if let email = provider.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return email
            }
            return isLocked ? "待解锁" : tierLabel
        }()

        return HoloFlippableAccountCard(
            brandID: provider.id,
            tier: tier,
            dailyActivity: isLocked ? [] : (provider.dailyActivity ?? []),
            sheenToken: sheenToken,
            ceremonyTiltX: ceremonyTiltX,
            ceremonyTiltY: ceremonyTiltY,
            isCeremonyActive: activeCardCeremony != nil,
            contentSignature: "\(isLocked)|\(isPinned)|\(provider.isAwaitingSync)|\(tierLabel)|\(balanceText ?? "")|\(monthlyValue)|\(resetsText ?? "")|\(showResetExpiryDetail)|\(holderName)|\(identitySubtitle)|\(provider.accountAvatarURL ?? "")|\(record.serial)",
            frontContent: { parallax in
                VStack(alignment: .leading, spacing: 14) {
                    // 1. Header: Brand Badge + Name + Edition Pill + Chip / Lock Emblem
                    HStack(alignment: .center, spacing: 9) {
                        QuotaBrandSquareBadge(id: provider.id, size: 28)
                            .opacity(isLocked ? 0.82 : 1.0)
                            .offset(x: parallax.width * 0.40, y: parallax.height * 0.40)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(quotaDisplayName(for: provider))
                                    .harborFont(15, weight: .bold)
                                    .foregroundStyle(palette.primary)
                                    .lineLimit(1)
                                Text(tier.editionTag)
                                    .harborFont(7.5, weight: .bold, design: .rounded)
                                    .tracking(0.6)
                                    .foregroundStyle(tier.badgeInkColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(tier.badgeAccentGradient, in: Capsule())
                            }
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(isLocked ? palette.tertiary : (provider.isAwaitingSync ? palette.amber : palette.emerald))
                                    .frame(width: 5, height: 5)
                                Text(isLocked ? "待读取会员方案" : (isPinned ? "已固定菜单栏" : (provider.isAwaitingSync ? "同步中" : "实时同步")))
                                    .harborFont(9, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                            }
                        }

                        Spacer(minLength: 4)

                        if isLocked {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(resolvedScheme == .dark ? 0.08 : 0.06))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.7)
                                    )
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.secondary)
                            }
                            .frame(width: 30, height: 22)
                            .offset(x: parallax.width * 0.35, y: parallax.height * 0.35)
                        } else {
                            HoloCardMetallicChip(isDark: resolvedScheme == .dark, tier: tier)
                                .offset(x: parallax.width * 0.35, y: parallax.height * 0.35)
                        }
                    }

                    // 2. Hero Readout
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isBalanceOnly ? "API 可用余额" : "账户方案")
                            .harborFont(9.5, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                        Text(isBalanceOnly ? (balanceText ?? "—") : tierLabel)
                            .harborFont(30, weight: .bold, design: .rounded)
                            .foregroundStyle(isLocked ? palette.secondary : palette.primary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .offset(x: parallax.width * 0.55, y: parallax.height * 0.45)

                    Spacer(minLength: 10)

                    // 3. Bottom Readout
                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isBalanceOnly ? "计费方式" : monthlyLabel)
                                .harborFont(9.5, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                            Text(isBalanceOnly ? "API 按量计费" : monthlyValue)
                                .harborFont(isBalanceOnly ? 14 : (monthlyTokens == nil ? 13.5 : 18), weight: monthlyTokens == nil && !isBalanceOnly ? .semibold : .bold, design: .rounded)
                                .foregroundStyle(monthlyTokens == nil && !isBalanceOnly ? palette.secondary : palette.primary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        Spacer(minLength: 6)
                        if isLocked {
                            Button {
                                AgentGoogleAuthHelper.clearQuotaCachesAndRefresh()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text("刷新")
                                        .harborFont(9.5, weight: .semibold)
                                }
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4.5)
                                .background(Color.primary.opacity(resolvedScheme == .dark ? 0.12 : 0.08), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.65))
                            }
                            .buttonStyle(.plain)
                            .help("重新读取会员方案")
                        } else if let resetsText {
                            Button {
                                withAnimation(reduceMotion ? nil : HarborMotion.quick) {
                                    showResetExpiryDetail.toggle()
                                }
                            } label: {
                                VStack(alignment: .trailing, spacing: 2) {
                                    HStack(spacing: 3) {
                                        Text(showResetExpiryDetail ? "到期日期" : "剩余重置")
                                            .harborFont(9.5, weight: .medium)
                                            .foregroundStyle(palette.tertiary)
                                        Image(systemName: showResetExpiryDetail ? "calendar" : "chevron.up.chevron.down")
                                            .font(.system(size: 7.5, weight: .semibold))
                                            .foregroundStyle(palette.tertiary)
                                    }
                                    if showResetExpiryDetail {
                                        Text(resetExpiryDateText(for: provider, now: now))
                                            .harborFont(12.5, weight: .bold, design: .rounded)
                                            .foregroundStyle(palette.primary)
                                            .monospacedDigit()
                                            .lineLimit(1)
                                    } else {
                                        Text(resetsText)
                                            .harborFont(16, weight: .bold, design: .rounded)
                                            .foregroundStyle(palette.primary)
                                            .monospacedDigit()
                                            .lineLimit(1)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("点击切换查看重置次数到期日期")
                        } else if isBalanceOnly, monthlyTokens != nil {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(monthlyLabel)
                                    .harborFont(9.5, weight: .medium)
                                    .foregroundStyle(palette.tertiary)
                                Text(monthlyValue)
                                    .harborFont(14, weight: .bold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                        }
                    }
                    .offset(x: parallax.width * 0.30, y: parallax.height * 0.25)
                }
                .frame(height: 170, alignment: .topLeading)
            },
            backContent: { parallax in
                VStack(alignment: .leading, spacing: 0) {
                    // 1. Minimal Architectural Top Bar
                    HStack(alignment: .center, spacing: 6) {
                        QuotaBrandGlyph(
                            id: provider.id,
                            size: 13,
                            tint: palette.secondary
                        )
                        Text(quotaDisplayName(for: provider))
                            .harborFont(11, weight: .semibold)
                            .foregroundStyle(palette.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(tier.editionTag)
                            .harborFont(7.5, weight: .bold, design: .rounded)
                            .tracking(0.8)
                            .foregroundStyle(tier.badgeInkColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tier.badgeAccentGradient, in: Capsule())
                    }
                    .offset(x: parallax.width * 0.24, y: parallax.height * 0.20)

                    Spacer(minLength: 16)

                    // 2. Clean Centerpiece: Real User Avatar + Account Identity
                    HStack(alignment: .center, spacing: 12) {
                        HarborAccountAvatarView(
                            avatarURL: provider.accountAvatarURL,
                            displayName: holderName,
                            tier: tier,
                            size: 42
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            Text(holderName)
                                .harborFont(16, weight: .bold, design: .rounded)
                                .foregroundStyle(palette.primary)
                                .lineLimit(1)
                            Text(identitySubtitle)
                                .harborFont(10.5, weight: .medium)
                                .foregroundStyle(palette.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .offset(x: parallax.width * 0.40, y: parallax.height * 0.32)

                    Spacer(minLength: 16)

                    // 3. Minimal Laser-Etched Serial + Discreet Replay Icon
                    HStack(alignment: .center, spacing: 8) {
                        Text(isLocked ? "NH · · · ·" : record.serial)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .tracking(1.2)
                            .foregroundStyle(palette.tertiary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if !isLocked {
                            Button {
                                triggerCardCeremony(
                                    .firstRegistration(
                                        brandName: quotaDisplayName(for: provider),
                                        tierLabel: tierLabel,
                                        tier: tier
                                    )
                                )
                            } label: {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(tier.accentTextColor(isDark: resolvedScheme == .dark))
                                    .frame(width: 24, height: 24)
                                    .background(Color.primary.opacity(resolvedScheme == .dark ? 0.08 : 0.06), in: Circle())
                                    .overlay(Circle().strokeBorder(tier.accentGlow.opacity(0.28), lineWidth: 0.65))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("重播礼遇光效")
                        }
                    }
                    .offset(x: parallax.width * 0.20, y: parallax.height * 0.16)
                }
                .frame(height: 170, alignment: .topLeading)
            }
        )
        .id(provider.id)
        .scaleEffect(ceremonyLiftScale)
        .onDisappear {
            showResetExpiryDetail = false
            activeCardCeremony = nil
            ceremonyTiltX = 0
            ceremonyTiltY = 0
            ceremonyLiftScale = 1.0
        }
    }

    private static let resetExpiryFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM月dd日 HH:mm"
        return fmt
    }()

    private static let resetExpiryFullYearFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy/MM/dd"
        return fmt
    }()

    private func resetExpiryDateText(for provider: AgentProviderUsage, now: Double) -> String {
        guard let resetEpoch = provider.resetExpiresAt, resetEpoch > 86400 else {
            return "订阅周期末更新"
        }
        let expiryDate = Date(timeIntervalSince1970: resetEpoch)
        let cal = Calendar.current
        if cal.component(.year, from: expiryDate) != cal.component(.year, from: Date(timeIntervalSince1970: now)) {
            return Self.resetExpiryFullYearFormatter.string(from: expiryDate)
        }
        return Self.resetExpiryFormatter.string(from: expiryDate)
    }

    private func costEstimationSection(for provider: AgentProviderUsage, now: Double) -> some View {
        let activity = provider.dailyActivity ?? []
        let hasCostData = provider.cost30DaysUSD != nil || provider.cost1DayUSD != nil || provider.billing?.used != nil
        let hasAnyCostPoints = activity.contains { ($0.costUSD ?? 0) > 0 || $0.tokens > 0 }
        let cost30Text: String = {
            if let c30 = provider.cost30DaysUSD {
                return formatUSD(c30, compact: c30 >= 100)
            }
            if let used = provider.billing?.used, let code = provider.billing?.currencyCode {
                return AgentUsageSelection.amount(used, code)
            }
            return "暂无数据"
        }()

        let cost1Text: String = {
            if let c1 = provider.cost1DayUSD {
                return formatUSD(c1, compact: false)
            }
            return hasCostData ? "$0.00" : "—"
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("成本估算")
                    .harborFont(11.5, weight: .semibold)
                    .foregroundStyle(palette.primary)
                Spacer(minLength: 4)
                if hasCostData || hasAnyCostPoints {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("30天")
                            .harborFont(9.5, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                        Text(cost30Text)
                            .harborFont(13.5, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : HarborMotion.snappy, value: cost30Text)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("近1天")
                            .harborFont(9.5, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                        Text(cost1Text)
                            .harborFont(12.5, weight: .semibold, design: .rounded)
                            .foregroundStyle(palette.secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : HarborMotion.snappy, value: cost1Text)
                    }
                }
            }
            .frame(minHeight: 18)

            if hasCostData || hasAnyCostPoints {
                QuotaCostSparkBars(points: activity, now: now)
                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .top)
            } else {
                HStack(spacing: 6) {
                    LucideIcon(glyph: .barChart3, size: 11.5, strokeWidth: 1.6)
                        .foregroundStyle(palette.tertiary)
                    Text("暂无本地成本记录 · 接入 API 或本地使用后自动统计")
                        .harborFont(10, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func detailChevron(kind: QuotaDetailKind, help: String) -> some View {
        Button {
            harborAnimate(HarborMotion.quick) { quotaDetail = kind }
        } label: {
            HStack(spacing: 2) {
                Text("详情")
                    .harborFont(9, weight: .medium)
                HarborIcon(systemName: "chevron.right")
                    .harborFont(7, weight: .bold)
            }
            .foregroundStyle(palette.tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(palette.subtleFill, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.6))
        }
        .buttonStyle(HarborJellyButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private func tokenActivitySection(for provider: AgentProviderUsage) -> some View {
        let activity = provider.dailyActivity ?? []
        let hasAnyTokens = activity.contains { $0.tokens > 0 }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Token 活动")
                    .harborFont(11.5, weight: .semibold)
                    .foregroundStyle(palette.primary)

                Spacer(minLength: 6)

                if hasAnyTokens {
                    HStack(spacing: 3.5) {
                        ForEach(QuotaHeatmapMode.allCases) { mode in
                            let selected = heatmapMode == mode
                            Button {
                                harborAnimate(HarborMotion.micro) { heatmapMode = mode }
                            } label: {
                                Text(mode.title)
                                    .harborFont(9.5, weight: selected ? .semibold : .medium)
                                    .foregroundStyle(selected ? palette.primary : palette.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(selected ? palette.activeFill : palette.subtleFill)
                                    )
                            }
                            .buttonStyle(HarborJellyButtonStyle())
                        }
                    }
                }
            }
            .frame(minHeight: 20)

            if hasAnyTokens {
                QuotaTokenHeatmap(points: activity, mode: heatmapMode)
                    .frame(maxWidth: .infinity, minHeight: 79, alignment: .top)
            } else {
                HStack(spacing: 6) {
                    LucideIcon(glyph: .layers, size: 11.5, strokeWidth: 1.6)
                        .foregroundStyle(palette.tertiary)
                    Text("暂无本地 Token 活动 · 点击卡片查看全部 Agent 汇总")
                        .harborFont(10, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, minHeight: 79, alignment: .leading)
            }
        }
    }

    private func unavailableProviderView(id: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                QuotaBrandSquareBadge(id: id, size: 24)
                Text(id == "deepseek" ? "DeepSeek" : id == "claude" ? "Claude" : id == "doubao" ? "豆包" : "Agent 用量")
                    .harborFont(15, weight: .bold)
                    .foregroundStyle(palette.primary)
            }
            if id == "deepseek" {
                Text(deepSeek.status)
                    .harborFont(11.5, weight: .medium)
                    .foregroundStyle(palette.secondary)
                HStack(spacing: 8) {
                    Button("打开 Agent 设置", action: openSettings)
                        .buttonStyle(HarborJellyButtonStyle())
                        .harborFont(11, weight: .semibold)
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.activeFill, in: Capsule())
                    if deepSeek.hasKey {
                        Button {
                            if Defaults[.enableHaptics] {
                                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                            }
                            deepSeek.restart()
                        } label: {
                            HStack(spacing: 5) {
                                if deepSeek.isLoading {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.8)
                                }
                                Text(deepSeek.isLoading ? "查询中…" : "重新查询")
                                    .harborFont(11, weight: .medium)
                            }
                            .foregroundStyle(palette.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(HarborJellyButtonStyle())
                        .disabled(deepSeek.isLoading)
                    }
                }
            } else if id == "doubao" {
                Button {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.bot.pc.doubao") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("打开豆包查看额度")
                        LucideIcon(glyph: .arrowUpRight, size: 12, strokeWidth: 1.75)
                    }
                    .harborFont(11.5, weight: .semibold)
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.activeFill, in: Capsule())
                }
                .buttonStyle(HarborJellyButtonStyle())
            } else {
                Text("暂未读取到该 Agent 的本地用量记录。")
                    .harborFont(11.5, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ObsidianCardModifier(radius: 15))
    }

    private func replyAPIDashboard(_ today: AgentAPIUsageLedger.DailyUsage?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                QuotaBrandSquareBadge(id: AgentUsageSelection.replyAPIID, size: 24)
                Text(AgentUsageSelection.replyAPIName)
                    .harborFont(15, weight: .bold)
                    .foregroundStyle(palette.primary)
            }
            if let today {
                HStack(spacing: 12) {
                    tokenMetricColumn(title: "今日请求", value: "\(today.requests) 次")
                    tokenMetricColumn(title: "已报告 Token", value: compactTokens(today.tokens))
                    tokenMetricColumn(title: "含用量响应", value: "\(today.requestsWithTokens) 次")
                }
            } else {
                Text("今日暂无快捷回复 API 调用记录")
                    .harborFont(11.5, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ObsidianCardModifier(radius: 15))
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        let updatedText: String = {
            if let provider = activeProviderForQuota, !provider.isAwaitingSync {
                let d = Date(timeIntervalSince1970: provider.updatedAt)
                return "更新于 " + d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            }
            return "实时监控中"
        }()

        let appearanceGlyph: LucideGlyph = switch appAppearance {
        case .light: .sun
        case .dark: .moon
        case .system: .monitor
        }

        return HStack(spacing: 6) {
            Text(updatedText)
                .harborFont(10.5, weight: .medium)
                .foregroundStyle(resolvedScheme == .dark ? palette.tertiary : palette.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : HarborMotion.snappy, value: updatedText)

            Spacer(minLength: 4)

            // Quick Appearance Cycle (跟随系统 / 浅色 / 深色)
            Button {
                let nextMode: HarborAppearance = switch appAppearance {
                case .system: .dark
                case .dark: .light
                case .light: .system
                }
                harborAnimate(HarborMotion.bouncy) {
                    SettingsWindowController.shared.switchAppearance(to: nextMode, animated: !reduceMotion)
                }
            } label: {
                ZStack {
                    LucideIcon(glyph: appearanceGlyph, size: 12.5, strokeWidth: 1.75)
                        .id(appAppearance)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.55).combined(with: .opacity))
                }
                .rotationEffect(.degrees(appAppearance == .dark ? -16 : (appAppearance == .light ? 16 : 0)))
                .foregroundStyle(palette.secondary)
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(palette.subtleFill)
                        .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.8))
                )
                .contentShape(Circle())
                .animation(reduceMotion ? nil : HarborMotion.bouncy, value: appAppearance)
            }
            .buttonStyle(HarborJellyButtonStyle())
            .help("切换外观：跟随系统 / 深色 / 浅色")
            .accessibilityLabel("切换外观模式")

            Button {
                guard !isRefreshingUsage else { return }
                harborAnimate(HarborMotion.smooth) { isRefreshingUsage = true }
                hub.reloadAgentUsage()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(550))
                    harborAnimate(HarborMotion.micro) { isRefreshingUsage = false }
                }
            } label: {
                LucideIcon(glyph: .refreshCw, size: 12.5, strokeWidth: 1.75)
                    .foregroundStyle(palette.secondary)
                    .rotationEffect(.degrees(isRefreshingUsage ? 360 : 0))
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(palette.subtleFill)
                            .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.8))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(HarborJellyButtonStyle())
            .help("刷新用量与状态（⌘R）")
            .accessibilityLabel("刷新")

            Button(action: openSettings) {
                LucideIcon(glyph: .settings, size: 12.5, strokeWidth: 1.75)
                    .foregroundStyle(palette.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(palette.subtleFill)
                            .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.8))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(HarborJellyButtonStyle())
            .help("设置")
            .accessibilityLabel("设置")
            .accessibilityIdentifier("menu-harbor-settings")
            .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.top, 2)
    }

    // MARK: - Formatting & Window Helpers

    private var selectedBrandID: String {
        if let unavailableQuotaProvider { return unavailableQuotaProvider }
        return switch selection {
        case .provider(let provider): provider.id
        case .replyAPI: AgentUsageSelection.replyAPIID
        case .unavailable: "codex"
        }
    }

    private func overviewTitle(for selection: AgentUsageSelection) -> String {
        if let unavailableQuotaProvider {
            switch unavailableQuotaProvider {
            case "deepseek": return "DeepSeek"
            case "claude": return "Claude"
            case "antigravity": return "Antigravity"
            default: return "豆包"
            }
        }
        return switch selection {
        case .provider(let provider): quotaDisplayName(for: provider)
        case .replyAPI: AgentUsageSelection.replyAPIName
        case .unavailable: "Agent 用量"
        }
    }

    private func quotaDisplayName(for provider: AgentProviderUsage) -> String {
        if provider.id == "antigravity" {
            return "Antigravity"
        }
        if provider.id == "gemini" {
            return "Gemini"
        }
        return provider.name
    }

    private func accountTierTitle(for provider: AgentProviderUsage) -> String? {
        if let plan = provider.planName, !plan.isEmpty {
            return plan
        }
        if let manual = manualProviderPlans[provider.id], !manual.isEmpty {
            return manual
        }
        let canonical = AgentQuotaCatalog.canonicalID(for: provider.id)
        if let manual = manualProviderPlans[canonical], !manual.isEmpty {
            return manual
        }
        if provider.id == "deepseek" || (provider.billing != nil && provider.windows.isEmpty) {
            return "API 计费"
        }
        return nil
    }

    private func setManualPlan(_ plan: String?, for providerID: String) {
        var next = manualProviderPlans
        let canonical = AgentQuotaCatalog.canonicalID(for: providerID)
        if let plan, !plan.isEmpty {
            next[providerID] = plan
            next[canonical] = plan
        } else {
            next.removeValue(forKey: providerID)
            next.removeValue(forKey: canonical)
        }
        manualProviderPlans = next
        let snapshot = next
        DispatchQueue.main.async {
            UserDefaults.standard.set(snapshot, forKey: "notchHarbor.manualProviderPlans")
        }
    }

    @ViewBuilder
    private func manualTierSelectorStrip(for provider: AgentProviderUsage) -> some View {
        let canonical = AgentQuotaCatalog.canonicalID(for: provider.id)
        let options: [String] = {
            switch canonical {
            case "codex": return ["Free", "Plus", "Pro", "Team", "Enterprise", "API"]
            case "claude": return ["Free", "Pro", "Max 5x", "Max 20x", "Team", "Enterprise", "API"]
            case "antigravity", "gemini": return ["Free", "AI Pro", "AI Ultra", "API"]
            case "cursor": return ["Hobby", "Pro", "Pro+", "Ultra", "Teams"]
            case "copilot": return ["Free", "Pro", "Pro+", "Business", "Enterprise"]
            case "windsurf": return ["Free", "Pro", "Teams", "Enterprise"]
            case "grok": return ["Free", "SuperGrok", "Heavy", "API"]
            case "perplexity": return ["Free", "Pro", "Max", "Enterprise"]
            case "poe": return ["Free", "Standard", "Pro", "Max"]
            case "trae": return ["Free", "Pro"]
            case "kiro": return ["Free", "Pro", "Pro+", "Power"]
            case "augment": return ["Community", "Developer", "Pro", "Max"]
            case "zed": return ["Free", "Pro", "Enterprise"]
            case "deepseek", "openrouter", "openai-api", "anthropic-api", "siliconflow", "volcengine", "groq", "xai", "together", "minimax", "mistral":
                return ["Free", "API", "Team", "Enterprise"]
            case "kimi", "qwen-cloud", "glm", "seed":
                return ["Free", "Pro", "API", "Enterprise"]
            case "cline", "opencode", "aider", "roo", "amp":
                return ["Free", "BYOK", "Pro", "Team"]
            default: return ["Free", "Pro", "Max", "API"]
            }
        }()
        let selected = manualProviderPlans[provider.id] ?? manualProviderPlans[canonical]
        let pillRow = HStack(spacing: 3.5) {
            ForEach(options, id: \.self) { option in
                let isSelected = selected == option
                let optionTier = AIAccountCardTier.classify(provider: provider, tierTitle: option)
                Button {
                    guard !isSelected else { return }
                    let prevTier = AIAccountCardTier.classify(provider: provider, tierTitle: selected)
                    setManualPlan(option, for: provider.id)
                    if Defaults[.enableHaptics] {
                        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                    }
                    if let ceremony = membershipRegistry.evaluate(
                        provider: provider,
                        displayName: quotaDisplayName(for: provider),
                        tierLabel: option
                    ) {
                        triggerCardCeremony(ceremony)
                    } else if optionTier != .locked && optionTier != .standard {
                        let brand = quotaDisplayName(for: provider)
                        if let selected, !selected.isEmpty, optionTier.rank > prevTier.rank {
                            triggerCardCeremony(.upgraded(brandName: brand, fromTier: selected, toTier: option, tier: optionTier))
                        } else {
                            triggerCardCeremony(.firstRegistration(brandName: brand, tierLabel: option, tier: optionTier))
                        }
                    }
                } label: {
                    Text(option)
                        .harborFont(9.5, weight: isSelected ? .bold : .medium)
                        .foregroundStyle(isSelected ? optionTier.accentTextColor(isDark: resolvedScheme == .dark) : palette.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(isSelected ? optionTier.accentGlow.opacity(resolvedScheme == .dark ? 0.22 : 0.14) : Color.clear)
                                .overlay(
                                    Capsule().strokeBorder(
                                        isSelected ? optionTier.accentGlow.opacity(0.45) : Color.clear,
                                        lineWidth: 0.75
                                    )
                                )
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if selected != nil {
                Button {
                    setManualPlan(nil, for: provider.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.tertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("清除手动方案")
            }
        }

        Group {
            if options.count > 5 {
                ScrollView(.horizontal, showsIndicators: false) {
                    pillRow
                }
                .frame(maxWidth: 296)
            } else {
                pillRow
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(
                    resolvedScheme == .dark
                        ? Color(red: 0.11, green: 0.12, blue: 0.15).opacity(0.92)
                        : Color.white.opacity(0.94)
                )
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
                .shadow(color: .black.opacity(resolvedScheme == .dark ? 0.35 : 0.14), radius: 10, y: 4)
        )
        .contentShape(Capsule())
    }

    /// Orders windows so weekly (`10080`) leads as the hero readout (matching the
    /// reference dashboard's `每周额度`), with 5h (`300`) and secondary pools right behind.
    private func heroOrderedWindows(_ provider: AgentProviderUsage) -> [AgentUsageWindow] {
        let priority = [AgentQuotaRings.innerMinutes, AgentQuotaRings.outerMinutes]
        return provider.windows.sorted { lhs, rhs in
            if provider.isGeminiDualPool {
                let lhsClaude = AgentProviderUsage.isClaudeGPTWindow(lhs) ? 1 : 0
                let rhsClaude = AgentProviderUsage.isClaudeGPTWindow(rhs) ? 1 : 0
                if lhsClaude != rhsClaude { return lhsClaude < rhsClaude }
            }
            let li = priority.firstIndex(of: lhs.windowMinutes ?? 0) ?? priority.count
            let ri = priority.firstIndex(of: rhs.windowMinutes ?? 0) ?? priority.count
            return li < ri
        }
    }

    private func windowTitle(_ window: AgentUsageWindow, provider: AgentProviderUsage) -> String {
        if provider.isGeminiDualPool {
            let prefix = AgentProviderUsage.isClaudeGPTWindow(window) ? "Claude/GPT " : "Gemini "
            switch window.windowMinutes {
            case 10_080: return prefix + "每周额度"
            case 300: return prefix + "5 小时额度"
            default: return prefix + window.cycle
            }
        }
        switch window.windowMinutes {
        case 10_080: return "每周额度"
        case 300: return "5 小时额度"
        case 1440: return "每日额度"
        default:
            return window.cycle.hasSuffix("额度") ? window.cycle : window.cycle + "额度"
        }
    }

    private func secondaryWindowBadge(
        windows: [AgentUsageWindow],
        excluding activeIndex: Int,
        provider: AgentProviderUsage,
        now: Double
    ) -> String {
        let nextIndex = (activeIndex + 1) % windows.count
        let win = windows[nextIndex]
        let shortName: String = switch win.windowMinutes {
        case 300: "5h"
        case 10_080: "周"
        default: win.cycle
        }
        let pct = provider.isCurrent(win, at: now) ? "\(Int(win.remaining.rounded()))%" : "—"
        return "\(shortName) \(pct)"
    }

    private func compactTokens(_ count: Int?) -> String {
        guard let count, count > 0 else { return "0" }
        let value = Double(count)
        if value >= 1_000_000_000 {
            return String(format: "%.1fB", value / 1_000_000_000)
        }
        if value >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", value / 1_000)
        }
        return "\(count)"
    }

    private func formatUSD(_ amount: Double, compact: Bool) -> String {
        if compact {
            return "$" + Int(amount.rounded()).formatted(.number)
        }
        return "$" + amount.formatted(.number.precision(.fractionLength(2)))
    }

    private func emeraldQuotaBar(remaining: Double, height: CGFloat) -> some View {
        QuotaAnimatedProgressBar(remaining: remaining, height: height, palette: palette)
    }

    private func geminiDualArcSummaryView(_ provider: AgentProviderUsage, now: Double) -> some View {
        let levels = provider.geminiDualArcLevels(at: now)
        func summaryText(outer: Double?, inner: Double?) -> String {
            switch (outer, inner) {
            case let (o?, i?): return "5h \(Int(o.rounded()))% · 周 \(Int(i.rounded()))%"
            case let (o?, nil): return "5h \(Int(o.rounded()))%"
            case let (nil, i?): return "周 \(Int(i.rounded()))%"
            case (nil, nil): return "—"
            }
        }
        return HStack(spacing: 10) {
            GeminiDualArcGauge(levels: levels)
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Circle().fill(palette.blue).frame(width: 5.5, height: 5.5)
                    Text("Gemini 模型池")
                        .harborFont(11, weight: .medium)
                        .foregroundStyle(palette.secondary)
                    Spacer(minLength: 4)
                    Text(summaryText(outer: levels.outerMajorGemini, inner: levels.innerMajorGemini))
                        .harborFont(11.5, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                }
                HStack(spacing: 5) {
                    Circle().fill(palette.amber).frame(width: 5.5, height: 5.5)
                    Text("Claude / GPT 池")
                        .harborFont(11, weight: .medium)
                        .foregroundStyle(palette.secondary)
                    Spacer(minLength: 4)
                    Text(summaryText(outer: levels.outerMinorClaudeGPT, inner: levels.innerMinorClaudeGPT))
                        .harborFont(11.5, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var unavailableQuotaProvider: String? {
        let target = effectivePreferred
        guard target == "doubao",
              !hub.agentUsage.contains(where: { AgentProviderUsage.matchesProviderID($0.id, query: target) }) else { return nil }
        return target
    }
}

// MARK: - macOS Dock-Style Quota Agent Bar (5+ Agents)

private struct QuotaDockPillItem: Identifiable, Equatable {
    let id: String
    let title: String
    let shortTitle: String
}

private struct QuotaDockItemFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct QuotaDockPillBar: View {
    let items: [QuotaDockPillItem]
    let selectedID: String
    let palette: HarborPalette
    let isDark: Bool
    let reduceMotion: Bool
    let onSelect: (String) -> Void
    var onReorder: ((String, String) -> Void)? = nil
    var onAddAgent: (() -> Void)? = nil
    var onRemoveAgent: ((String) -> Void)? = nil

    @State private var hoverX: CGFloat? = nil
    @State private var itemFrames: [String: CGRect] = [:]
    @State private var dockWidth: CGFloat = 310
    @State private var showOverflowMenu = false
    @Namespace private var dockArrowNS
    @State private var draggingID: String? = nil
    @State private var dragStartIndex: Int? = nil
    @State private var dragTranslationX: CGFloat = 0
    @State private var dragTiltDegrees: Double = 0
    @State private var lastDragX: CGFloat = 0
    @State private var bounceID: String? = nil
    @State private var bounceGeneration: Int = 0
    @State private var bounceLift: CGFloat = 0
    @State private var bounceScaleX: CGFloat = 1.0
    @State private var bounceScaleY: CGFloat = 1.0

    /// iOS 风格边缘橡皮筋阻尼：接近边界时柔顺缓冲，同时严格不超出栏内边界
    private func rubberBandClamp(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        if value < minVal {
            let over = minVal - value
            return minVal - min(3.5, over * 0.12)
        } else if value > maxVal {
            let over = value - maxVal
            return maxVal + min(3.5, over * 0.12)
        }
        return value
    }

    private var hoveredItem: QuotaDockPillItem? {
        guard let hoverX, !showOverflowMenu, draggingID == nil else { return nil }
        var best: (item: QuotaDockPillItem, dist: CGFloat)?
        for item in items {
            guard let frame = itemFrames[item.id] else { continue }
            let d = abs(hoverX - frame.midX)
            if d < 26, best == nil || d < best!.dist {
                best = (item, d)
            }
        }
        return best?.item
    }

    private func triggerRealisticBounce(for targetID: String) {
        guard !reduceMotion else { return }
        bounceGeneration += 1
        let gen = bounceGeneration
        bounceID = targetID

        // 第 1 次高弹起（拉伸离地）
        withAnimation(.easeOut(duration: 0.14)) {
            bounceLift = -10.5
            bounceScaleX = 0.93
            bounceScaleY = 1.09
        }
        // 第 1 次落地挤压
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard bounceGeneration == gen, bounceID == targetID else { return }
            withAnimation(.easeIn(duration: 0.12)) {
                bounceLift = 0
                bounceScaleX = 1.11
                bounceScaleY = 0.89
            }
        }
        // 第 2 次阻尼回弹
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            guard bounceGeneration == gen, bounceID == targetID else { return }
            withAnimation(.easeOut(duration: 0.11)) {
                bounceLift = -5.8
                bounceScaleX = 0.96
                bounceScaleY = 1.05
            }
        }
        // 第 2 次落地轻压
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.37) {
            guard bounceGeneration == gen, bounceID == targetID else { return }
            withAnimation(.easeIn(duration: 0.095)) {
                bounceLift = 0
                bounceScaleX = 1.05
                bounceScaleY = 0.95
            }
        }
        // 第 3 次细微余震弹起
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.465) {
            guard bounceGeneration == gen, bounceID == targetID else { return }
            withAnimation(.easeOut(duration: 0.08)) {
                bounceLift = -2.3
                bounceScaleX = 0.985
                bounceScaleY = 1.02
            }
        }
        // 最终自然归位
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.545) {
            guard bounceGeneration == gen, bounceID == targetID else { return }
            withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                bounceLift = 0
                bounceScaleX = 1.0
                bounceScaleY = 1.0
            }
        }
    }

    private func magnification(for item: QuotaDockPillItem) -> (scaleX: CGFloat, scaleY: CGFloat, lift: CGFloat, influence: CGFloat) {
        let isBouncing = (bounceID == item.id) && !reduceMotion
        let extraBounce = isBouncing ? bounceLift : 0
        let bx = isBouncing ? bounceScaleX : 1.0
        let by = isBouncing ? bounceScaleY : 1.0
        guard let hoverX, !showOverflowMenu, !reduceMotion, let frame = itemFrames[item.id] else {
            return (bx, by, extraBounce, 0)
        }
        let dist = abs(hoverX - frame.midX)
        let sigma: CGFloat = 32
        let influence = exp(-(dist * dist) / (2 * sigma * sigma))
        let clamped = influence < 0.02 ? 0 : influence
        let baseScale = 1.0 + 0.48 * clamped
        return (baseScale * bx, baseScale * by, -4.2 * clamped + extraBounce, clamped)
    }

    var body: some View {
        let hasOverflow = items.count >= 7
        let needsScroll = items.count > 10

        HStack(spacing: 3) {
            Group {
                if needsScroll {
                    ScrollView(.horizontal, showsIndicators: false) {
                        dockIconsRow(distributeEvenly: false)
                    }
                    .frame(maxWidth: .infinity)
                    .clipped()
                } else {
                    dockIconsRow(distributeEvenly: true)
                        .frame(maxWidth: .infinity)
                }
            }
            .onContinuousHover(coordinateSpace: .named("quota-dock-space")) { phase in
                guard draggingID == nil else { return }
                switch phase {
                case .active(let loc):
                    if hoverX == nil {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.58)) {
                            hoverX = loc.x
                        }
                    } else {
                        hoverX = loc.x
                    }
                case .ended:
                    withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.72)) {
                        hoverX = nil
                    }
                }
            }

            if hasOverflow {
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                        hoverX = nil
                        showOverflowMenu.toggle()
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("\(items.count)")
                            .harborFont(9, weight: .semibold, design: .rounded)
                            .monospacedDigit()
                        HarborIcon(systemName: showOverflowMenu ? "chevron.up" : "chevron.down")
                            .harborFont(7, weight: .bold)
                    }
                    .foregroundStyle(showOverflowMenu ? palette.primary : palette.secondary)
                    .padding(.horizontal, 6.5)
                    .frame(height: 24)
                    .background(
                        (showOverflowMenu ? palette.activeFill : palette.activeFill.opacity(0.75)),
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.65))
                }
                .buttonStyle(HarborJellyButtonStyle())
                .fixedSize()
                .layoutPriority(1)
                .zIndex(20)
                .help("切换全部 \(items.count) 个 Agent")
            }

            if let onAddAgent {
                Button(action: onAddAgent) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.secondary)
                        .frame(width: 24, height: 24)
                        .background(palette.activeFill.opacity(0.62), in: Circle())
                        .overlay(Circle().strokeBorder(palette.hairline, lineWidth: 0.65))
                        .contentShape(Circle())
                }
                .buttonStyle(HarborJellyButtonStyle())
                .fixedSize()
                .layoutPriority(1)
                .zIndex(20)
                .help("添加更多 Agent")
                .accessibilityLabel("添加更多 Agent")
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(palette.subtleFill)
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
        )
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { dockWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in dockWidth = w }
            }
        }
        .coordinateSpace(name: "quota-dock-space")
        .onPreferenceChange(QuotaDockItemFramesKey.self) { frames in
            itemFrames = frames
        }
        .overlay(alignment: .topLeading) {
            if let hovered = hoveredItem, let frame = itemFrames[hovered.id] {
                let clampedX = min(max(frame.midX, 44), max(44, dockWidth - 44))
                Text(hovered.title)
                    .harborFont(9.5, weight: .semibold)
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background {
                        Capsule()
                            .fill(isDark ? Color(red: 0.12, green: 0.13, blue: 0.15).opacity(0.95) : Color.white.opacity(0.96))
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.8))
                            .shadow(color: Color.black.opacity(isDark ? 0.48 : 0.16), radius: 6, x: 0, y: 2)
                    }
                    .fixedSize()
                    .position(x: clampedX, y: 36)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.90, anchor: .top)))
                    .zIndex(35)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showOverflowMenu {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        let isSelected = AgentProviderUsage.matchesProviderID(item.id, query: selectedID)
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                                showOverflowMenu = false
                            }
                            onSelect(item.id)
                        } label: {
                            HStack(spacing: 7) {
                                QuotaBrandCircleBadge(id: item.id, size: 16)
                                Text(item.title)
                                    .harborFont(11, weight: isSelected ? .semibold : .medium)
                                    .foregroundStyle(isSelected ? palette.primary : palette.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(palette.primary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? palette.activeFill : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(5)
                .frame(width: 158)
                .background {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(isDark ? Color(red: 0.11, green: 0.12, blue: 0.14).opacity(0.96) : Color.white.opacity(0.96))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.85)
                        )
                        .shadow(color: Color.black.opacity(isDark ? 0.55 : 0.18), radius: 16, x: 0, y: 6)
                }
                .offset(y: 38)
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)),
                        removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing))
                    )
                )
                .zIndex(50)
            }
        }
        .onChange(of: selectedID) { _, _ in
            if showOverflowMenu {
                showOverflowMenu = false
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.74), value: hoveredItem?.id)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: showOverflowMenu)
    }

    @ViewBuilder
    private func dockIconsRow(distributeEvenly: Bool) -> some View {
        let slotWidth: CGFloat = items.count >= 10 ? 23.5 : (items.count == 9 ? 25.5 : 28)
        let ringSize: CGFloat = items.count >= 10 ? 22 : (items.count == 9 ? 24 : 26)
        let badgeSize: CGFloat = items.count >= 10 ? 15.5 : (items.count == 9 ? 16.5 : 17.5)
        HStack(spacing: distributeEvenly ? 0 : 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let isSelected = AgentProviderUsage.matchesProviderID(item.id, query: selectedID)
                let isDragging = draggingID == item.id
                let mag = draggingID == nil ? magnification(for: item) : (scaleX: CGFloat(1.0), scaleY: CGFloat(1.0), lift: CGFloat(0), influence: CGFloat(0))
                let isClosestHovered = hoveredItem?.id == item.id
                let canReorder = onReorder != nil && item.id != AgentUsageSelection.replyAPIID
                let reorderGesture = LongPressGesture(minimumDuration: 0.22)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("quota-dock-space")))
                    .onChanged { value in
                        guard canReorder else { return }
                        switch value {
                        case .second(true, let drag):
                            if draggingID == nil {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.72)) {
                                    draggingID = item.id
                                }
                                dragStartIndex = items.firstIndex(where: { $0.id == item.id })
                                lastDragX = drag?.translation.width ?? 0
                                showOverflowMenu = false
                                hoverX = nil
                                if Defaults[.enableHaptics] {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                                }
                            }
                            guard draggingID == item.id,
                                  let startIdx = dragStartIndex,
                                  let curIdx = items.firstIndex(where: { $0.id == item.id }) else { return }
                            let trailingAllowance: CGFloat = (items.count >= 7 ? 66 : 34)
                            let availableWidth = max(slotWidth, dockWidth - trailingAllowance)
                            let stride = max(slotWidth, availableWidth / CGFloat(max(1, items.count)))
                            let rawDX = drag?.translation.width ?? 0
                            let velocityDX = rawDX - lastDragX
                            lastDragX = rawDX

                            // 柔顺橡皮筋限位 + 速度驱动微倾角，让拖动有真实物理惯性且永不超出图标栏区域
                            let minSlotMidX: CGFloat = items.first.flatMap { itemFrames[$0.id]?.midX } ?? (slotWidth * 0.5)
                            let maxSlotMidX: CGFloat = items.last.flatMap { itemFrames[$0.id]?.midX } ?? max(minSlotMidX, availableWidth - slotWidth * 0.5)
                            let currentBaseMidX: CGFloat = itemFrames[item.id]?.midX ?? (minSlotMidX + CGFloat(curIdx) * stride)
                            let unclampedOffset = rawDX - CGFloat(curIdx - startIdx) * stride
                            let minOffset = minSlotMidX - currentBaseMidX
                            let maxOffset = maxSlotMidX - currentBaseMidX
                            let targetOffset = rubberBandClamp(unclampedOffset, min: minOffset, max: maxOffset)
                            let targetTilt = Double(max(-6.5, min(6.5, velocityDX * 0.65)))
                            withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.16, dampingFraction: 0.78)) {
                                dragTranslationX = targetOffset
                                dragTiltDegrees = targetTilt
                            }

                            let startMidX = minSlotMidX + CGFloat(startIdx) * stride
                            let clampedTotalDX = min(maxSlotMidX - startMidX, max(minSlotMidX - startMidX, rawDX))
                            let step = Int((clampedTotalDX / stride).rounded())
                            let targetIdx = min(items.count - 1, max(0, startIdx + step))
                            if targetIdx != curIdx, items[targetIdx].id != AgentUsageSelection.replyAPIID {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.76)) {
                                    onReorder?(item.id, items[targetIdx].id)
                                }
                                if Defaults[.enableHaptics] {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                                }
                            }
                        default:
                            break
                        }
                    }
                    .onEnded { _ in
                        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.74)) {
                            draggingID = nil
                            dragStartIndex = nil
                            dragTranslationX = 0
                            dragTiltDegrees = 0
                            lastDragX = 0
                        }
                    }

                Button {
                    guard draggingID == nil else { return }
                    showOverflowMenu = false
                    triggerRealisticBounce(for: item.id)
                    onSelect(item.id)
                } label: {
                    ZStack {
                        if isDragging {
                            Circle()
                                .fill(palette.activeFill.opacity(0.65))
                                .blur(radius: 4)
                                .frame(width: ringSize + 2, height: ringSize + 2)
                        }
                        QuotaBrandCircleBadge(id: item.id, size: badgeSize)
                            .scaleEffect(
                                x: isDragging ? 1.22 : mag.scaleX,
                                y: isDragging ? 1.22 : mag.scaleY,
                                anchor: .bottom
                            )
                            .rotationEffect(.degrees(isDragging ? dragTiltDegrees : 0))
                            .offset(y: isDragging ? -3.5 : mag.lift)
                            .shadow(
                                color: Color.black.opacity(isDragging ? (isDark ? 0.56 : 0.26) : (isDark ? 0.45 * mag.influence : 0.20 * mag.influence)),
                                radius: isDragging ? 8 : 5 * mag.influence,
                                x: 0,
                                y: isDragging ? 4.5 : 2.5 * mag.influence
                            )
                        if isSelected && !isDragging {
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 5.5, weight: .bold))
                                .foregroundStyle(palette.primary.opacity(0.92))
                                .shadow(color: Color.white.opacity(isDark ? 0.45 : 0.0), radius: 2.5)
                                .offset(y: 12.5)
                                .matchedGeometryEffect(id: "quota-dock-selected-arrow", in: dockArrowNS)
                        }
                    }
                    .frame(width: slotWidth, height: 28)
                    .opacity(draggingID != nil && !isDragging ? 0.72 : 1.0)
                    .scaleEffect(draggingID != nil && !isDragging ? 0.94 : 1.0)
                    .offset(x: isDragging ? dragTranslationX : 0)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(reorderGesture)
                .contextMenu {
                    if let onRemoveAgent, canReorder, items.filter({ $0.id != AgentUsageSelection.replyAPIID }).count > AgentQuotaPreferences.minimumCount {
                        Button(role: .destructive) {
                            onRemoveAgent(item.id)
                        } label: {
                            Label("移除 \(item.title)", systemImage: "trash")
                        }
                    }
                }
                .zIndex(isDragging ? 30 : (isClosestHovered ? 12 : (mag.influence > 0.2 ? 6 : 1)))
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: QuotaDockItemFramesKey.self,
                            value: [item.id: geo.frame(in: .named("quota-dock-space"))]
                        )
                    }
                }
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])

                if distributeEvenly && idx < items.count - 1 {
                    Spacer(minLength: 1)
                }
            }
        }
        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.26, dampingFraction: 0.78), value: items.map(\.id))
    }
}

// MARK: - Surface & Brand Badges (Lobe Icons / Simple Icons / Lucide)

private struct ObsidianCardModifier: ViewModifier {
    var radius: CGFloat = 15

    func body(content: Content) -> some View {
        content.harborLiquidGlassCard(radius: radius)
    }
}

private enum QuotaBrandInk {
    static func color(for id: String) -> Color {
        switch id.lowercased() {
        case "codex", "openai", "gpt":
            return Color(red: 0.06, green: 0.72, blue: 0.54)
        case "antigravity":
            return Color(red: 0.46, green: 0.30, blue: 0.96)
        case "gemini":
            return Color(red: 0.16, green: 0.48, blue: 0.96)
        case "claude":
            return Color(red: 0.84, green: 0.43, blue: 0.28)
        case "deepseek":
            return Color(red: 0.12, green: 0.34, blue: 0.90)
        case "cursor":
            return Color(red: 0.36, green: 0.62, blue: 1.0)
        case "copilot":
            return Color(red: 0.16, green: 0.45, blue: 0.88)
        case "windsurf":
            return Color(red: 0.06, green: 0.62, blue: 0.54)
        case "cline":
            return Color(red: 0.38, green: 0.32, blue: 0.88)
        case "qwen-cloud":
            return Color(red: 0.38, green: 0.28, blue: 0.92)
        case "kimi":
            return Color(red: 0.10, green: 0.46, blue: 0.92)
        case "openrouter":
            return Color(red: 0.40, green: 0.36, blue: 0.94)
        case "grok":
            return Color(red: 0.76, green: 0.80, blue: 0.88)
        case "minimax":
            return Color(red: 0.86, green: 0.28, blue: 0.42)
        case "glm", "zhipu":
            return Color(red: 0.24, green: 0.40, blue: 0.96)
        case "seed", "doubao", "doubao-desktop":
            return Color(red: 0.18, green: 0.50, blue: 0.96)
        case "mistral":
            return Color(red: 0.92, green: 0.44, blue: 0.14)
        case "perplexity":
            return Color(red: 0.12, green: 0.56, blue: 0.62)
        case "poe":
            return Color(red: 0.36, green: 0.30, blue: 0.86)
        case "openai-api":
            return Color(red: 0.08, green: 0.56, blue: 0.44)
        case "anthropic-api":
            return Color(red: 0.82, green: 0.42, blue: 0.26)
        case "siliconflow":
            return Color(red: 0.44, green: 0.30, blue: 0.94)
        case "volcengine":
            return Color(red: 0.16, green: 0.44, blue: 0.96)
        case "groq":
            return Color(red: 0.92, green: 0.34, blue: 0.18)
        case "xai":
            return Color(red: 0.14, green: 0.15, blue: 0.18)
        case "together":
            return Color(red: 0.10, green: 0.44, blue: 0.88)
        case "trae":
            return Color(red: 0.14, green: 0.74, blue: 0.46)
        case "kiro":
            return Color(red: 0.52, green: 0.28, blue: 0.92)
        case "augment":
            return Color(red: 0.16, green: 0.62, blue: 0.88)
        case "zed":
            return Color(red: 0.16, green: 0.46, blue: 0.90)
        case "opencode":
            return Color(red: 0.18, green: 0.20, blue: 0.24)
        case "aider":
            return Color(red: 0.14, green: 0.64, blue: 0.38)
        case "roo":
            return Color(red: 0.48, green: 0.30, blue: 0.88)
        case "amp":
            return Color(red: 0.88, green: 0.34, blue: 0.24)
        default:
            return Color(red: 0.22, green: 0.44, blue: 0.78)
        }
    }
}

struct QuotaBrandGlyph: View {
    let id: String
    let size: CGFloat
    let tint: Color

    private static var hudCache: [String: NSImage] = [:]
    private static var inkCache: [String: Bool] = [:]

    @MainActor
    private static func agentHUDImage(for id: String) -> NSImage? {
        let lower = id.lowercased()
        let key: String = switch lower {
        case "codex", "openai", "gpt": "codex"
        case "doubao-desktop": "doubao"
        default: lower
        }
        if let hit = hudCache[key] { return hit }
        if let url = Bundle.main.url(forResource: key, withExtension: "png", subdirectory: "BrandIcons"),
           let img = NSImage(contentsOf: url) {
            hudCache[key] = img
            return img
        }
        return nil
    }

    /// 有些第三方 App 图标取到的是整张透明或整张纯白实心图；
    /// 对官方单色模板矢量（isTemplate == true）直接放行，避免纯黑单色 SVG 被误判为无墨。
    static func hasVisibleInk(_ image: NSImage) -> Bool {
        if image.isTemplate {
            return image.size.width > 0 && image.size.height > 0
        }
        let probe = "ink-\(image.name() ?? "?")-\(Int(image.size.width))x\(Int(image.size.height))"
        if let cached = inkCache[probe] { return cached }
        var result = true
        let side = 12
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
            if let data = rep.bitmapData {
                var opaqueCount = 0
                var minLum = 255
                var maxLum = 0
                let total = rep.bytesPerRow * side
                var index = 0
                while index + 3 < total {
                    let alpha = Int(data[index + 3])
                    if alpha > 28 {
                        opaqueCount += 1
                        let lum = (Int(data[index]) * 30 + Int(data[index + 1]) * 59 + Int(data[index + 2]) * 11) / 100
                        minLum = min(minLum, lum)
                        maxLum = max(maxLum, lum)
                    }
                    index += 4
                }
                let hasSilhouette = opaqueCount > 0 && opaqueCount < (side * side)
                let hasContrast = opaqueCount > 0 && (maxLum - minLum) >= 10
                result = hasSilhouette || hasContrast
            }
        }
        inkCache[probe] = result
        return result
    }

    var body: some View {
        if id == AgentUsageSelection.replyAPIID {
            LucideIcon(glyph: .network, size: size, strokeWidth: 1.75)
                .foregroundStyle(tint)
        } else if id.lowercased() == "gemini",
                  let image = AgentProviderBrand.image(for: "gemini") {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(tint)
                .frame(width: size, height: size)
        } else if let hudImage = Self.agentHUDImage(for: id) {
            let needsDarkTint = ["cursor", "opencode"].contains(id.lowercased()) || !Self.hasVisibleInk(hudImage)
            if needsDarkTint {
                Image(nsImage: hudImage)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
            } else {
                Image(nsImage: hudImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size, height: size)
            }
        } else if id.lowercased() == "antigravity" {
            AntigravityLobeMark()
                .fill(tint)
                .frame(width: size, height: size)
        } else if let image = AgentProviderBrand.image(for: id), Self.hasVisibleInk(image) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(tint)
                .frame(width: size, height: size)
        } else {
            LucideIcon(glyph: .cpu, size: size, strokeWidth: 1.75)
                .foregroundStyle(tint)
        }
    }
}

struct QuotaBrandCircleBadge: View {
    let id: String
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white)
            QuotaBrandGlyph(id: id, size: size * 0.68, tint: QuotaBrandInk.color(for: id))
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.14), radius: 1.5, x: 0, y: 0.5)
        .accessibilityHidden(true)
    }
}

private struct QuotaBrandSquareBadge: View {
    let id: String
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(Color.white)
            QuotaBrandGlyph(id: id, size: size * 0.68, tint: QuotaBrandInk.color(for: id))
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.20), radius: 2.5, x: 0, y: 1)
        .accessibilityHidden(true)
    }
}

// MARK: - AI Membership Card Tiers, Registry, 3D Flip & Ceremony FX

enum AIAccountCardTier: String, CaseIterable {
    case locked    // rank -1: 信息尚未读全 — 霜雾封缄（待解锁）
    case standard  // rank 0: Free / Standard — 哑光钛灰
    case api       // rank 1: API Billing (DeepSeek / Pay-as-you-go) — 星海钴蓝
    case plus      // rank 2: Plus / Core / Basic — 深空曜石
    case pro       // rank 3: Pro / AI Pro — 极光铂银
    case team      // rank 4: Team / Business — 翡翠墨玉
    case max       // rank 5: Max 5x / Max — 绯红玫瑰金
    case flagship  // rank 6: Max 20x / AI Ultra / Codex Pro / Enterprise — 黑金尊享

    var rank: Int {
        switch self {
        case .locked: -1
        case .standard: 0
        case .api: 1
        case .plus: 2
        case .pro: 3
        case .team: 4
        case .max: 5
        case .flagship: 6
        }
    }

    var editionTag: String {
        switch self {
        case .locked: "LOCKED"
        case .standard: "STANDARD"
        case .api: "API"
        case .plus: "PLUS"
        case .pro: "PRO"
        case .team: "TEAM"
        case .max: "ROSE MAX"
        case .flagship: "BLACK GOLD"
        }
    }

    var editionSubtitle: String {
        switch self {
        case .locked: "待解锁"
        case .standard: "哑光钛灰版"
        case .api: "星海钴蓝版"
        case .plus: "深空曜石版"
        case .pro: "极光铂银版"
        case .team: "翡翠墨玉版"
        case .max: "绯红玫瑰金版"
        case .flagship: "黑金尊享版"
        }
    }

    static func classify(provider: AgentProviderUsage, tierTitle: String?) -> AIAccountCardTier {
        let pid = provider.id.lowercased()
        let raw = (tierTitle ?? provider.planName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if raw.isEmpty || raw == "—" || raw == "待解锁" {
            if pid == "deepseek" || (provider.billing != nil && provider.windows.isEmpty) {
                return .api
            }
            return .locked
        }
        if lower == "free" || lower.contains("free") || lower.contains("standard") || lower.contains("hobby") || lower.contains("community") {
            return .standard
        }
        if lower.contains("api") || lower.contains("byok") {
            return .api
        }
        if lower.contains("enterprise") || lower.contains("ultra") || lower.contains("20x") || lower.contains("heavy") || lower.contains("power") {
            return .flagship
        }
        if lower.contains("5x") || lower == "max" || lower.contains("max") || lower.contains("pro+") || lower.contains("supergrok") {
            return .max
        }
        if lower.contains("team") || lower.contains("business") {
            return .team
        }
        if lower.contains("pro") || lower.contains("developer") || lower.contains("advanced") || lower.contains("premium") {
            // OpenAI / Codex 的 Pro ($200) 是最高旗舰档位，直接对应黑金尊享
            if ["codex", "openai", "gpt"].contains(pid) && !lower.contains("ai pro") {
                return .flagship
            }
            return .pro
        }
        if lower.contains("plus") || lower.contains("go") || lower.contains("starter") || lower.contains("core") {
            return .plus
        }
        if pid == "deepseek" || (provider.billing != nil && provider.windows.isEmpty) {
            return .api
        }
        return .standard
    }

    var accentGlow: Color {
        switch self {
        case .locked: Color(red: 0.46, green: 0.50, blue: 0.56)
        case .standard: Color(red: 0.66, green: 0.72, blue: 0.80)
        case .api: Color(red: 0.22, green: 0.64, blue: 1.0)
        case .plus: Color(red: 0.46, green: 0.56, blue: 1.0)
        case .pro: Color(red: 0.34, green: 0.90, blue: 0.84)
        case .team: Color(red: 0.20, green: 0.84, blue: 0.58)
        case .max: Color(red: 0.95, green: 0.46, blue: 0.54)
        case .flagship: Color(red: 0.96, green: 0.78, blue: 0.38)
        }
    }

    func accentTextColor(isDark: Bool) -> Color {
        switch self {
        case .locked: isDark ? Color(red: 0.62, green: 0.65, blue: 0.70) : Color(red: 0.42, green: 0.46, blue: 0.52)
        case .standard: isDark ? Color(red: 0.78, green: 0.82, blue: 0.88) : Color(red: 0.36, green: 0.40, blue: 0.48)
        case .api: isDark ? Color(red: 0.46, green: 0.80, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.84)
        case .plus: isDark ? Color(red: 0.68, green: 0.72, blue: 1.0) : Color(red: 0.34, green: 0.32, blue: 0.82)
        case .pro: isDark ? Color(red: 0.48, green: 0.94, blue: 0.88) : Color(red: 0.08, green: 0.54, blue: 0.50)
        case .team: isDark ? Color(red: 0.42, green: 0.92, blue: 0.68) : Color(red: 0.08, green: 0.52, blue: 0.34)
        case .max: isDark ? Color(red: 1.0, green: 0.66, blue: 0.72) : Color(red: 0.68, green: 0.20, blue: 0.30)
        case .flagship: isDark ? Color(red: 0.98, green: 0.84, blue: 0.48) : Color(red: 0.66, green: 0.45, blue: 0.10)
        }
    }

    var badgeInkColor: Color {
        switch self {
        case .locked: Color(red: 0.88, green: 0.90, blue: 0.94)
        case .standard: Color(red: 0.12, green: 0.14, blue: 0.18)
        case .api: .white
        case .plus: .white
        case .pro: Color(red: 0.06, green: 0.14, blue: 0.18)
        case .team: Color(red: 0.04, green: 0.16, blue: 0.11)
        case .max: Color(red: 0.18, green: 0.05, blue: 0.08)
        case .flagship: Color(red: 0.14, green: 0.09, blue: 0.02)
        }
    }

    var badgeAccentGradient: LinearGradient {
        let colors: [Color] = switch self {
        case .locked:
            [Color(red: 0.28, green: 0.30, blue: 0.35), Color(red: 0.20, green: 0.22, blue: 0.26)]
        case .standard:
            [Color(red: 0.82, green: 0.85, blue: 0.90), Color(red: 0.66, green: 0.70, blue: 0.76)]
        case .api:
            [Color(red: 0.16, green: 0.52, blue: 0.98), Color(red: 0.08, green: 0.72, blue: 0.94)]
        case .plus:
            [Color(red: 0.38, green: 0.42, blue: 0.98), Color(red: 0.72, green: 0.36, blue: 0.94)]
        case .pro:
            [Color(red: 0.56, green: 0.95, blue: 0.88), Color(red: 0.76, green: 0.86, blue: 1.0)]
        case .team:
            [Color(red: 0.42, green: 0.94, blue: 0.72), Color(red: 0.16, green: 0.76, blue: 0.54)]
        case .max:
            [Color(red: 1.0, green: 0.72, blue: 0.76), Color(red: 0.92, green: 0.42, blue: 0.52)]
        case .flagship:
            [Color(red: 1.0, green: 0.88, blue: 0.54), Color(red: 0.84, green: 0.62, blue: 0.24)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func surfaceStops(isDark: Bool, isBackFace: Bool = false) -> [Gradient.Stop] {
        let lift = isBackFace ? 0.03 : 0.0
        switch self {
        case .locked:
            return isDark
                ? [
                    .init(color: Color(red: 0.09 + lift, green: 0.095 + lift, blue: 0.11 + lift).opacity(0.92), location: 0.0),
                    .init(color: Color(red: 0.11 + lift, green: 0.115 + lift, blue: 0.13 + lift).opacity(0.84), location: 0.52),
                    .init(color: Color(red: 0.07 + lift, green: 0.075 + lift, blue: 0.09 + lift).opacity(0.78), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.93, green: 0.94, blue: 0.96).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.89, green: 0.90, blue: 0.93).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.94, green: 0.95, blue: 0.97).opacity(0.93), location: 1.0),
                ]
        case .standard:
            return isDark
                ? [
                    .init(color: Color(red: 0.10 + lift, green: 0.11 + lift, blue: 0.14 + lift).opacity(0.90), location: 0.0),
                    .init(color: Color(red: 0.13 + lift, green: 0.14 + lift, blue: 0.17 + lift).opacity(0.76), location: 0.52),
                    .init(color: Color(red: 0.08 + lift, green: 0.09 + lift, blue: 0.12 + lift).opacity(0.66), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.94, green: 0.95, blue: 0.97).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.89, green: 0.91, blue: 0.95).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.96, green: 0.97, blue: 0.99).opacity(0.92), location: 1.0),
                ]
        case .api:
            return isDark
                ? [
                    .init(color: Color(red: 0.04 + lift, green: 0.09 + lift, blue: 0.18 + lift).opacity(0.92), location: 0.0),
                    .init(color: Color(red: 0.06 + lift, green: 0.13 + lift, blue: 0.25 + lift).opacity(0.78), location: 0.50),
                    .init(color: Color(red: 0.04 + lift, green: 0.08 + lift, blue: 0.16 + lift).opacity(0.66), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.90, green: 0.95, blue: 1.00).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.85, green: 0.92, blue: 0.99).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.94, green: 0.97, blue: 1.00).opacity(0.92), location: 1.0),
                ]
        case .plus:
            return isDark
                ? [
                    .init(color: Color(red: 0.06 + lift, green: 0.06 + lift, blue: 0.12 + lift).opacity(0.92), location: 0.0),
                    .init(color: Color(red: 0.10 + lift, green: 0.08 + lift, blue: 0.18 + lift).opacity(0.78), location: 0.50),
                    .init(color: Color(red: 0.07 + lift, green: 0.07 + lift, blue: 0.14 + lift).opacity(0.64), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.94, green: 0.94, blue: 1.00).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.89, green: 0.90, blue: 0.98).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.96, green: 0.95, blue: 1.00).opacity(0.92), location: 1.0),
                ]
        case .pro:
            return isDark
                ? [
                    .init(color: Color(red: 0.05 + lift, green: 0.10 + lift, blue: 0.13 + lift).opacity(0.92), location: 0.0),
                    .init(color: Color(red: 0.08 + lift, green: 0.14 + lift, blue: 0.18 + lift).opacity(0.78), location: 0.48),
                    .init(color: Color(red: 0.07 + lift, green: 0.10 + lift, blue: 0.16 + lift).opacity(0.64), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.92, green: 0.98, blue: 0.98).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.87, green: 0.94, blue: 0.97).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.95, green: 0.98, blue: 1.00).opacity(0.92), location: 1.0),
                ]
        case .team:
            return isDark
                ? [
                    .init(color: Color(red: 0.04 + lift, green: 0.11 + lift, blue: 0.08 + lift).opacity(0.93), location: 0.0),
                    .init(color: Color(red: 0.06 + lift, green: 0.16 + lift, blue: 0.12 + lift).opacity(0.80), location: 0.50),
                    .init(color: Color(red: 0.03 + lift, green: 0.08 + lift, blue: 0.06 + lift).opacity(0.68), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.90, green: 0.98, blue: 0.94).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.85, green: 0.95, blue: 0.91).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.93, green: 0.99, blue: 0.96).opacity(0.92), location: 1.0),
                ]
        case .max:
            return isDark
                ? [
                    .init(color: Color(red: 0.13 + lift, green: 0.05 + lift, blue: 0.07 + lift).opacity(0.94), location: 0.0),
                    .init(color: Color(red: 0.19 + lift, green: 0.07 + lift, blue: 0.10 + lift).opacity(0.82), location: 0.48),
                    .init(color: Color(red: 0.10 + lift, green: 0.04 + lift, blue: 0.06 + lift).opacity(0.70), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.99, green: 0.92, blue: 0.94).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.96, green: 0.87, blue: 0.90).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 1.00, green: 0.95, blue: 0.96).opacity(0.93), location: 1.0),
                ]
        case .flagship:
            return isDark
                ? [
                    .init(color: Color(red: 0.09 + lift, green: 0.07 + lift, blue: 0.04 + lift).opacity(0.94), location: 0.0),
                    .init(color: Color(red: 0.14 + lift, green: 0.10 + lift, blue: 0.05 + lift).opacity(0.82), location: 0.48),
                    .init(color: Color(red: 0.07 + lift, green: 0.06 + lift, blue: 0.04 + lift).opacity(0.70), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.99, green: 0.96, blue: 0.89).opacity(0.97), location: 0.0),
                    .init(color: Color(red: 0.96, green: 0.91, blue: 0.80).opacity(0.95), location: 0.52),
                    .init(color: Color(red: 0.99, green: 0.97, blue: 0.92).opacity(0.93), location: 1.0),
                ]
        }
    }

    func foilColors(isDark: Bool) -> [Color] {
        let k: Double = isDark ? 1.0 : 0.85
        switch self {
        case .locked:
            return [
                Color.clear,
                Color.white.opacity(isDark ? 0.06 : 0.12),
                Color.clear,
            ]
        case .standard:
            return [
                Color.clear,
                Color(red: 0.78, green: 0.86, blue: 0.96).opacity(0.20 * k),
                Color.white.opacity(0.18 * k),
                Color(red: 0.64, green: 0.74, blue: 0.88).opacity(0.16 * k),
                Color.clear,
            ]
        case .api:
            return [
                Color.clear,
                Color(red: 0.18, green: 0.76, blue: 1.0).opacity(0.28 * k),
                Color(red: 0.30, green: 0.48, blue: 1.0).opacity(0.22 * k),
                Color(red: 0.36, green: 0.94, blue: 0.92).opacity(0.20 * k),
                Color.clear,
            ]
        case .plus:
            return [
                Color.clear,
                Color(red: 0.32, green: 0.88, blue: 1.0).opacity(0.24 * k),
                Color(red: 0.58, green: 0.48, blue: 1.0).opacity(0.22 * k),
                Color(red: 1.0, green: 0.44, blue: 0.80).opacity(0.22 * k),
                Color(red: 1.0, green: 0.82, blue: 0.44).opacity(0.16 * k),
                Color.clear,
            ]
        case .pro:
            return [
                Color.clear,
                Color(red: 0.32, green: 0.96, blue: 0.84).opacity(0.26 * k),
                Color(red: 0.52, green: 0.82, blue: 1.0).opacity(0.24 * k),
                Color(red: 0.82, green: 0.64, blue: 1.0).opacity(0.22 * k),
                Color(red: 0.96, green: 0.96, blue: 1.0).opacity(0.20 * k),
                Color.clear,
            ]
        case .team:
            return [
                Color.clear,
                Color(red: 0.24, green: 0.92, blue: 0.64).opacity(0.28 * k),
                Color(red: 0.54, green: 0.96, blue: 0.80).opacity(0.24 * k),
                Color(red: 0.84, green: 0.94, blue: 0.62).opacity(0.18 * k),
                Color.clear,
            ]
        case .max:
            return [
                Color.clear,
                Color(red: 1.0, green: 0.54, blue: 0.62).opacity(0.30 * k),
                Color(red: 1.0, green: 0.74, blue: 0.62).opacity(0.26 * k),
                Color(red: 0.96, green: 0.40, blue: 0.58).opacity(0.24 * k),
                Color(red: 1.0, green: 0.86, blue: 0.78).opacity(0.20 * k),
                Color.clear,
            ]
        case .flagship:
            return [
                Color.clear,
                Color(red: 1.0, green: 0.86, blue: 0.46).opacity(0.32 * k),
                Color(red: 1.0, green: 0.68, blue: 0.34).opacity(0.24 * k),
                Color(red: 1.0, green: 0.94, blue: 0.74).opacity(0.28 * k),
                Color(red: 0.94, green: 0.58, blue: 0.64).opacity(0.18 * k),
                Color.clear,
            ]
        }
    }

    func rimColors(isDark: Bool) -> [Color] {
        switch self {
        case .locked:
            return [
                Color.white.opacity(isDark ? 0.22 : 0.54),
                Color.white.opacity(isDark ? 0.08 : 0.20),
                Color.white.opacity(isDark ? 0.16 : 0.38),
                Color.white.opacity(isDark ? 0.08 : 0.20),
                Color.white.opacity(isDark ? 0.22 : 0.54),
            ]
        case .standard:
            return [
                Color.white.opacity(isDark ? 0.42 : 0.72),
                Color(red: 0.70, green: 0.76, blue: 0.84).opacity(0.34),
                Color.white.opacity(isDark ? 0.14 : 0.28),
                Color(red: 0.80, green: 0.86, blue: 0.94).opacity(0.32),
                Color.white.opacity(isDark ? 0.36 : 0.64),
            ]
        case .api:
            return [
                Color.white.opacity(isDark ? 0.48 : 0.76),
                Color(red: 0.22, green: 0.78, blue: 1.0).opacity(0.50),
                Color(red: 0.26, green: 0.46, blue: 1.0).opacity(0.42),
                Color(red: 0.38, green: 0.92, blue: 0.96).opacity(0.40),
                Color.white.opacity(isDark ? 0.42 : 0.68),
            ]
        case .plus:
            return [
                Color.white.opacity(isDark ? 0.48 : 0.76),
                Color(red: 0.32, green: 0.86, blue: 1.0).opacity(0.44),
                Color(red: 0.60, green: 0.48, blue: 1.0).opacity(0.40),
                Color(red: 1.0, green: 0.48, blue: 0.80).opacity(0.38),
                Color(red: 1.0, green: 0.82, blue: 0.46).opacity(0.30),
                Color.white.opacity(isDark ? 0.40 : 0.66),
            ]
        case .pro:
            return [
                Color.white.opacity(isDark ? 0.58 : 0.84),
                Color(red: 0.36, green: 0.96, blue: 0.84).opacity(0.52),
                Color(red: 0.64, green: 0.78, blue: 1.0).opacity(0.46),
                Color(red: 0.86, green: 0.70, blue: 1.0).opacity(0.42),
                Color.white.opacity(isDark ? 0.52 : 0.76),
            ]
        case .team:
            return [
                Color(red: 0.72, green: 0.98, blue: 0.86).opacity(isDark ? 0.64 : 0.84),
                Color(red: 0.22, green: 0.84, blue: 0.58).opacity(0.56),
                Color(red: 0.10, green: 0.54, blue: 0.38).opacity(0.42),
                Color(red: 0.58, green: 0.94, blue: 0.76).opacity(0.52),
                Color(red: 0.72, green: 0.98, blue: 0.86).opacity(isDark ? 0.58 : 0.76),
            ]
        case .max:
            return [
                Color(red: 1.0, green: 0.84, blue: 0.86).opacity(isDark ? 0.70 : 0.86),
                Color(red: 0.96, green: 0.50, blue: 0.60).opacity(0.62),
                Color(red: 0.72, green: 0.26, blue: 0.36).opacity(0.44),
                Color(red: 1.0, green: 0.72, blue: 0.66).opacity(0.58),
                Color(red: 1.0, green: 0.84, blue: 0.86).opacity(isDark ? 0.62 : 0.78),
            ]
        case .flagship:
            return [
                Color(red: 1.0, green: 0.94, blue: 0.74).opacity(isDark ? 0.72 : 0.88),
                Color(red: 0.98, green: 0.78, blue: 0.34).opacity(0.64),
                Color(red: 0.74, green: 0.50, blue: 0.16).opacity(0.44),
                Color(red: 1.0, green: 0.86, blue: 0.50).opacity(0.60),
                Color(red: 1.0, green: 0.94, blue: 0.74).opacity(isDark ? 0.64 : 0.80),
            ]
        }
    }

    func auraColors(isDark: Bool) -> [Color] {
        let a: Double = isDark ? 0.36 : 0.24
        switch self {
        case .locked:
            return [
                Color(red: 0.38, green: 0.42, blue: 0.48).opacity(a * 0.35),
                Color(red: 0.50, green: 0.54, blue: 0.60).opacity(a * 0.30),
                Color(red: 0.38, green: 0.42, blue: 0.48).opacity(a * 0.35),
            ]
        case .standard:
            return [
                Color(red: 0.58, green: 0.66, blue: 0.78).opacity(a * 0.8),
                Color(red: 0.76, green: 0.82, blue: 0.90).opacity(a * 0.7),
                Color(red: 0.58, green: 0.66, blue: 0.78).opacity(a * 0.8),
            ]
        case .api:
            return [
                Color(red: 0.14, green: 0.64, blue: 1.0).opacity(a),
                Color(red: 0.24, green: 0.40, blue: 1.0).opacity(a),
                Color(red: 0.26, green: 0.90, blue: 0.94).opacity(a * 0.9),
                Color(red: 0.14, green: 0.64, blue: 1.0).opacity(a),
            ]
        case .plus:
            return [
                Color(red: 0.24, green: 0.80, blue: 1.0).opacity(a),
                Color(red: 0.56, green: 0.44, blue: 1.0).opacity(a),
                Color(red: 1.0, green: 0.44, blue: 0.76).opacity(a * 0.9),
                Color(red: 0.24, green: 0.80, blue: 1.0).opacity(a),
            ]
        case .pro:
            return [
                Color(red: 0.24, green: 0.92, blue: 0.82).opacity(a),
                Color(red: 0.52, green: 0.76, blue: 1.0).opacity(a),
                Color(red: 0.76, green: 0.58, blue: 1.0).opacity(a * 0.9),
                Color(red: 0.24, green: 0.92, blue: 0.82).opacity(a),
            ]
        case .team:
            return [
                Color(red: 0.16, green: 0.84, blue: 0.56).opacity(a * 1.05),
                Color(red: 0.44, green: 0.92, blue: 0.74).opacity(a * 0.95),
                Color(red: 0.22, green: 0.68, blue: 0.52).opacity(a),
                Color(red: 0.16, green: 0.84, blue: 0.56).opacity(a * 1.05),
            ]
        case .max:
            return [
                Color(red: 0.98, green: 0.46, blue: 0.56).opacity(a * 1.1),
                Color(red: 1.0, green: 0.68, blue: 0.54).opacity(a),
                Color(red: 0.86, green: 0.32, blue: 0.48).opacity(a * 1.05),
                Color(red: 0.98, green: 0.46, blue: 0.56).opacity(a * 1.1),
            ]
        case .flagship:
            return [
                Color(red: 1.0, green: 0.82, blue: 0.36).opacity(a * 1.15),
                Color(red: 0.92, green: 0.58, blue: 0.22).opacity(a),
                Color(red: 1.0, green: 0.90, blue: 0.60).opacity(a * 1.05),
                Color(red: 1.0, green: 0.82, blue: 0.36).opacity(a * 1.15),
            ]
        }
    }

    func chipStops(isDark: Bool) -> [Gradient.Stop] {
        switch self {
        case .locked:
            return isDark
                ? [
                    .init(color: Color(red: 0.22, green: 0.24, blue: 0.28), location: 0.0),
                    .init(color: Color(red: 0.34, green: 0.36, blue: 0.40), location: 0.50),
                    .init(color: Color(red: 0.18, green: 0.20, blue: 0.24), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.76, green: 0.78, blue: 0.82), location: 0.0),
                    .init(color: Color(red: 0.88, green: 0.90, blue: 0.93), location: 0.50),
                    .init(color: Color(red: 0.70, green: 0.72, blue: 0.76), location: 1.0),
                ]
        case .flagship:
            return [
                .init(color: Color(red: 0.76, green: 0.56, blue: 0.20), location: 0.0),
                .init(color: Color(red: 1.00, green: 0.90, blue: 0.56), location: 0.46),
                .init(color: Color(red: 0.68, green: 0.46, blue: 0.14), location: 0.80),
                .init(color: Color(red: 0.94, green: 0.78, blue: 0.40), location: 1.0),
            ]
        case .max:
            return [
                .init(color: Color(red: 0.74, green: 0.44, blue: 0.48), location: 0.0),
                .init(color: Color(red: 1.00, green: 0.82, blue: 0.80), location: 0.46),
                .init(color: Color(red: 0.64, green: 0.32, blue: 0.38), location: 0.80),
                .init(color: Color(red: 0.94, green: 0.66, blue: 0.68), location: 1.0),
            ]
        case .team:
            return [
                .init(color: Color(red: 0.32, green: 0.64, blue: 0.52), location: 0.0),
                .init(color: Color(red: 0.76, green: 0.96, blue: 0.88), location: 0.46),
                .init(color: Color(red: 0.24, green: 0.52, blue: 0.42), location: 0.80),
                .init(color: Color(red: 0.58, green: 0.88, blue: 0.76), location: 1.0),
            ]
        case .pro:
            return [
                .init(color: Color(red: 0.66, green: 0.80, blue: 0.84), location: 0.0),
                .init(color: Color(red: 0.94, green: 0.99, blue: 1.00), location: 0.46),
                .init(color: Color(red: 0.58, green: 0.74, blue: 0.80), location: 0.80),
                .init(color: Color(red: 0.82, green: 0.92, blue: 0.96), location: 1.0),
            ]
        case .api:
            return [
                .init(color: Color(red: 0.34, green: 0.54, blue: 0.82), location: 0.0),
                .init(color: Color(red: 0.74, green: 0.88, blue: 1.00), location: 0.46),
                .init(color: Color(red: 0.28, green: 0.46, blue: 0.74), location: 0.80),
                .init(color: Color(red: 0.58, green: 0.76, blue: 0.96), location: 1.0),
            ]
        case .plus:
            return isDark
                ? [
                    .init(color: Color(red: 0.46, green: 0.48, blue: 0.60), location: 0.0),
                    .init(color: Color(red: 0.78, green: 0.80, blue: 0.92), location: 0.46),
                    .init(color: Color(red: 0.38, green: 0.40, blue: 0.52), location: 0.80),
                    .init(color: Color(red: 0.64, green: 0.66, blue: 0.78), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.76, green: 0.78, blue: 0.88), location: 0.0),
                    .init(color: Color(red: 0.96, green: 0.96, blue: 1.00), location: 0.46),
                    .init(color: Color(red: 0.68, green: 0.70, blue: 0.82), location: 0.80),
                    .init(color: Color(red: 0.86, green: 0.88, blue: 0.96), location: 1.0),
                ]
        case .standard:
            return isDark
                ? [
                    .init(color: Color(red: 0.42, green: 0.45, blue: 0.50), location: 0.0),
                    .init(color: Color(red: 0.72, green: 0.75, blue: 0.80), location: 0.45),
                    .init(color: Color(red: 0.36, green: 0.39, blue: 0.44), location: 0.82),
                    .init(color: Color(red: 0.58, green: 0.61, blue: 0.66), location: 1.0),
                ]
                : [
                    .init(color: Color(red: 0.78, green: 0.80, blue: 0.84), location: 0.0),
                    .init(color: Color(red: 0.96, green: 0.97, blue: 0.99), location: 0.48),
                    .init(color: Color(red: 0.70, green: 0.73, blue: 0.78), location: 0.80),
                    .init(color: Color(red: 0.88, green: 0.90, blue: 0.94), location: 1.0),
                ]
        }
    }
}

/// Gacha-inspired additive (.plusLighter) optical reveal choreography differentiated by membership tier.
private struct HoloCardCelebrationBurst: View {
    let tier: AIAccountCardTier
    let isUpgrade: Bool
    let token: Int

    @State private var startDate: Date = .now

    private struct Seed {
        let angle: Double
        let speed: Double
        let size: CGFloat
        let phase: Double
        let delay: Double
        let lane: Int
    }

    private static let seeds: [Seed] = (0..<54).map { i in
        let golden = Double(i) * 2.399963229728653
        return Seed(
            angle: golden.truncatingRemainder(dividingBy: .pi * 2),
            speed: 82.0 + Double((i * 37) % 138),
            size: CGFloat(3.0 + Double((i * 19) % 6)),
            phase: Double((i * 53) % 100) / 100.0,
            delay: Double(i % 10) * 0.022,
            lane: i % 4
        )
    }

    private var duration: Double {
        let base: Double = {
            switch tier {
            case .locked: return 0.95
            case .standard: return 1.15
            case .api: return 1.35
            case .plus: return 1.65
            case .pro: return 1.95
            case .team: return 2.15
            case .max: return 2.40
            case .flagship: return 2.80
            }
        }()
        return isUpgrade ? base + 0.20 : base
    }

    private var rarityPalette: (core: Color, primary: Color, secondary: Color, accent: Color) {
        switch tier {
        case .locked:
            return (
                Color.white,
                Color(red: 0.80, green: 0.87, blue: 0.94),
                Color(red: 0.62, green: 0.72, blue: 0.84),
                Color(red: 0.90, green: 0.95, blue: 1.00)
            )
        case .standard:
            return (
                Color.white,
                Color(red: 0.78, green: 0.86, blue: 0.98),
                Color(red: 0.56, green: 0.70, blue: 0.92),
                Color(red: 0.86, green: 0.92, blue: 1.00)
            )
        case .api:
            return (
                Color(red: 0.88, green: 1.00, blue: 0.98),
                Color(red: 0.24, green: 0.90, blue: 0.82),
                Color(red: 0.28, green: 0.70, blue: 1.00),
                Color(red: 0.62, green: 0.98, blue: 0.92)
            )
        case .plus:
            return (
                Color(red: 0.94, green: 0.96, blue: 1.00),
                Color(red: 0.36, green: 0.76, blue: 1.00),
                Color(red: 0.58, green: 0.52, blue: 1.00),
                Color(red: 0.44, green: 0.92, blue: 0.98)
            )
        case .pro:
            return (
                Color(red: 0.98, green: 0.92, blue: 1.00),
                Color(red: 0.72, green: 0.46, blue: 1.00),
                Color(red: 0.98, green: 0.44, blue: 0.82),
                Color(red: 0.42, green: 0.86, blue: 1.00)
            )
        case .team:
            return (
                Color(red: 0.90, green: 1.00, blue: 0.94),
                Color(red: 0.22, green: 0.90, blue: 0.64),
                Color(red: 0.28, green: 0.82, blue: 0.96),
                Color(red: 0.78, green: 0.98, blue: 0.64)
            )
        case .max:
            return (
                Color(red: 1.00, green: 0.94, blue: 0.88),
                Color(red: 1.00, green: 0.54, blue: 0.72),
                Color(red: 1.00, green: 0.78, blue: 0.36),
                Color(red: 0.88, green: 0.48, blue: 1.00)
            )
        case .flagship:
            return (
                Color(red: 1.00, green: 0.98, blue: 0.88),
                Color(red: 1.00, green: 0.82, blue: 0.30),
                Color(red: 1.00, green: 0.50, blue: 0.76),
                Color(red: 0.46, green: 0.88, blue: 1.00)
            )
        }
    }

    @State private var finished = false

    var body: some View {
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: finished)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
            if !finished && elapsed < duration + 0.08 {
                let t = min(1.0, elapsed / duration)
                Canvas { ctx, size in
                    ctx.blendMode = .plusLighter
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.48)
                    let maxR = hypot(size.width, size.height) * 0.52
                    let p = rarityPalette

                    switch tier {
                    case .locked:
                        drawFrostSealReveal(ctx: &ctx, center: center, maxR: maxR * 0.82, t: t, p: p)
                    case .standard:
                        draw3StarReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .api:
                        drawAPISignalReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .plus:
                        draw4StarMeteorReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .pro:
                        draw4StarPrismReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .team:
                        drawJadeConstellationReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .max:
                        draw5StarRoseGoldReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    case .flagship:
                        drawSSRPrismaticCoronaReveal(ctx: &ctx, center: center, maxR: maxR, t: t, p: p)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            finished = false
            startDate = .now
        }
        .onChange(of: token) { _, _ in
            finished = false
            startDate = .now
        }
        .task(id: startDate) {
            try? await Task.sleep(for: .seconds(duration + 0.12))
            if !Task.isCancelled {
                finished = true
            }
        }
    }

    // MARK: - Locked: Frost Mist Seal Reveal（霜雾封缄 — 信息未读全，仅做点破冰）

    private func drawFrostSealReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.66, t: t, peak: 0.30, core: p.core, outer: p.primary)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.72, t: t, delay: 0.06, color: p.primary, width: 1.8, alpha: 0.32)
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.70, t: t, count: 14, colors: [p.core, p.primary, p.accent], starRatio: 0.0)
    }

    // MARK: - 3★ Standard: Clean Silver Impact Bloom + Crisp Starlight Ring

    private func draw3StarReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.58, t: t, peak: 0.42, core: p.core, outer: p.primary)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.68, t: t, delay: 0.02, color: p.primary, width: 2.2, alpha: 0.55)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.68, height: 18, t: t, core: p.core, tint: p.primary, intensity: 0.48)
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.66, t: t, count: 16, colors: [p.core, p.primary, p.accent], starRatio: 0.4)
    }

    // MARK: - API: Precision Cyan Pulse + Dual Telemetry Arcs + Data Motes

    private func drawAPISignalReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.68, t: t, peak: 0.52, core: p.core, outer: p.primary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.82, height: 22, t: t, core: p.core, tint: p.primary, intensity: 0.62)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.78, t: t, delay: 0.0, color: p.primary, width: 2.4, alpha: 0.62)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.60, t: t, delay: 0.12, color: p.secondary, width: 1.5, alpha: 0.45)

        // Subtle high-tech rotating orbital arcs
        let arcAlpha = sin(min(1.0, t * 1.15) * .pi) * 0.46
        if arcAlpha > 0.01 {
            let r = maxR * CGFloat(0.32 + 0.30 * easeOutCubic(t))
            for idx in 0..<2 {
                let baseAngle = Double(idx) * .pi + t * 2.1
                var arc = Path()
                arc.addArc(center: center, radius: r, startAngle: .radians(baseAngle), endAngle: .radians(baseAngle + 1.05), clockwise: false)
                ctx.stroke(arc, with: .color((idx == 0 ? p.primary : p.secondary).opacity(arcAlpha)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.78, t: t, count: 22, colors: [p.core, p.primary, p.secondary], starRatio: 0.5)
    }

    // MARK: - 4★ Plus: Sapphire Meteor Streak + Horizontal Lens Flare + Starlight Dust

    private func draw4StarMeteorReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.24, angle: -0.58, core: p.core, tint: p.primary)
        let burstT = max(0, (t - 0.14) / 0.86)
        guard burstT > 0 else { return }

        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.78, t: burstT, peak: 0.65, core: p.core, outer: p.primary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.94, height: 28, t: burstT, core: p.core, tint: p.primary, intensity: 0.78)
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 0.88, t: burstT, rayCount: 8, colors: [p.primary, p.secondary], spin: 0.35, alphaPeak: 0.22)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.86, t: burstT, delay: 0.0, color: p.primary, width: 2.8, alpha: 0.68)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.66, t: burstT, delay: 0.10, color: p.accent, width: 1.6, alpha: 0.46)
        drawFloatingBokeh(ctx: &ctx, center: center, maxR: maxR * 0.82, t: burstT, count: 10, colors: [p.primary, p.secondary, p.accent])
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.88, t: burstT, count: 28, colors: [p.core, p.primary, p.secondary, p.accent], starRatio: 0.58)
    }

    // MARK: - 4★+ Pro: Amethyst Double-Meteor + Aurora God Rays + Prismatic Bokeh

    private func draw4StarPrismReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.22, angle: -0.62, core: p.core, tint: p.primary)
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.25, angle: -2.52, core: p.core, tint: p.secondary)
        let burstT = max(0, (t - 0.13) / 0.87)
        guard burstT > 0 else { return }

        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.88, t: burstT, peak: 0.76, core: p.core, outer: p.primary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 1.05, height: 34, t: burstT, core: p.core, tint: p.secondary, intensity: 0.88)
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 0.98, t: burstT, rayCount: 12, colors: [p.primary, p.secondary, p.accent], spin: 0.48, alphaPeak: 0.28)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.96, t: burstT, delay: 0.0, color: p.core, width: 3.2, alpha: 0.75)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.78, t: burstT, delay: 0.09, color: p.secondary, width: 2.0, alpha: 0.56)
        drawFloatingBokeh(ctx: &ctx, center: center, maxR: maxR * 0.90, t: burstT, count: 14, colors: [p.primary, p.secondary, p.accent])
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.96, t: burstT, count: 34, colors: [p.core, p.primary, p.secondary, p.accent], starRatio: 0.65)
    }

    // MARK: - Team: Emerald Constellation Convergence + Jade Aurora Rays

    private func drawJadeConstellationReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.22, angle: -0.55, core: p.core, tint: p.primary)
        let burstT = max(0, (t - 0.12) / 0.88)
        guard burstT > 0 else { return }

        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 0.88, t: burstT, peak: 0.72, core: p.core, outer: p.primary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 1.02, height: 32, t: burstT, core: p.core, tint: p.primary, intensity: 0.84)
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 0.96, t: burstT, rayCount: 10, colors: [p.primary, p.secondary, p.accent], spin: -0.42, alphaPeak: 0.26)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.94, t: burstT, delay: 0.0, color: p.primary, width: 2.8, alpha: 0.72)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.74, t: burstT, delay: 0.11, color: p.secondary, width: 1.8, alpha: 0.52)

        // Luminous hexagonal star-nodes
        let nodeAlpha = sin(min(1.0, burstT * 1.08) * .pi) * 0.68
        if nodeAlpha > 0.01 {
            let orbitR = maxR * CGFloat(0.26 + 0.38 * easeOutCubic(burstT))
            let rot = burstT * 0.85
            var pts: [CGPoint] = []
            for i in 0..<6 {
                let a = rot + Double(i) * (.pi / 3.0)
                pts.append(CGPoint(x: center.x + cos(a) * orbitR, y: center.y + sin(a) * orbitR))
            }
            var web = Path()
            for i in 0..<6 {
                web.move(to: pts[i])
                web.addLine(to: pts[(i + 1) % 6])
            }
            ctx.stroke(web, with: .color(p.primary.opacity(nodeAlpha * 0.42)), lineWidth: 1.1)
            for pt in pts {
                drawSparkle(ctx: &ctx, center: pt, radius: 7.5, color: p.core.opacity(nodeAlpha), rotation: rot)
            }
        }
        drawFloatingBokeh(ctx: &ctx, center: center, maxR: maxR * 0.90, t: burstT, count: 14, colors: [p.primary, p.secondary, p.accent])
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 0.96, t: burstT, count: 36, colors: [p.core, p.primary, p.secondary, p.accent], starRatio: 0.68)
    }

    // MARK: - 5★ Max: Golden-Rose Comet Convergence + Cross Anamorphic Flare + Ember Cascade

    private func draw5StarRoseGoldReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.21, angle: -0.60, core: p.core, tint: p.secondary)
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.23, angle: -2.48, core: p.core, tint: p.primary)
        let burstT = max(0, (t - 0.12) / 0.88)
        guard burstT > 0 else { return }

        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 1.00, t: burstT, peak: 0.88, core: p.core, outer: p.secondary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 1.18, height: 40, t: burstT, core: p.core, tint: p.secondary, intensity: 0.96)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.72, height: 22, t: burstT, core: p.core, tint: p.primary, intensity: 0.58, angle: .pi * 0.5)
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 1.08, t: burstT, rayCount: 16, colors: [p.secondary, p.primary, p.accent], spin: 0.55, alphaPeak: 0.34)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 1.06, t: burstT, delay: 0.0, color: p.core, width: 3.6, alpha: 0.82)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.88, t: burstT, delay: 0.08, color: p.secondary, width: 2.4, alpha: 0.65)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.68, t: burstT, delay: 0.16, color: p.primary, width: 1.6, alpha: 0.48)
        drawFloatingBokeh(ctx: &ctx, center: center, maxR: maxR * 0.98, t: burstT, count: 18, colors: [p.secondary, p.primary, p.accent])
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 1.04, t: burstT, count: 44, colors: [p.core, p.secondary, p.primary, p.accent], starRatio: 0.72)
    }

    // MARK: - 5★+ SSR Flagship: Triple-Meteor Golden Supernova + Prismatic God Rays + Crown Bokeh

    private func drawSSRPrismaticCoronaReveal(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        p: (core: Color, primary: Color, secondary: Color, accent: Color)
    ) {
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.19, angle: -0.58, core: p.core, tint: p.primary)
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.21, angle: -2.56, core: p.core, tint: p.secondary)
        drawMeteorStreak(ctx: &ctx, center: center, maxR: maxR, t: t, endAt: 0.22, angle: -1.57, core: p.core, tint: p.accent)
        let burstT = max(0, (t - 0.11) / 0.89)
        guard burstT > 0 else { return }

        drawImpactBloom(ctx: &ctx, center: center, radius: maxR * 1.15, t: burstT, peak: 0.98, core: p.core, outer: p.primary)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 1.32, height: 48, t: burstT, core: p.core, tint: p.primary, intensity: 1.0)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.86, height: 28, t: burstT, core: p.core, tint: p.secondary, intensity: 0.68, angle: .pi * 0.5)
        drawAnamorphicFlare(ctx: &ctx, center: center, halfWidth: maxR * 0.78, height: 18, t: burstT, core: p.core, tint: p.accent, intensity: 0.45, angle: .pi * 0.25)

        // Counter-rotating golden & prismatic god rays
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 1.20, t: burstT, rayCount: 20, colors: [p.primary, p.secondary, p.accent, p.core], spin: 0.62, alphaPeak: 0.38)
        drawGodRays(ctx: &ctx, center: center, maxR: maxR * 0.92, t: burstT, rayCount: 10, colors: [p.core, p.primary], spin: -0.45, alphaPeak: 0.24)

        // Triple golden-prismatic shockwaves
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 1.16, t: burstT, delay: 0.0, color: p.core, width: 4.0, alpha: 0.90)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.98, t: burstT, delay: 0.07, color: p.primary, width: 2.8, alpha: 0.76)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.78, t: burstT, delay: 0.14, color: p.secondary, width: 2.0, alpha: 0.60)
        drawShockwaveRing(ctx: &ctx, center: center, maxR: maxR * 0.60, t: burstT, delay: 0.21, color: p.accent, width: 1.4, alpha: 0.48)

        drawFloatingBokeh(ctx: &ctx, center: center, maxR: maxR * 1.08, t: burstT, count: 22, colors: [p.primary, p.secondary, p.accent, p.core])
        drawSparkEmbers(ctx: &ctx, center: center, maxR: maxR * 1.14, t: burstT, count: 54, colors: [p.core, p.primary, p.secondary, p.accent], starRatio: 0.80)
    }

    // MARK: - Optical Primitives (Gacha-Grade Additive Lighting)

    private func easeOutCubic(_ x: Double) -> Double {
        let inv = 1.0 - max(0, min(1, x))
        return 1.0 - inv * inv * inv
    }

    private func drawImpactBloom(
        ctx: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        t: Double,
        peak: Double,
        core: Color,
        outer: Color
    ) {
        let rise = min(1.0, t / 0.08)
        let decay = pow(max(0, 1.0 - t), 2.15)
        let alpha = peak * rise * decay
        guard alpha > 0.01 else { return }

        let r = radius * CGFloat(0.45 + 0.68 * easeOutCubic(t))
        let grad = Gradient(stops: [
            .init(color: core.opacity(alpha), location: 0.0),
            .init(color: outer.opacity(alpha * 0.68), location: 0.28),
            .init(color: outer.opacity(alpha * 0.22), location: 0.62),
            .init(color: .clear, location: 1.0)
        ])
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        ctx.fill(Path(ellipseIn: rect), with: .radialGradient(grad, center: center, startRadius: 0, endRadius: r))
    }

    private func drawMeteorStreak(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        endAt: Double,
        angle: Double,
        core: Color,
        tint: Color
    ) {
        guard t < endAt + 0.08 else { return }
        let p = min(1.0, t / max(0.01, endAt))
        let ease = p * p
        let dist = maxR * 1.12 * CGFloat(1.0 - ease)
        let head = CGPoint(x: center.x + cos(angle) * dist, y: center.y + sin(angle) * dist)
        let tailLen = maxR * CGFloat(0.32 + 0.28 * (1.0 - p))
        let tail = CGPoint(x: head.x + cos(angle) * tailLen, y: head.y + sin(angle) * tailLen)
        let alpha = t <= endAt ? min(1.0, t / 0.04) : max(0, 1.0 - (t - endAt) / 0.08)
        guard alpha > 0.01 else { return }

        var trail = Path()
        trail.move(to: head)
        trail.addLine(to: tail)
        ctx.stroke(
            trail,
            with: .linearGradient(
                Gradient(colors: [core.opacity(0.95 * alpha), tint.opacity(0.65 * alpha), .clear]),
                startPoint: head,
                endPoint: tail
            ),
            style: StrokeStyle(lineWidth: 5.5, lineCap: .round)
        )
        ctx.stroke(
            trail,
            with: .linearGradient(
                Gradient(colors: [core.opacity(alpha), .clear]),
                startPoint: head,
                endPoint: tail
            ),
            style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
        )
        drawSparkle(ctx: &ctx, center: head, radius: 11.0 * CGFloat(alpha), color: core.opacity(alpha), rotation: angle)
    }

    private func drawAnamorphicFlare(
        ctx: inout GraphicsContext,
        center: CGPoint,
        halfWidth: CGFloat,
        height: CGFloat,
        t: Double,
        core: Color,
        tint: Color,
        intensity: Double,
        angle: Double = 0
    ) {
        let rise = min(1.0, t / 0.07)
        let fade = pow(max(0, 1.0 - t), 1.85)
        let alpha = intensity * rise * fade
        guard alpha > 0.01 else { return }

        let w = halfWidth * CGFloat(0.55 + 0.55 * easeOutCubic(min(1.0, t * 1.4)))
        let h = height * CGFloat(0.65 + 0.45 * (1.0 - t))

        ctx.drawLayer { layer in
            layer.translateBy(x: center.x, y: center.y)
            layer.rotate(by: .radians(angle))

            let outerRect = CGRect(x: -w, y: -h * 0.5, width: w * 2, height: h)
            layer.fill(
                Path(ellipseIn: outerRect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: tint.opacity(alpha * 0.45), location: 0.26),
                        .init(color: core.opacity(alpha * 0.85), location: 0.50),
                        .init(color: tint.opacity(alpha * 0.45), location: 0.74),
                        .init(color: .clear, location: 1.0)
                    ]),
                    startPoint: CGPoint(x: -w, y: 0),
                    endPoint: CGPoint(x: w, y: 0)
                )
            )

            let coreH = max(2.2, h * 0.18)
            let coreRect = CGRect(x: -w * 0.85, y: -coreH * 0.5, width: w * 1.7, height: coreH)
            layer.fill(
                Path(ellipseIn: coreRect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: core.opacity(alpha * 0.95), location: 0.50),
                        .init(color: .clear, location: 1.0)
                    ]),
                    startPoint: CGPoint(x: -w * 0.85, y: 0),
                    endPoint: CGPoint(x: w * 0.85, y: 0)
                )
            )
        }
    }

    private func drawGodRays(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        rayCount: Int,
        colors: [Color],
        spin: Double,
        alphaPeak: Double
    ) {
        let env = sin(min(1.0, t * 1.12) * .pi) * pow(max(0, 1.0 - t * 0.65), 0.8)
        let baseAlpha = alphaPeak * env
        guard baseAlpha > 0.008 else { return }

        for i in 0..<rayCount {
            let phase = Double(i) / Double(rayCount) * .pi * 2 + t * spin
            let halfSpread = 0.032 + Double(i % 3) * 0.018
            let len = maxR * CGFloat(0.68 + Double((i * 17) % 36) / 100.0) * CGFloat(0.58 + 0.48 * easeOutCubic(t))
            let c = colors[i % colors.count]

            var beam = Path()
            beam.move(to: center)
            beam.addLine(to: CGPoint(x: center.x + cos(phase - halfSpread) * len, y: center.y + sin(phase - halfSpread) * len))
            beam.addLine(to: CGPoint(x: center.x + cos(phase + halfSpread) * len, y: center.y + sin(phase + halfSpread) * len))
            beam.closeSubpath()

            let tip = CGPoint(x: center.x + cos(phase) * len, y: center.y + sin(phase) * len)
            ctx.fill(
                beam,
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: c.opacity(baseAlpha), location: 0.0),
                        .init(color: c.opacity(baseAlpha * 0.42), location: 0.45),
                        .init(color: .clear, location: 1.0)
                    ]),
                    startPoint: center,
                    endPoint: tip
                )
            )
        }
    }

    private func drawShockwaveRing(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        delay: Double,
        color: Color,
        width: CGFloat,
        alpha: Double
    ) {
        let local = max(0, min(1, (t - delay) / max(0.01, 0.82 - delay)))
        guard local > 0 && local < 1 else { return }
        let radius = maxR * CGFloat(0.10 + 0.90 * easeOutCubic(local))
        let fade = pow(1.0 - local, 1.55) * alpha
        guard fade > 0.01 else { return }

        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        // Soft outer halo + crisp inner edge
        ctx.stroke(Path(ellipseIn: rect), with: .color(color.opacity(fade * 0.35)), lineWidth: width * 3.0)
        ctx.stroke(Path(ellipseIn: rect), with: .color(color.opacity(fade)), lineWidth: max(0.8, width * CGFloat(1.0 - local * 0.55)))
    }

    private func drawFloatingBokeh(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        count: Int,
        colors: [Color]
    ) {
        for i in 0..<min(count, Self.seeds.count) {
            let s = Self.seeds[(i * 3) % Self.seeds.count]
            let local = max(0, min(1, (t - s.delay * 0.7) / 0.94))
            guard local > 0 && local < 1 else { return }
            let ease = easeOutCubic(local)
            let dist = maxR * CGFloat(0.18 + 0.72 * ease * (0.62 + s.phase * 0.48))
            let driftAngle = s.angle + 0.25 * local
            let pt = CGPoint(
                x: center.x + cos(driftAngle) * dist,
                y: center.y + sin(driftAngle) * dist - CGFloat(local * 14.0)
            )
            let r = (s.size * 2.1 + 4.5) * CGFloat(0.7 + 0.45 * sin(local * .pi))
            let alpha = sin(local * .pi) * (1.0 - local * 0.35) * 0.34
            let col = colors[i % colors.count]
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            ctx.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: col.opacity(alpha * 0.9), location: 0.0),
                        .init(color: col.opacity(alpha * 0.45), location: 0.55),
                        .init(color: .clear, location: 1.0)
                    ]),
                    center: pt,
                    startRadius: 0,
                    endRadius: r
                )
            )
        }
    }

    private func drawSparkEmbers(
        ctx: inout GraphicsContext,
        center: CGPoint,
        maxR: CGFloat,
        t: Double,
        count: Int,
        colors: [Color],
        starRatio: Double
    ) {
        for i in 0..<min(count, Self.seeds.count) {
            let s = Self.seeds[i]
            let local = max(0, min(1, (t - s.delay) / max(0.01, 1.0 - s.delay)))
            guard local > 0 && local < 1 else { continue }
            let ease = easeOutCubic(local)
            let dist = maxR * CGFloat(0.08 + 0.96 * ease * (0.55 + s.phase * 0.55))
            let swirl = s.angle + (s.lane % 2 == 0 ? 0.16 : -0.16) * local
            let pt = CGPoint(
                x: center.x + cos(swirl) * dist,
                y: center.y + sin(swirl) * dist + CGFloat(local * local * 18.0)
            )
            let twinkle = 0.65 + 0.35 * sin(local * 18.0 + s.phase * 10.0)
            let alpha = min(1.0, local * 6.0) * pow(1.0 - local, 1.25) * twinkle
            guard alpha > 0.015 else { continue }

            let col = colors[i % colors.count].opacity(alpha)
            let radius = s.size * CGFloat(1.05 - 0.42 * local)
            if Double(i % 10) / 10.0 < starRatio {
                drawSparkle(ctx: &ctx, center: pt, radius: radius * 1.45, color: col, rotation: swirl + local * 1.8)
            } else {
                let rect = CGRect(x: pt.x - radius * 0.55, y: pt.y - radius * 0.55, width: radius * 1.1, height: radius * 1.1)
                ctx.fill(Path(ellipseIn: rect), with: .color(col))
            }
        }
    }

    private func drawSparkle(ctx: inout GraphicsContext, center: CGPoint, radius: CGFloat, color: Color, rotation: Double) {
        guard radius > 0.5 else { return }
        var p = Path()
        let inner = radius * 0.20
        for i in 0..<8 {
            let r = i % 2 == 0 ? radius : inner
            let a = rotation + Double(i) * (.pi / 4.0)
            let pt = CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.fill(p, with: .color(color))
    }
}

enum AIAccountCeremony: Equatable {
    case firstRegistration(brandName: String, tierLabel: String, tier: AIAccountCardTier)
    case upgraded(brandName: String, fromTier: String, toTier: String, tier: AIAccountCardTier)

    var tier: AIAccountCardTier {
        switch self {
        case .firstRegistration(_, _, let tier), .upgraded(_, _, _, let tier):
            return tier
        }
    }

    var headline: String {
        switch self {
        case .firstRegistration(let brand, let tierLabel, _):
            return "\(brand) · \(tierLabel)"
        case .upgraded(let brand, _, let toTier, _):
            return "\(brand) · 进阶 \(toTier)"
        }
    }

    var isUpgrade: Bool {
        if case .upgraded = self { return true }
        return false
    }
}

@MainActor
final class AIAccountMembershipRegistry: ObservableObject {
    static let shared = AIAccountMembershipRegistry()

    struct RegisteredAccountRecord: Codable, Equatable {
        let providerID: String
        var tierRaw: String
        var tierLabel: String
        var rank: Int
        let registeredAt: Double
        let serial: String

        private static let registrationDateFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy.MM.dd"
            return f
        }()

        var formattedRegistrationDate: String {
            let date = Date(timeIntervalSince1970: registeredAt)
            return Self.registrationDateFormatter.string(from: date)
        }
    }

    private let storageKey = "harbor.ai.membership.registry.v1"
    @Published private(set) var records: [String: RegisteredAccountRecord] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: RegisteredAccountRecord].self, from: data) {
            records = decoded
        }
    }

    private func normalizedKey(_ providerID: String) -> String {
        providerID.lowercased()
    }

    func pendingCeremonyBadge(for provider: AgentProviderUsage, tierTitle: String?) -> String? {
        let currentTier = AIAccountCardTier.classify(provider: provider, tierTitle: tierTitle)
        guard currentTier != .locked else { return nil }
        let key = normalizedKey(provider.id)
        guard let existing = records[key] else {
            return "NEW"
        }
        if currentTier.rank > existing.rank {
            return "升级"
        }
        return nil
    }

    func record(for provider: AgentProviderUsage, tier: AIAccountCardTier, tierLabel: String) -> RegisteredAccountRecord {
        let key = normalizedKey(provider.id)
        if let existing = records[key] {
            return existing
        }
        return RegisteredAccountRecord(
            providerID: key,
            tierRaw: tier.rawValue,
            tierLabel: tierLabel,
            rank: tier.rank,
            registeredAt: Date().timeIntervalSince1970,
            serial: generateSerial(for: key, index: records.count + 1)
        )
    }

    func evaluate(
        provider: AgentProviderUsage,
        displayName: String,
        tierLabel: String
    ) -> AIAccountCeremony? {
        let newTier = AIAccountCardTier.classify(provider: provider, tierTitle: tierLabel)
        guard newTier != .locked else { return nil }
        let key = normalizedKey(provider.id)

        if var existing = records[key] {
            if newTier.rank > existing.rank {
                let oldLabel = existing.tierLabel
                existing.tierRaw = newTier.rawValue
                existing.tierLabel = tierLabel
                existing.rank = newTier.rank
                records[key] = existing
                persist()
                return .upgraded(brandName: displayName, fromTier: oldLabel, toTier: tierLabel, tier: newTier)
            }
            if existing.tierRaw != newTier.rawValue || existing.tierLabel != tierLabel {
                existing.tierRaw = newTier.rawValue
                existing.tierLabel = tierLabel
                existing.rank = newTier.rank
                records[key] = existing
                persist()
            }
            return nil
        }

        let newRecord = RegisteredAccountRecord(
            providerID: key,
            tierRaw: newTier.rawValue,
            tierLabel: tierLabel,
            rank: newTier.rank,
            registeredAt: Date().timeIntervalSince1970,
            serial: generateSerial(for: key, index: records.count + 1)
        )
        records[key] = newRecord
        persist()
        return .firstRegistration(brandName: displayName, tierLabel: tierLabel, tier: newTier)
    }

    private func generateSerial(for key: String, index: Int) -> String {
        let code: String = switch key {
        case "codex", "openai", "gpt": "CDX"
        case "claude": "CLD"
        case "antigravity": "AGY"
        case "gemini": "GMN"
        case "deepseek": "DSK"
        case "cursor": "CUR"
        case "copilot": "CPL"
        case "windsurf": "WSF"
        case "cline": "CLN"
        case "qwen-cloud": "QWN"
        case "kimi": "KMI"
        case "glm", "zhipu": "GLM"
        case "seed", "doubao", "doubao-desktop": "SED"
        case "openrouter": "OPR"
        case "grok": "GRK"
        case "minimax": "MMX"
        case "mistral": "MST"
        default: String(key.replacingOccurrences(of: "custom-", with: "").prefix(3)).uppercased()
        }
        let comps = Calendar.current.dateComponents([.year, .month], from: Date())
        let yy = (comps.year ?? 2026) % 100
        let mm = comps.month ?? 12
        return String(format: "NH · %@ · %02d%02d · %02d", code, yy, mm, max(1, index))
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

/// 加载真实用户头像：优先远程账户头像 URL，其次本机 macOS 系统用户头像，最后回退金属首字母。
@MainActor
private final class HarborAvatarStore {
    static let shared = HarborAvatarStore()
    private let remoteCache = NSCache<NSString, NSImage>()
    private(set) lazy var localMacAvatar: NSImage? = {
        CBIdentity(name: NSUserName(), authority: .default())?.image
    }()

    func cachedRemote(for urlString: String) -> NSImage? {
        remoteCache.object(forKey: urlString as NSString)
    }

    func loadRemote(from urlString: String) async -> NSImage? {
        if let cached = cachedRemote(for: urlString) { return cached }
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.cachePolicy = .returnCacheDataElseLoad
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              data.count <= 2_097_152,
              let img = NSImage(data: data) else { return nil }
        remoteCache.setObject(img, forKey: urlString as NSString)
        return img
    }
}

private struct HarborAccountAvatarView: View {
    let avatarURL: String?
    let displayName: String
    let tier: AIAccountCardTier
    var size: CGFloat = 42
    @State private var remoteImage: NSImage? = nil

    var body: some View {
        let resolvedImage = remoteImage ?? HarborAvatarStore.shared.localMacAvatar
        ZStack {
            if let img = resolvedImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Circle()
                    .fill(tier.badgeAccentGradient)
                Text(String(displayName.prefix(1)).uppercased())
                    .harborFont(size * 0.40, weight: .bold, design: .rounded)
                    .foregroundStyle(tier.badgeInkColor)
            }
        }
        .frame(width: size, height: size)
        .overlay(
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.65), tier.accentGlow.opacity(0.55), Color.white.opacity(0.25)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: Color.black.opacity(0.28), radius: 6, x: 0, y: 2)
        .task(id: avatarURL) {
            guard let avatarURL, !avatarURL.isEmpty else {
                remoteImage = nil
                return
            }
            if let hit = HarborAvatarStore.shared.cachedRemote(for: avatarURL) {
                remoteImage = hit
                return
            }
            let fetched = await HarborAvatarStore.shared.loadRemote(from: avatarURL)
            if !Task.isCancelled {
                remoteImage = fetched
            }
        }
    }
}

/// 查询余额或套餐时的液态脉冲光点动画
private struct QuotaQueryPulseDots: View {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            dots(tick: 0)
        } else {
            TimelineView(.periodic(from: .now, by: 0.22)) { timeline in
                let tick = Int(timeline.date.timeIntervalSinceReferenceDate / 0.22) % 3
                dots(tick: tick)
            }
        }
    }

    private func dots(tick: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                let active = reduceMotion ? true : (tick == i)
                Circle()
                    .fill(tint.opacity(active ? 0.95 : 0.30))
                    .frame(width: 5.5, height: 5.5)
                    .scaleEffect(active ? 1.25 : 0.85)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: tick)
            }
        }
    }
}

private struct HoloCardCeremonyBanner: View {
    let ceremony: AIAccountCeremony
    let isDark: Bool

    var body: some View {
        let tier = ceremony.tier
        HStack(spacing: 6) {
            Image(systemName: ceremony.isUpgrade ? "crown.fill" : "sparkles")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tier.accentTextColor(isDark: true))
            Text(ceremony.headline)
                .harborFont(11, weight: .semibold, design: .rounded)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            Capsule()
                .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(isDark ? 0.88 : 0.82))
                .overlay(
                    Capsule()
                        .strokeBorder(tier.accentGlow.opacity(0.50), lineWidth: 0.85)
                )
        }
        .shadow(color: tier.accentGlow.opacity(0.24), radius: 12, x: 0, y: 4)
    }
}

/// 严格与卡片共面的 3D 表面礼遇光效 + 星芒粒子：
/// 使用 GeometryReader + Canvas 严格锁定在卡片实际尺寸内（绝不撑大卡片或错位），
/// 在卡片 3D 透视平面内绘制双道金属扫光、贴边流光与星芒粒子爆发。
private struct HoloCardInSurfaceSheen: View {
    let tier: AIAccountCardTier
    let token: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date.distantPast
    @State private var finished = true

    private struct SparkSeed {
        let u: CGFloat
        let v: CGFloat
        let vx: CGFloat
        let vy: CGFloat
        let radius: CGFloat
        let delay: Double
        let isStar: Bool
        let phase: Double
    }

    private static let sparks: [SparkSeed] = [
        SparkSeed(u: 0.12, v: 0.24, vx: 14, vy: -10, radius: 4.8, delay: 0.04, isStar: true,  phase: 0.2),
        SparkSeed(u: 0.18, v: 0.68, vx: 10, vy: -14, radius: 2.2, delay: 0.08, isStar: false, phase: 1.1),
        SparkSeed(u: 0.24, v: 0.40, vx: 18, vy: -8,  radius: 5.4, delay: 0.12, isStar: true,  phase: 2.3),
        SparkSeed(u: 0.28, v: 0.80, vx: 12, vy: -16, radius: 2.0, delay: 0.15, isStar: false, phase: 3.4),
        SparkSeed(u: 0.34, v: 0.18, vx: 16, vy: 8,   radius: 4.2, delay: 0.18, isStar: true,  phase: 0.9),
        SparkSeed(u: 0.38, v: 0.56, vx: 20, vy: -12, radius: 2.6, delay: 0.22, isStar: false, phase: 4.1),
        SparkSeed(u: 0.44, v: 0.32, vx: 15, vy: -15, radius: 5.8, delay: 0.26, isStar: true,  phase: 1.8),
        SparkSeed(u: 0.48, v: 0.74, vx: 18, vy: -9,  radius: 2.4, delay: 0.30, isStar: false, phase: 5.0),
        SparkSeed(u: 0.54, v: 0.20, vx: 12, vy: 10,  radius: 4.6, delay: 0.34, isStar: true,  phase: 2.7),
        SparkSeed(u: 0.58, v: 0.48, vx: 22, vy: -11, radius: 2.8, delay: 0.38, isStar: false, phase: 0.5),
        SparkSeed(u: 0.62, v: 0.82, vx: 14, vy: -18, radius: 4.4, delay: 0.42, isStar: true,  phase: 3.9),
        SparkSeed(u: 0.68, v: 0.28, vx: 19, vy: -10, radius: 2.2, delay: 0.46, isStar: false, phase: 1.4),
        SparkSeed(u: 0.72, v: 0.62, vx: 16, vy: -14, radius: 5.6, delay: 0.50, isStar: true,  phase: 4.6),
        SparkSeed(u: 0.78, v: 0.16, vx: 10, vy: 12,  radius: 2.1, delay: 0.54, isStar: false, phase: 2.1),
        SparkSeed(u: 0.82, v: 0.44, vx: 14, vy: -12, radius: 5.0, delay: 0.58, isStar: true,  phase: 5.4),
        SparkSeed(u: 0.86, v: 0.76, vx: 8,  vy: -16, radius: 2.5, delay: 0.62, isStar: false, phase: 0.8),
        SparkSeed(u: 0.90, v: 0.30, vx: 6,  vy: -10, radius: 4.2, delay: 0.66, isStar: true,  phase: 3.2),
        SparkSeed(u: 0.16, v: 0.50, vx: 16, vy: 6,   radius: 1.9, delay: 0.10, isStar: false, phase: 4.8),
        SparkSeed(u: 0.32, v: 0.66, vx: 14, vy: -6,  radius: 3.8, delay: 0.24, isStar: true,  phase: 1.6),
        SparkSeed(u: 0.50, v: 0.38, vx: 20, vy: 8,   radius: 2.3, delay: 0.36, isStar: false, phase: 2.9),
        SparkSeed(u: 0.66, v: 0.52, vx: 15, vy: -8,  radius: 4.0, delay: 0.48, isStar: true,  phase: 5.1),
        SparkSeed(u: 0.80, v: 0.60, vx: 11, vy: 7,   radius: 2.0, delay: 0.60, isStar: false, phase: 0.4),
        SparkSeed(u: 0.22, v: 0.14, vx: 15, vy: 10,  radius: 2.1, delay: 0.14, isStar: false, phase: 3.7),
        SparkSeed(u: 0.74, v: 0.86, vx: 12, vy: -14, radius: 3.6, delay: 0.52, isStar: true,  phase: 2.0),
    ]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || token == 0 || finished)) { timeline in
                let elapsed = timeline.date.timeIntervalSince(startedAt)
                if !finished, token > 0, elapsed >= 0, elapsed < 1.85 {
                    let sweepP = min(1.0, elapsed / 1.15)
                    let easedSweep = sweepP < 0.5 ? 2 * sweepP * sweepP : 1 - pow(-2 * sweepP + 2, 2) / 2
                    let rimP = min(1.0, elapsed / 1.75)
                    let rimAngle = -110.0 + rimP * 420.0
                    let rimAlpha = sin(rimP * .pi)

                    ZStack {
                        Canvas { context, size in
                            let cardRect = CGRect(origin: .zero, size: size)
                            let cardPath = Path(roundedRect: cardRect, cornerRadius: 20, style: .continuous)
                            context.clip(to: cardPath)
                            context.blendMode = .plusLighter

                            // 1. 严格贴合卡面尺寸的双道斜向金属扫光
                            if sweepP < 1.0 {
                                let sweepAlpha = sin(sweepP * .pi)
                                let travel = size.width + size.height * 0.75 + 140
                                let centerX = -70 - size.height * 0.35 + CGFloat(easedSweep) * travel
                                let bandDiag = hypot(size.width, size.height) + 40

                                var mainCtx = context
                                mainCtx.translateBy(x: centerX, y: size.height * 0.5)
                                mainCtx.rotate(by: .degrees(22))
                                let mainRect = CGRect(x: -44, y: -bandDiag * 0.5, width: 88, height: bandDiag)
                                mainCtx.fill(
                                    Path(mainRect),
                                    with: .linearGradient(
                                        Gradient(stops: [
                                            .init(color: .clear, location: 0.0),
                                            .init(color: tier.accentGlow.opacity(0.24 * sweepAlpha), location: 0.32),
                                            .init(color: Color.white.opacity(0.46 * sweepAlpha), location: 0.50),
                                            .init(color: tier.accentGlow.opacity(0.24 * sweepAlpha), location: 0.68),
                                            .init(color: .clear, location: 1.0),
                                        ]),
                                        startPoint: CGPoint(x: mainRect.minX, y: 0),
                                        endPoint: CGPoint(x: mainRect.maxX, y: 0)
                                    )
                                )

                                var trailCtx = context
                                trailCtx.translateBy(x: centerX - 54, y: size.height * 0.5)
                                trailCtx.rotate(by: .degrees(22))
                                let trailRect = CGRect(x: -13, y: -bandDiag * 0.5, width: 26, height: bandDiag)
                                trailCtx.fill(
                                    Path(trailRect),
                                    with: .linearGradient(
                                        Gradient(stops: [
                                            .init(color: .clear, location: 0.0),
                                            .init(color: Color.white.opacity(0.22 * sweepAlpha), location: 0.50),
                                            .init(color: .clear, location: 1.0),
                                        ]),
                                        startPoint: CGPoint(x: trailRect.minX, y: 0),
                                        endPoint: CGPoint(x: trailRect.maxX, y: 0)
                                    )
                                )
                            }

                            // 2. 共面礼遇粒子爆发（沿扫光波前绽放四芒星与星尘，严格裁切在卡面内）
                            for (idx, seed) in Self.sparks.enumerated() {
                                let localT = elapsed - seed.delay
                                guard localT > 0, localT < 1.15 else { continue }
                                let p = localT / 1.15
                                let easeOut = 1.0 - pow(1.0 - p, 2.6)
                                let fade = sin(min(1.0, p) * .pi)
                                let twinkle = 0.68 + 0.32 * sin(localT * 11.0 + seed.phase)
                                let alpha = fade * twinkle
                                let x = seed.u * size.width + seed.vx * CGFloat(easeOut)
                                let y = seed.v * size.height + seed.vy * CGFloat(easeOut)
                                let tint: Color = idx % 3 == 0 ? .white : tier.accentGlow

                                if seed.isStar {
                                    let r = seed.radius * CGFloat(0.45 + 0.70 * sin(min(1.0, p) * .pi))
                                    let haloR = r * 1.9
                                    context.fill(
                                        Path(ellipseIn: CGRect(x: x - haloR, y: y - haloR, width: haloR * 2, height: haloR * 2)),
                                        with: .color(tier.accentGlow.opacity(0.24 * alpha))
                                    )
                                    var star = Path()
                                    star.move(to: CGPoint(x: x, y: y - r))
                                    star.addQuadCurve(to: CGPoint(x: x + r, y: y), control: CGPoint(x: x + r * 0.16, y: y - r * 0.16))
                                    star.addQuadCurve(to: CGPoint(x: x, y: y + r), control: CGPoint(x: x + r * 0.16, y: y + r * 0.16))
                                    star.addQuadCurve(to: CGPoint(x: x - r, y: y), control: CGPoint(x: x - r * 0.16, y: y + r * 0.16))
                                    star.addQuadCurve(to: CGPoint(x: x, y: y - r), control: CGPoint(x: x - r * 0.16, y: y - r * 0.16))
                                    star.closeSubpath()
                                    context.fill(star, with: .color(tint.opacity(0.95 * alpha)))
                                } else {
                                    let d = seed.radius * CGFloat(0.7 + 0.5 * fade)
                                    let glowD = d * 3.0
                                    context.fill(
                                        Path(ellipseIn: CGRect(x: x - glowD * 0.5, y: y - glowD * 0.5, width: glowD, height: glowD)),
                                        with: .color(tier.accentGlow.opacity(0.22 * alpha))
                                    )
                                    context.fill(
                                        Path(ellipseIn: CGRect(x: x - d * 0.5, y: y - d * 0.5, width: d, height: d)),
                                        with: .color(tint.opacity(0.92 * alpha))
                                    )
                                }
                            }
                        }

                        // 3. 共面流光描边：尺寸与卡片完全一致
                        shape
                            .strokeBorder(
                                AngularGradient(
                                    stops: [
                                        .init(color: .clear, location: 0.0),
                                        .init(color: tier.accentGlow.opacity(0.65 * rimAlpha), location: 0.14),
                                        .init(color: Color.white.opacity(0.92 * rimAlpha), location: 0.22),
                                        .init(color: tier.accentGlow.opacity(0.50 * rimAlpha), location: 0.30),
                                        .init(color: .clear, location: 0.44),
                                        .init(color: .clear, location: 1.0),
                                    ],
                                    center: .center,
                                    startAngle: .degrees(rimAngle),
                                    endAngle: .degrees(rimAngle + 360)
                                ),
                                lineWidth: 1.8
                            )
                            .blendMode(.plusLighter)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipShape(shape)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            if token > 0 {
                finished = false
                startedAt = Date()
            }
        }
        .onChange(of: token) { _, newValue in
            if newValue > 0 {
                finished = false
                startedAt = Date()
            } else {
                finished = true
            }
        }
        .task(id: startedAt) {
            guard token > 0, !finished else { return }
            try? await Task.sleep(for: .seconds(1.9))
            if !Task.isCancelled {
                finished = true
            }
        }
    }
}

// MARK: - Holographic Floating Account Card

private struct HoloCompactBrushedLines: View, Equatable {
    let isDark: Bool

    var body: some View {
        Canvas { context, size in
            let baseInk = isDark ? Color.white : Color.black
            // 1. 细腻阳极氧化金属喷砂微颗粒（确定性分布，静态离屏缓存仅绘制一次）
            var lightSpecks = Path()
            var darkSpecks = Path()
            var seed: UInt64 = 0x51A7_9E37
            let speckCount = 260
            for i in 0..<speckCount {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let rx = CGFloat((seed >> 33) & 0x7FFF) / 32767.0 * size.width
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let ry = CGFloat((seed >> 33) & 0x7FFF) / 32767.0 * size.height
                let r = CGRect(x: rx, y: ry, width: 1.0, height: 1.0)
                if i % 2 == 0 { lightSpecks.addRect(r) } else { darkSpecks.addRect(r) }
            }
            context.fill(lightSpecks, with: .color(Color.white.opacity(isDark ? 0.055 : 0.085)))
            context.fill(darkSpecks, with: .color(Color.black.opacity(isDark ? 0.14 : 0.048)))

            // 2. 精密 45° 建筑感微拉丝斜纹 + 1px 刻蚀微凹影（合批绘制）
            let step: CGFloat = 5.0
            let diag = size.width + size.height
            var x: CGFloat = -size.height
            var primary = Path()
            var shadow = Path()
            while x < diag {
                primary.move(to: CGPoint(x: x, y: 0))
                primary.addLine(to: CGPoint(x: x + size.height, y: size.height))
                shadow.move(to: CGPoint(x: x + 0.65, y: 0.65))
                shadow.addLine(to: CGPoint(x: x + size.height + 0.65, y: size.height + 0.65))
                x += step
            }
            context.stroke(shadow, with: .color(Color.black.opacity(isDark ? 0.15 : 0.048)), lineWidth: 0.55)
            context.stroke(primary, with: .color(baseInk.opacity(isDark ? 0.072 : 0.055)), lineWidth: 0.55)
        }
        .allowsHitTesting(false)
    }
}

/// A native SwiftUI take on holo-card-studio's layered card language:
/// a receding sanctuary backdrop, a drifting contact shadow, a lifted subject
/// with a lit rim, plus rainbow diffraction and foreground star dust.
private struct HoloFloatAccountCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var unit = CGPoint(x: 0.5, y: 0.5)
    @State private var cardSize = CGSize(width: 300, height: 45)
    @State private var hovered = false
    @State private var hoverAmount: Double = 0
    @State private var tiltX: Double = 0
    @State private var tiltY: Double = 0
    private let brandID: String
    private let tier: AIAccountCardTier
    private let onTap: (() -> Void)?
    private let content: Content

    init(brandID: String = "", tier: AIAccountCardTier = .plus, onTap: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.brandID = brandID
        self.tier = tier
        self.onTap = onTap
        self.content = content()
    }

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        let card = content
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .background {
                ZStack {
                    // 1. 钛金属/黑曜石材质基底
                    shape.fill(
                        LinearGradient(
                            stops: tier.surfaceStops(isDark: isDark),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    // 2. 精密 45° 建筑感微拉丝暗纹（静态离屏缓存为单张 Metal 纹理，悬浮零重绘）
                    HoloCompactBrushedLines(isDark: isDark)
                        .equatable()
                        .drawingGroup(opaque: false)
                        .opacity(0.86 + 0.14 * hoverAmount)
                    // 3. 阳极氧化金属斜向绸缎光带（单色柔光，随鼠标轻盈流动且无抽动）
                    HoloCompactSatinSheen(unit: unit, hoverAmount: hoverAmount, tier: tier, isDark: isDark)
                        .allowsHitTesting(false)
                    // 4. 右侧极克制的半隐品牌几何暗纹（移除离屏遮罩，降低每帧 GPU 合成开销）
                    if !brandID.isEmpty && tier != .locked {
                        let isMonoDarkGlyph = isDark && ["codex", "openai", "gpt"].contains(brandID.lowercased())
                        QuotaBrandGlyph(
                            id: brandID,
                            size: 64,
                            tint: tier == .flagship
                                ? Color(red: 1.0, green: 0.86, blue: 0.52)
                                : (isDark ? Color.white : Color.black)
                        )
                        .modifier(ConditionalColorInvert(enabled: isMonoDarkGlyph && tier != .flagship))
                        .saturation(0)
                        .opacity(isDark ? 0.055 : 0.045)
                        .offset(x: 82 - CGFloat(tiltY) * 0.55, y: 14 + CGFloat(tiltX) * 0.45)
                        .allowsHitTesting(false)
                    }
                }
            }
            .clipShape(shape)
            // 5. 顶部 1px CNC 金属倒角高光线
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [
                        .clear,
                        Color.white.opacity((isDark ? 0.28 : 0.65) + 0.16 * hoverAmount),
                        tier.accentGlow.opacity((isDark ? 0.22 : 0.26) + 0.18 * hoverAmount),
                        .clear,
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 0.85)
                .padding(.horizontal, 14)
                .allowsHitTesting(false)
            }
            // 6. 精致双层金属轮廓描边
            .overlay {
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity((isDark ? 0.22 : 0.54) + 0.16 * hoverAmount),
                                Color.white.opacity((isDark ? 0.07 : 0.14) + 0.05 * hoverAmount),
                                tier.accentGlow.opacity((isDark ? 0.18 : 0.22) + 0.22 * hoverAmount),
                            ],
                            startPoint: UnitPoint(x: 0.15 + Double(tiltY) * 0.025, y: 0),
                            endPoint: UnitPoint(x: 0.85 - Double(tiltY) * 0.025, y: 1)
                        ),
                        lineWidth: tier == .flagship ? 1.05 : 0.85
                    )
            }
            // 单矩阵正交安全 3D 透视倾角（乘以 hoverAmount 使移入/移动/移出全程无跳变，零双透视裁剪）
            .modifier(HarborCard3DTiltEffect(tiltX: tiltX * hoverAmount, tiltY: tiltY * hoverAmount, perspectiveDistance: 720))
            .scaleEffect(1.0 + 0.008 * hoverAmount)
            .offset(y: -1.2 * hoverAmount)
            .allowsHitTesting(false)

        // 将命中区域与悬浮跟踪放在静止外层容器上，避免 3D 倾角/位移动画干扰鼠标点击识别
        return card
            // 零模糊开销的柔焦接触阴影（消除每帧动态高斯核重建导致的悬浮掉帧）
            .background {
                EllipticalGradient(
                    stops: [
                        .init(color: Color.black.opacity(isDark ? (0.34 + 0.14 * hoverAmount) : (0.11 + 0.06 * hoverAmount)), location: 0.0),
                        .init(color: Color.black.opacity(isDark ? (0.14 + 0.06 * hoverAmount) : (0.04 + 0.02 * hoverAmount)), location: 0.58),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: .center,
                    startRadiusFraction: 0.05,
                    endRadiusFraction: 0.58
                )
                .padding(-12)
                .scaleEffect(x: 0.98 + 0.02 * hoverAmount, y: 0.94 + 0.02 * hoverAmount)
                .offset(x: -tiltY * 0.9, y: 5.5 + tiltX * 0.6 + hoverAmount * 1.5)
                .allowsHitTesting(false)
            }
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { cardSize = proxy.size }
                        .onChange(of: proxy.size) { _, size in cardSize = size }
                }
            }
            .contentShape(shape)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let nextUnit = CGPoint(
                        x: min(1, max(0, point.x / max(1, cardSize.width))),
                        y: min(1, max(0, point.y / max(1, cardSize.height)))
                    )
                    let targetX = Double(0.5 - nextUnit.y) * 6.5
                    let targetY = Double(nextUnit.x - 0.5) * 8.5
                    if !hovered {
                        hovered = true
                        withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88)) {
                            hoverAmount = 1
                            unit = nextUnit
                            tiltX = targetX
                            tiltY = targetY
                        }
                    } else {
                        // 悬浮跟手时直接更新，避免每像素触发叠加 Spring 事务造成掉帧
                        unit = nextUnit
                        tiltX = targetX
                        tiltY = targetY
                    }
                case .ended:
                    hovered = false
                    withAnimation(reduceMotion ? nil : .spring(response: 0.62, dampingFraction: 0.94)) {
                        hoverAmount = 0
                        tiltX = 0
                        tiltY = 0
                        unit = CGPoint(x: 0.5, y: 0.5)
                    }
                }
            }
            .accessibilityElement(children: .contain)
    }
}

private struct HoloCardFoil: View {
    let unit: CGPoint
    let strength: Double
    var tier: AIAccountCardTier = .plus
    var isDark: Bool = true

    var body: some View {
        GeometryReader { _ in
            let shift = Double(unit.x - 0.5)
            AngularGradient(
                colors: tier.foilColors(isDark: isDark),
                center: UnitPoint(x: unit.x, y: unit.y),
                startAngle: .degrees(-50 + shift * 80),
                endAngle: .degrees(310 + shift * 80)
            )
            .blur(radius: 5)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .white.opacity(0.85), location: max(0.04, min(0.86, unit.x - 0.16))),
                        .init(color: .white.opacity(0.18), location: min(0.96, unit.x + 0.20)),
                        .init(color: .clear, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
            .opacity(0.62 * strength)
        }
        .allowsHitTesting(false)
    }
}

private struct HoloCardStarDust: View {
    let unit: CGPoint
    let hovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Mote {
        let x: CGFloat
        let y: CGFloat
        let size: CGFloat
        let glow: CGFloat
        let speed: CGFloat
        let phase: CGFloat
    }

    private static let dust: [Mote] = [
        Mote(x: 0.05, y: 0.22, size: 1.7, glow: 0.95, speed: 0.42, phase: 0.3),
        Mote(x: 0.10, y: 0.70, size: 1.2, glow: 0.62, speed: 0.31, phase: 1.7),
        Mote(x: 0.16, y: 0.40, size: 2.0, glow: 0.82, speed: 0.37, phase: 2.8),
        Mote(x: 0.22, y: 0.82, size: 1.1, glow: 0.50, speed: 0.26, phase: 4.2),
        Mote(x: 0.28, y: 0.16, size: 1.5, glow: 0.74, speed: 0.46, phase: 0.9),
        Mote(x: 0.34, y: 0.56, size: 2.3, glow: 0.98, speed: 0.34, phase: 5.1),
        Mote(x: 0.40, y: 0.30, size: 1.1, glow: 0.55, speed: 0.29, phase: 3.4),
        Mote(x: 0.46, y: 0.78, size: 1.6, glow: 0.72, speed: 0.41, phase: 1.1),
        Mote(x: 0.52, y: 0.20, size: 2.1, glow: 0.90, speed: 0.36, phase: 4.8),
        Mote(x: 0.57, y: 0.62, size: 1.2, glow: 0.58, speed: 0.28, phase: 2.2),
        Mote(x: 0.63, y: 0.38, size: 1.8, glow: 0.80, speed: 0.44, phase: 0.6),
        Mote(x: 0.69, y: 0.80, size: 1.0, glow: 0.48, speed: 0.25, phase: 3.9),
        Mote(x: 0.74, y: 0.18, size: 2.2, glow: 0.92, speed: 0.39, phase: 1.9),
        Mote(x: 0.80, y: 0.58, size: 1.4, glow: 0.66, speed: 0.33, phase: 4.5),
        Mote(x: 0.86, y: 0.32, size: 1.9, glow: 0.84, speed: 0.45, phase: 2.5),
        Mote(x: 0.91, y: 0.72, size: 1.2, glow: 0.60, speed: 0.30, phase: 5.6),
        Mote(x: 0.95, y: 0.24, size: 1.5, glow: 0.70, speed: 0.40, phase: 3.1),
        Mote(x: 0.50, y: 0.48, size: 1.8, glow: 0.76, speed: 0.32, phase: 0.1),
    ]

    private static let spectrum: [Color] = [
        .white,
        Color(red: 0.58, green: 0.94, blue: 1.0),
        Color(red: 1.0, green: 0.70, blue: 0.86),
        Color(red: 1.0, green: 0.88, blue: 0.58),
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: hovered ? 24 : 8), paused: reduceMotion || !hovered)) { timeline in
            Canvas { context, size in
                let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                let dx = CGFloat(unit.x - 0.5) * 15
                let dy = CGFloat(unit.y - 0.5) * 8

                for (index, mote) in Self.dust.enumerated() {
                    let driftX = sin(t * Double(mote.speed) + Double(mote.phase)) * 0.010
                    let driftY = cos(t * Double(mote.speed) * 0.82 + Double(mote.phase)) * 0.030
                    let x = (mote.x + CGFloat(driftX)) * size.width + dx * mote.glow
                    let y = (mote.y + CGFloat(driftY)) * size.height + dy * mote.glow
                    let twinkle = 0.68 + 0.32 * sin(t * 1.7 + Double(mote.phase) * 1.3)
                    let alpha = (hovered ? 1.0 : 0.66) * Double(mote.glow) * twinkle
                    let tint = Self.spectrum[index % Self.spectrum.count]
                    let glowSide = mote.size * 3.4

                    context.fill(
                        Path(ellipseIn: CGRect(x: x - glowSide / 2, y: y - glowSide / 2,
                                               width: glowSide, height: glowSide)),
                        with: .color(tint.opacity(0.16 * alpha))
                    )
                    context.fill(
                        Path(ellipseIn: CGRect(x: x - mote.size / 2, y: y - mote.size / 2,
                                               width: mote.size, height: mote.size)),
                        with: .color(tint.opacity(min(1, 1.05 * alpha)))
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct QuotaMetallicMiniCard: View {
    let id: String
    var tier: AIAccountCardTier = .plus
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isLocked = tier == .locked
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let isMonoDarkGlyph = isDark && ["codex", "openai", "gpt"].contains(id.lowercased())

        ZStack {
            shape.fill(
                LinearGradient(
                    stops: tier.surfaceStops(isDark: isDark),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color.white.opacity(isDark ? 0.24 : 0.48), location: 0.44),
                    .init(color: tier.accentGlow.opacity(isDark ? 0.28 : 0.22), location: 0.62),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .clipShape(shape)

            if isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDark ? Color.white.opacity(0.56) : Color.black.opacity(0.48))
            } else {
                VStack(spacing: 0) {
                    HStack {
                        RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                            .fill(
                                LinearGradient(
                                    stops: tier.chipStops(isDark: isDark),
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                                    .strokeBorder(Color.white.opacity(isDark ? 0.45 : 0.72), lineWidth: 0.45)
                            )
                            .frame(width: 11, height: 7.5)
                        Spacer(minLength: 0)
                        Circle()
                            .fill(tier.accentGlow.opacity(0.85))
                            .frame(width: 3.2, height: 3.2)
                    }
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 0.8)
                            .fill(Color.white.opacity(isDark ? 0.28 : 0.45))
                            .frame(width: 14, height: 1.6)
                        Spacer(minLength: 0)
                        QuotaBrandGlyph(
                            id: id,
                            size: 12.5,
                            tint: tier == .flagship
                                ? Color(red: 1.0, green: 0.88, blue: 0.56)
                                : (isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.72))
                        )
                        .modifier(ConditionalColorInvert(enabled: isMonoDarkGlyph && tier != .flagship))
                    }
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 4.5)
            }
        }
        .overlay(
            shape.strokeBorder(
                AngularGradient(
                    colors: tier.rimColors(isDark: isDark),
                    center: .center
                ),
                lineWidth: tier == .flagship ? 1.0 : 0.8
            )
        )
        .frame(width: 50, height: 32)
        .shadow(color: Color.black.opacity(isDark ? 0.36 : 0.14), radius: 3.5, x: 0, y: 1.5)
        .shadow(color: tier.accentGlow.opacity(isLocked ? 0.08 : 0.26), radius: 4, x: 0, y: 1)
        .accessibilityHidden(true)
    }
}

// MARK: - Expanded 3D Holographic Membership Card

/// Full-size interactive 3D holographic floating card shown when tapping the compact account strip.
/// Combines multi-axis 3D tilt, floating levitation, sweeping rainbow foil, cursor specular spotlight,
/// laser-etched micro-refraction lines, rotating prismatic rim, and multi-depth star-dust + sparkle particles.
@MainActor
enum AgentGoogleAuthHelper {
    static var isAntigravityInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") != nil
            || resolvedExecutable("agy") != nil
    }

    static var isGeminiCLIInstalled: Bool {
        resolvedExecutable("gemini") != nil
    }

    static var hasGeminiOAuthCredentials: Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/oauth_creds.json").path
        return FileManager.default.fileExists(atPath: path)
    }

    static func resolvedExecutable(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/\(name)",
            "\(home)/.gemini/antigravity/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func clearQuotaCachesAndRefresh() {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".multiagent-notch", isDirectory: true)
        for file in ["antigravity-usage-cache.json", "gemini-oauth-usage-cache.json", "token-history-cache.json"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(file))
        }
        UnifiedActivities.shared.reloadAgentUsage()
    }

    static func authorizeAntigravity() {
        clearQuotaCachesAndRefresh()
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") {
            NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
            return
        }
        if let agy = resolvedExecutable("agy") {
            runInTerminal("\"\(agy)\" /usage")
            return
        }
        if let url = URL(string: "https://antigravity.google") {
            NSWorkspace.shared.open(url)
        }
    }

    static func authorizeGemini() {
        clearQuotaCachesAndRefresh()
        if let gemini = resolvedExecutable("gemini") {
            runInTerminal("\"\(gemini)\"")
            return
        }
        if let agy = resolvedExecutable("agy") {
            runInTerminal("\"\(agy)\" /usage")
            return
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") {
            NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
            return
        }
        runInTerminal("npx -y @google/gemini-cli")
    }

    private static func runInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        if let appleScript = NSAppleScript(source: script) {
            var error: NSDictionary?
            appleScript.executeAndReturnError(&error)
        }
    }
}

private struct HoloCardMetallicChip: View {
    let isDark: Bool
    var tier: AIAccountCardTier = .plus

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    stops: tier.chipStops(isDark: isDark),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            Canvas { context, size in
                let line = Color.black.opacity(tier == .flagship ? 0.30 : (isDark ? 0.34 : 0.24))
                var p = Path()
                p.move(to: CGPoint(x: 0, y: size.height * 0.36))
                p.addLine(to: CGPoint(x: size.width, y: size.height * 0.36))
                p.move(to: CGPoint(x: 0, y: size.height * 0.64))
                p.addLine(to: CGPoint(x: size.width, y: size.height * 0.64))
                p.move(to: CGPoint(x: size.width * 0.34, y: 0))
                p.addLine(to: CGPoint(x: size.width * 0.34, y: size.height))
                p.move(to: CGPoint(x: size.width * 0.66, y: 0))
                p.addLine(to: CGPoint(x: size.width * 0.66, y: size.height))
                context.stroke(p, with: .color(line), lineWidth: 0.65)
            }
            shape.strokeBorder(
                tier == .flagship
                    ? Color(red: 1.0, green: 0.94, blue: 0.72).opacity(0.68)
                    : Color.white.opacity(isDark ? 0.36 : 0.72),
                lineWidth: 0.7
            )
        }
        .frame(width: 30, height: 22)
        .shadow(color: tier.accentGlow.opacity(isDark ? 0.32 : 0.16), radius: 2.5, x: 0, y: 1)
        .accessibilityHidden(true)
    }
}

private struct HoloCardSubtleHeatmap: View, Equatable {
    let points: [AgentDailyUsagePoint]
    let isDark: Bool

    private static let weeks = 22
    private static let rows = 7
    @State private var levelsCache = QuotaDayCache<[AgentDailyUsagePoint], [[Int]]>()

    static func == (lhs: HoloCardSubtleHeatmap, rhs: HoloCardSubtleHeatmap) -> Bool {
        lhs.isDark == rhs.isDark && lhs.points == rhs.points
    }

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var body: some View {
        let levels = levelsCache.resolve(points, build: buildLevels)
        let ink = isDark ? Color.white : Color(red: 0.08, green: 0.14, blue: 0.24)
        // 将纵向渐隐直接烘焙进格子透明度 + drawingGroup 离屏缓存，彻底消除 60/120fps 每帧 DateFormatter 与 .mask 开销
        let rowFade: [Double] = [0.16, 0.48, 0.74, 0.88, 0.92, 0.68, 0.34]
        Canvas { context, size in
            let cols = CGFloat(Self.weeks)
            let rCount = CGFloat(Self.rows)
            let gap: CGFloat = 3.0
            let cellW = (size.width - gap * (cols - 1)) / cols
            let cellH = (size.height - gap * (rCount - 1)) / rCount
            let side = max(2, min(cellW, cellH))
            let totalW = cols * side + (cols - 1) * gap
            let totalH = rCount * side + (rCount - 1) * gap
            let originX = (size.width - totalW) * 0.5
            let originY = (size.height - totalH) * 0.5
            let step = side + gap
            let globalOpacity = isDark ? 0.42 : 0.34

            for col in 0..<Self.weeks {
                for row in 0..<Self.rows {
                    let lv = levels[col][row]
                    if lv < 0 { continue }
                    let rect = CGRect(x: originX + CGFloat(col) * step, y: originY + CGFloat(row) * step, width: side, height: side)
                    let baseAlpha: Double = switch lv {
                    case 0: isDark ? 0.065 : 0.055
                    case 1: isDark ? 0.20 : 0.16
                    case 2: isDark ? 0.34 : 0.28
                    case 3: isDark ? 0.50 : 0.42
                    default: isDark ? 0.72 : 0.58
                    }
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: 2.0),
                        with: .color(ink.opacity(baseAlpha * rowFade[row] * globalOpacity))
                    )
                }
            }
        }
        .drawingGroup(opaque: false)
        .allowsHitTesting(false)
    }

    private func buildLevels(calendar cal: Calendar, today: Date) -> [[Int]] {
        let weekdayIndex = (cal.component(.weekday, from: today) + 5) % 7
        let currentWeekStart = cal.date(byAdding: .day, value: -weekdayIndex, to: today) ?? today
        let gridStart = cal.date(byAdding: .day, value: -(Self.weeks - 1) * 7, to: currentWeekStart) ?? today

        var tokenMap: [String: Double] = [:]
        for pt in points {
            tokenMap[pt.dayKey, default: 0] += Double(pt.tokens)
        }
        let fmt = Self.dayKeyFormatter
        fmt.timeZone = cal.timeZone
        var rawValues = Array(repeating: Array(repeating: 0.0, count: Self.rows), count: Self.weeks)
        var isFuture = Array(repeating: Array(repeating: false, count: Self.rows), count: Self.weeks)
        for col in 0..<Self.weeks {
            for row in 0..<Self.rows {
                guard let date = cal.date(byAdding: .day, value: col * 7 + row, to: gridStart) else { continue }
                if date > today {
                    isFuture[col][row] = true
                } else {
                    rawValues[col][row] = tokenMap[fmt.string(from: date)] ?? 0
                }
            }
        }
        let positiveLogs = rawValues.flatMap { $0 }.filter { $0 > 0 }.map { log1p($0) }
        let maxLog = positiveLogs.max() ?? 1
        let minLog = positiveLogs.min() ?? 0
        let span = max(0.5, maxLog - minLog)

        var levels = Array(repeating: Array(repeating: 0, count: Self.rows), count: Self.weeks)
        for col in 0..<Self.weeks {
            for row in 0..<Self.rows {
                if isFuture[col][row] {
                    levels[col][row] = -1
                } else {
                    let v = rawValues[col][row]
                    if v <= 0 {
                        levels[col][row] = 0
                    } else {
                        let norm = (log1p(v) - minLog) / span
                        levels[col][row] = norm >= 0.78 ? 4 : norm >= 0.50 ? 3 : norm >= 0.22 ? 2 : 1
                    }
                }
            }
        }
        return levels
    }
}

private struct ConditionalColorInvert: ViewModifier {
    let enabled: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.colorInvert()
        } else {
            content
        }
    }
}

/// 真实二阶阻尼弹簧刚体物理引擎：统一以单 120Hz 时钟驱动卡片倾角、正反 3D 翻转弹簧、浮起高度与光晕坐标，
/// 彻底消除 SwiftUI 翻转动画与 CADisplayLink 切换时的顿挫、跳变与多定时器冲突。
private final class HoloCardPhysicsEngine {
    // 目标态（由未变换外框的事件直接写入，不触发任何 SwiftUI withAnimation 事务或父视图重算）
    var targetHovered: Double = 0
    var targetLightX: Double = 0.5
    var targetLightY: Double = 0.5
    var targetTiltX: Double = 0
    var targetTiltY: Double = 0
    var targetFlipAngle: Double = 0

    // 刚体实时物理态（位置 + 速度）
    private(set) var hover: Double = 0
    private var vHover: Double = 0

    private(set) var lightX: Double = 0.5
    private var vLightX: Double = 0
    private(set) var lightY: Double = 0.5
    private var vLightY: Double = 0

    private(set) var tiltX: Double = 0
    private var vTiltX: Double = 0
    private(set) var tiltY: Double = 0
    private var vTiltY: Double = 0
    private(set) var flipAngle: Double = 0
    private(set) var vFlipAngle: Double = 0
    private(set) var rimPhase: Double = 0

    private var lastTimestamp: TimeInterval = 0

    func setPointer(x: Double, y: Double) {
        let clampedX = min(1.0, max(0.0, x))
        let clampedY = min(1.0, max(0.0, y))
        targetHovered = 1.0
        targetLightX = clampedX
        targetLightY = clampedY
        targetTiltX = (0.5 - clampedY) * 14.5
        targetTiltY = (clampedX - 0.5) * 17.0
    }

    func endPointer() {
        targetHovered = 0.0
        targetLightX = 0.5
        targetLightY = 0.5
        targetTiltX = 0.0
        targetTiltY = 0.0
    }

    func toggleFlip(reduceMotion: Bool) {
        let nextTarget = targetFlipAngle < 90.0 ? 180.0 : 0.0
        targetFlipAngle = nextTarget
        if reduceMotion {
            flipAngle = nextTarget
            vFlipAngle = 0
        } else {
            let dir = nextTarget > flipAngle ? 1.0 : -1.0
            vFlipAngle += dir * 105.0
        }
    }

    func resetAll() {
        targetHovered = 0.0
        targetLightX = 0.5
        targetLightY = 0.5
        targetTiltX = 0.0
        targetTiltY = 0.0
        targetFlipAngle = 0.0
        hover = 0.0
        vHover = 0.0
        lightX = 0.5
        vLightX = 0.0
        lightY = 0.5
        vLightY = 0.0
        tiltX = 0.0
        vTiltX = 0.0
        tiltY = 0.0
        vTiltY = 0.0
        flipAngle = 0.0
        vFlipAngle = 0.0
        lastTimestamp = 0
    }

    func step(at timestamp: TimeInterval, reduceMotion: Bool) {
        if reduceMotion {
            hover = targetHovered
            lightX = targetLightX
            lightY = targetLightY
            tiltX = 0
            tiltY = 0
            flipAngle = targetFlipAngle
            vFlipAngle = 0
            lastTimestamp = timestamp
            return
        }
        guard lastTimestamp > 0 else {
            lastTimestamp = timestamp
            return
        }
        let rawDt = timestamp - lastTimestamp
        guard rawDt > 0.0001 else { return }
        lastTimestamp = timestamp
        let dt = min(rawDt, 0.04)
        let subSteps = dt > 0.012 ? 2 : 1
        let h = dt / Double(subSteps)
        for _ in 0..<subSteps {
            integrate(&tiltX, &vTiltX, target: targetTiltX, stiffness: 165.0, damping: 22.5, dt: h)
            integrate(&tiltY, &vTiltY, target: targetTiltY, stiffness: 165.0, damping: 22.5, dt: h)
            integrate(&hover, &vHover, target: targetHovered, stiffness: 90.0, damping: 18.5, dt: h)
            integrate(&lightX, &vLightX, target: targetLightX, stiffness: 240.0, damping: 28.0, dt: h)
            integrate(&lightY, &vLightY, target: targetLightY, stiffness: 240.0, damping: 28.0, dt: h)
            integrate(&flipAngle, &vFlipAngle, target: targetFlipAngle, stiffness: 220.0, damping: 29.6, dt: h)
        }
        if abs(flipAngle - targetFlipAngle) < 0.005 && abs(vFlipAngle) < 0.05 {
            flipAngle = targetFlipAngle
            vFlipAngle = 0
        }
        hover = min(1.0, max(0.0, hover))
        lightX = min(1.0, max(0.0, lightX))
        lightY = min(1.0, max(0.0, lightY))
        rimPhase = (rimPhase + dt * 16.0 * (1.0 - hover)).truncatingRemainder(dividingBy: 360.0)
    }

    @inline(__always)
    private func integrate(_ x: inout Double, _ v: inout Double, target: Double, stiffness: Double, damping: Double, dt: Double) {
        let accel = -stiffness * (x - target) - damping * v
        v += accel * dt
        x += v * dt
    }
}

/// 单矩阵正交安全 3D 透视变换：统一承载悬浮倾角与 0°↔180° 翻转旋转，单透视平面 m34 = -1/d，
/// Y 轴严格避开 ±90° 奇异角（W 恒大于 0.78），数学上绝不发生双透视裁剪消失或顿挫跳变。
private struct HarborCard3DTiltEffect: GeometryEffect {
    var tiltX: Double
    var tiltY: Double
    var perspectiveDistance: CGFloat = 680

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(tiltX, tiltY) }
        set {
            tiltX = newValue.first
            tiltY = newValue.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let clampedX = max(-20.0, min(20.0, tiltX))
        let clampedY = max(-89.65, min(89.65, tiltY))
        guard abs(clampedX) > 0.0005 || abs(clampedY) > 0.0005 else {
            return ProjectionTransform(.identity)
        }
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        let rx = CGFloat(clampedX * .pi / 180.0)
        let ry = CGFloat(clampedY * .pi / 180.0)
        var rot = CATransform3DIdentity
        if perspectiveDistance > 1 {
            rot.m34 = -1.0 / perspectiveDistance
        }
        rot = CATransform3DRotate(rot, rx, 1, 0, 0)
        rot = CATransform3DRotate(rot, ry, 0, 1, 0)
        let toOrigin = CATransform3DMakeTranslation(-cx, -cy, 0)
        let back = CATransform3DMakeTranslation(cx, cy, 0)
        let combined = CATransform3DConcat(CATransform3DConcat(toOrigin, rot), back)
        return ProjectionTransform(combined)
    }
}

/// 独立的卡面光影状态容器：与 120Hz CALayer GPU 刚体 3D 运动解耦。
/// 翻转期间冻结光影重绘（纯 120Hz GPU 翻转零卡顿），悬停期间 60Hz 丝滑跟手（完整保留背面人物彩色点光源唤醒与金属反光），
/// 闲置漂浮期间由 CALayer GPU 以 120Hz 驱动 3D 8 字轨迹，光影仅按 24Hz 轻呼吸。
@MainActor
@Observable
private final class HoloCardFaceShaderState {
    var time: Double = 0
    var unit: CGPoint = CGPoint(x: 0.5, y: 0.5)
    var hoverAmount: Double = 0
    var tiltX: Double = 0
    var tiltY: Double = 0
    var parallax: CGSize = .zero
    var heat: Double = 0.42
    var rimPhase: Double = 0
    var idleBreath: Double = 0.5
}

/// 卡片底层接触阴影与霓虹背光（托管在独立无命中容器内，由 120Hz CALayer GPU 直接驱动位移/呼吸/翻转压扁）
private struct HoloCardBackdropLayerView: View {
    let tier: AIAccountCardTier
    let isDark: Bool
    let isCeremonyActive: Bool
    let shader: HoloCardFaceShaderState

    var body: some View {
        let hoverAmount = shader.hoverAmount
        let unit = shader.unit
        let heat = shader.heat
        let idleBreath = shader.idleBreath
        let spotlightCenter = UnitPoint(x: 0.30 + unit.x * 0.40, y: 0.30 + unit.y * 0.40)

        ZStack {
            // 1. 最底层：零高斯模糊、零离屏遮罩的柔和分层霓虹背光
            ZStack {
                EllipticalGradient(
                    stops: [
                        .init(color: tier.accentGlow.opacity(isDark ? 0.34 : 0.24), location: 0.0),
                        .init(color: tier.accentGlow.opacity(isDark ? 0.14 : 0.09), location: 0.50),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: .center,
                    startRadiusFraction: 0.05,
                    endRadiusFraction: 0.45
                )
                RadialGradient(
                    stops: [
                        .init(color: tier.accentGlow.opacity(isDark ? 0.58 : 0.42), location: 0.0),
                        .init(color: tier.accentGlow.opacity(isDark ? 0.20 : 0.13), location: 0.44),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: spotlightCenter,
                    startRadius: 8,
                    endRadius: 92
                )
                .opacity(isCeremonyActive ? 0.85 : (hoverAmount > 0.002 ? (0.18 + 0.78 * hoverAmount) : 0))
            }
            .frame(width: 324, height: 344)
            .opacity((tier == .flagship ? 0.68 : 0.56) * heat * (0.72 + 0.28 * idleBreath) * (isCeremonyActive ? 1.22 : 1.0))

            // 2. 紧贴卡片后方：零高斯模糊开销的柔和接触阴影
            EllipticalGradient(
                stops: [
                    .init(color: Color.black.opacity((isDark ? 0.50 : 0.20) + 0.08 * hoverAmount), location: 0.0),
                    .init(color: Color.black.opacity((isDark ? 0.24 : 0.08) + 0.04 * hoverAmount), location: 0.50),
                    .init(color: .clear, location: 1.0),
                ],
                center: .center,
                startRadiusFraction: 0.04,
                endRadiusFraction: 0.46
            )
            .frame(width: 308, height: 272)
            .offset(y: 14)
        }
        .frame(width: 324, height: 344)
        .allowsHitTesting(false)
    }
}

/// 隔离观察 shader.parallax 的前景内容层：避免每帧光影/时间推进重建文字、按钮与头像视图。
private struct HoloCardParallaxContentLayer<FaceContent: View>: View {
    let shader: HoloCardFaceShaderState
    let content: (CGSize) -> FaceContent

    var body: some View {
        content(shader.parallax)
            .padding(16)
    }
}

/// 隔离观察 shader 的预烘焙微雕底纹层：0 Canvas / 0 drawingGroup，仅做轻量 GPU offset/opacity。
private struct HoloCardTierPatternLayer: View {
    let tier: AIAccountCardTier
    let isDark: Bool
    let isBackFace: Bool
    let shader: HoloCardFaceShaderState

    var body: some View {
        let unit = shader.unit
        let hoverAmount = shader.hoverAmount
        if let img = HoloCardTierPatternImageCache.image(tier: tier, isDark: isDark, isBackFace: isBackFace) {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .frame(width: 292, height: 202)
                .opacity(0.88 + 0.12 * hoverAmount)
                .offset(
                    x: (unit.x - 0.5) * 4.0 * CGFloat(hoverAmount),
                    y: (unit.y - 0.5) * 2.5 * CGFloat(hoverAmount)
                )
                .allowsHitTesting(false)
        }
    }
}

/// 隔离观察 shader.parallax 的正面半隐热力图层。
private struct HoloCardParallaxHeatmapLayer: View {
    let points: [AgentDailyUsagePoint]
    let isDark: Bool
    let shader: HoloCardFaceShaderState

    var body: some View {
        let parallax = shader.parallax
        HoloCardSubtleHeatmap(points: points, isDark: isDark)
            .equatable()
            .frame(height: 82)
            .padding(.horizontal, 14)
            .offset(x: parallax.width * -0.35, y: 12 + parallax.height * -0.35)
            .allowsHitTesting(false)
    }
}

/// 背面二创人物水印异步单层 Canvas：
/// 预羽化位图 + 单次 rendersAsynchronously Canvas 绘制底彩/聚光唤醒/压纹凹影/金属反光，
/// 彻底移除三层嵌套 SwiftUI .mask() 离屏卡顿，100% 保留原有高级光学质感。
private struct HoloCardBackMascotLayer: View {
    let brandID: String
    let tier: AIAccountCardTier
    let isBackFace: Bool
    let isDark: Bool
    let shader: HoloCardFaceShaderState

    var body: some View {
        let cardSize = CGSize(width: 292, height: 202)
        let unit = shader.unit
        let hoverAmount = shader.hoverAmount
        let tiltX = shader.tiltX
        let tiltY = shader.tiltY
        let parallax = shader.parallax

        if isBackFace, let mascotMeta = CardMascotMetaStore.meta(for: brandID) {
            let mascotW: CGFloat = 186
            let mascotH: CGFloat = 204
            let mascotOffsetX = 72.0 + parallax.width * -0.68
            let mascotOffsetY = 12.0 + parallax.height * -0.68
            let lightPxX = unit.x * cardSize.width
            let lightPxY = unit.y * cardSize.height
            let mascotMinX = cardSize.width * 0.5 + mascotOffsetX - mascotW * 0.5
            let mascotMinY = cardSize.height * 0.5 + mascotOffsetY - mascotH * 0.5
            let spotX = (lightPxX - mascotMinX) / mascotW
            let spotY = (lightPxY - mascotMinY) / mascotH
            let shadowDx = max(-1.0, min(1.0, (0.5 - spotX) * 0.85))
            let shadowDy = max(-1.0, min(1.0, (0.5 - spotY) * 0.85 + 0.35))

            let baseMetallic: Color = switch tier {
            case .flagship: Color(red: 0.96, green: 0.82, blue: 0.46)
            case .max: Color(red: 0.98, green: 0.68, blue: 0.72)
            case .team: Color(red: 0.50, green: 0.90, blue: 0.74)
            case .pro: Color(red: 0.78, green: 0.93, blue: 0.97)
            case .plus: Color(red: 0.76, green: 0.80, blue: 1.0)
            case .api: Color(red: 0.54, green: 0.84, blue: 1.0)
            case .standard, .locked: isDark ? Color(red: 0.84, green: 0.87, blue: 0.92) : Color(red: 0.28, green: 0.32, blue: 0.40)
            }
            let specTint: Color = switch tier {
            case .flagship: Color(red: 1.0, green: 0.94, blue: 0.74)
            case .max: Color(red: 1.0, green: 0.88, blue: 0.90)
            case .team: Color(red: 0.86, green: 1.0, blue: 0.93)
            default: Color.white
            }
            let restBase = isDark ? 0.26 : 0.22
            let sheenPeak = isDark ? (0.62 + 0.26 * hoverAmount) : (0.52 + 0.22 * hoverAmount)
            let spotPeak = isDark ? (0.68 * hoverAmount) : (0.56 * hoverAmount)
            let softFalloff = isDark ? (0.30 * hoverAmount) : (0.24 * hoverAmount)
            let glintPos = max(0.14, min(0.86, 0.48 + (unit.x - 0.5) * 0.92 + tiltY * 0.022))
            let glintBand = 0.22

            Canvas(opaque: false, rendersAsynchronously: true) { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                let spotPt = CGPoint(x: spotX * size.width, y: spotY * size.height)

                if mascotMeta.isTemplate {
                    if let colorBase = mascotMeta.featheredDimColorImage {
                        let resolvedBase = ctx.resolve(Image(nsImage: colorBase))
                        ctx.drawLayer { layer in
                            layer.opacity = isDark ? 0.14 : 0.12
                            layer.draw(resolvedBase, in: rect)
                        }
                    }
                    if hoverAmount > 0.005, let colorVivid = mascotMeta.featheredVividColorImage {
                        let resolvedVivid = ctx.resolve(Image(nsImage: colorVivid))
                        ctx.drawLayer { layer in
                            layer.opacity = isDark ? (0.22 * hoverAmount) : (0.18 * hoverAmount)
                            layer.draw(resolvedVivid, in: rect)
                            layer.blendMode = .destinationIn
                            layer.fill(
                                Path(rect),
                                with: .radialGradient(
                                    Gradient(colors: [.white, .white.opacity(0.45), .clear]),
                                    center: spotPt,
                                    startRadius: 4,
                                    endRadius: 112
                                )
                            )
                        }
                    }
                    let resolvedMask = ctx.resolve(Image(nsImage: mascotMeta.featheredMaskImage))
                    ctx.drawLayer { layer in
                        let shadowRect = rect.offsetBy(dx: shadowDx, dy: shadowDy)
                        layer.draw(resolvedMask, in: shadowRect)
                        layer.blendMode = .sourceAtop
                        layer.fill(Path(shadowRect), with: .color(Color.black.opacity(isDark ? 0.30 : 0.14)))
                    }
                    ctx.drawLayer { metal in
                        let startY = CGFloat(max(0.0, 0.16 - tiltX * 0.018)) * size.height
                        let endY = CGFloat(min(1.0, 0.84 + tiltX * 0.018)) * size.height
                        metal.fill(
                            Path(rect),
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: baseMetallic.opacity(restBase * 0.85), location: 0.0),
                                    .init(color: baseMetallic.opacity(restBase), location: max(0.0, glintPos - glintBand)),
                                    .init(color: specTint.opacity(sheenPeak), location: glintPos),
                                    .init(color: baseMetallic.opacity(restBase * 1.18), location: min(1.0, glintPos + glintBand)),
                                    .init(color: baseMetallic.opacity(restBase * 0.80), location: 1.0),
                                ]),
                                startPoint: CGPoint(x: 0, y: startY),
                                endPoint: CGPoint(x: size.width, y: endY)
                            )
                        )
                        if hoverAmount > 0.002 {
                            metal.blendMode = .plusLighter
                            metal.fill(
                                Path(rect),
                                with: .radialGradient(
                                    Gradient(stops: [
                                        .init(color: specTint.opacity(spotPeak), location: 0.0),
                                        .init(color: baseMetallic.opacity(softFalloff), location: 0.45),
                                        .init(color: .clear, location: 1.0),
                                    ]),
                                    center: spotPt,
                                    startRadius: 2,
                                    endRadius: 118
                                )
                            )
                        }
                        metal.blendMode = .destinationIn
                        metal.draw(resolvedMask, in: rect)
                    }
                } else {
                    let resolvedImg = ctx.resolve(Image(nsImage: mascotMeta.featheredMaskImage))
                    ctx.drawLayer { layer in
                        layer.opacity = isDark ? 0.22 : 0.18
                        layer.draw(resolvedImg, in: rect)
                    }
                    if hoverAmount > 0.002 {
                        ctx.drawLayer { layer in
                            layer.fill(
                                Path(rect),
                                with: .radialGradient(
                                    Gradient(colors: [specTint.opacity(0.28 * hoverAmount), .clear]),
                                    center: spotPt,
                                    startRadius: 4,
                                    endRadius: 112
                                )
                            )
                            layer.blendMode = .destinationIn
                            layer.draw(resolvedImg, in: rect)
                        }
                    }
                }
            }
            .frame(width: mascotW, height: mascotH)
            .offset(x: mascotOffsetX, y: mascotOffsetY)
            .allowsHitTesting(false)
        } else {
            let isMonoDarkGlyph = isDark && ["codex", "openai", "gpt"].contains(brandID.lowercased())
            let isDeepSeek = brandID.lowercased() == "deepseek"
            QuotaBrandGlyph(
                id: brandID,
                size: isBackFace ? 112 : 126,
                tint: tier == .flagship
                    ? Color(red: 1.0, green: 0.86, blue: 0.50)
                    : tier == .max
                    ? Color(red: 1.0, green: 0.70, blue: 0.74)
                    : tier == .team
                    ? Color(red: 0.54, green: 0.94, blue: 0.76)
                    : (isDark ? Color.white : Color.black)
            )
            .modifier(ConditionalColorInvert(enabled: isMonoDarkGlyph && tier != .flagship && tier != .max && tier != .team))
            .saturation(isDeepSeek ? 0 : 1)
            .opacity(isBackFace ? (isDark ? 0.11 : 0.09) : (isDeepSeek ? (isDark ? 0.15 : 0.12) : (isDark ? 0.22 : 0.18)))
            .offset(
                x: (isBackFace ? 82 : 76) + parallax.width * -0.8,
                y: (isBackFace ? 30 : 22) + parallax.height * -0.8
            )
            .allowsHitTesting(false)
        }
    }
}

/// 隔离观察 shader 的顶层光影与描边叠加层（金属漫反射晕、高光、星芒粒子、旋转流光边）。
private struct HoloCardDynamicOverlayLayer: View {
    let tier: AIAccountCardTier
    let sheenToken: Int
    let isCeremonyActive: Bool
    let isDark: Bool
    let shader: HoloCardFaceShaderState

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let time = shader.time
        let unit = shader.unit
        let hoverAmount = shader.hoverAmount
        let tiltY = shader.tiltY
        let heat = shader.heat
        let rimPhase = shader.rimPhase

        ZStack {
            HoloExpandedFoil(unit: unit, hoverAmount: hoverAmount, strength: heat, isDark: isDark, tier: tier, time: time)
            HoloExpandedGlare(unit: unit, hoverAmount: hoverAmount, isDark: isDark)
            if tier != .locked {
                let baseParticleOpacity = tier == .standard ? 0.16 : 0.26
                let hoverParticleOpacity = tier == .standard ? 0.42 : 0.68
                let particleOpacity = isCeremonyActive
                    ? 0.88
                    : (baseParticleOpacity + (hoverParticleOpacity - baseParticleOpacity) * hoverAmount)
                HoloExpandedParticles(unit: unit, hoverAmount: isCeremonyActive ? 1.0 : hoverAmount, time: time)
                    .opacity(particleOpacity)
            }
            if sheenToken > 0 && tier != .locked {
                HoloCardInSurfaceSheen(tier: tier, token: sheenToken)
            }
        }
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(
                    AngularGradient(
                        colors: tier.rimColors(isDark: isDark),
                        center: .center,
                        startAngle: .degrees(-90 + rimPhase + tiltY * 3.2),
                        endAngle: .degrees(270 + rimPhase + tiltY * 3.2)
                    ),
                    lineWidth: (tier == .flagship || tier == .max) ? 1.3 : (tier == .team ? 1.18 : 1.05)
                )
        }
        .allowsHitTesting(false)
    }
}

/// 完整原版高精度卡面视图（静态材质底板零重绘 + 预烘焙底纹位图 + 异步 Canvas 背面人物 + 隔离动态光影层）
private struct HoloCardFullFidelityFaceView<FaceContent: View>: View {
    let brandID: String
    let tier: AIAccountCardTier
    let isBackFace: Bool
    let dailyActivity: [AgentDailyUsagePoint]
    let sheenToken: Int
    let isCeremonyActive: Bool
    let isDark: Bool
    let shader: HoloCardFaceShaderState
    let onFlip: () -> Void
    let content: (CGSize) -> FaceContent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        HoloCardParallaxContentLayer(shader: shader, content: content)
            .background {
                ZStack {
                    // 1. 档位奢华材质基底（静态，0 次逐帧重绘）
                    shape.fill(
                        LinearGradient(
                            stops: tier.surfaceStops(isDark: isDark, isBackFace: isBackFace),
                            startPoint: isBackFace ? .topTrailing : .top,
                            endPoint: isBackFace ? .bottomLeading : .bottom
                        )
                    )
                    // 2. 克制拉丝金属光泽（静态）
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(isDark ? 0.08 : 0.20), location: 0.0),
                            .init(color: Color.clear, location: 0.34),
                            .init(color: tier.accentGlow.opacity(isDark ? 0.06 : 0.08), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    // 3. 预烘焙 Retina 位图微雕底纹（0 drawingGroup / 0 离屏重建）
                    if tier != .locked {
                        HoloCardTierPatternLayer(tier: tier, isDark: isDark, isBackFace: isBackFace, shader: shader)
                    }
                    // 4. 整卡 1px CNC 金属内倒角高光与底边微阴影（静态）
                    shape
                        .inset(by: 0.8)
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(isDark ? 0.20 : 0.45), location: 0.0),
                                    .init(color: Color.white.opacity(isDark ? 0.04 : 0.10), location: 0.35),
                                    .init(color: Color.black.opacity(isDark ? 0.22 : 0.08), location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.9
                        )
                        .allowsHitTesting(false)
                    // 5. 正面半隐 Token 活动热力图背景
                    if !isBackFace && !dailyActivity.isEmpty {
                        HoloCardParallaxHeatmapLayer(points: dailyActivity, isDark: isDark, shader: shader)
                    }
                    // 6. 背面二创人物水印 / 正面大号品牌徽标
                    HoloCardBackMascotLayer(brandID: brandID, tier: tier, isBackFace: isBackFace, isDark: isDark, shader: shader)
                }
            }
            .clipShape(shape)
            .overlay {
                HoloCardDynamicOverlayLayer(
                    tier: tier,
                    sheenToken: sheenToken,
                    isCeremonyActive: isCeremonyActive,
                    isDark: isDark,
                    shader: shader
                )
            }
            .frame(width: 292, height: 202)
            .contentShape(shape)
            .onTapGesture {
                onFlip()
            }
    }
}

/// 纯 120Hz CoreAnimation CALayer GPU 舞台：
/// - 3D 8 字悬浮、跟手倾角、0°↔180° 翻转弹簧、阴影与背光位移全部在 CADisplayLink 回调中直写 CALayer.transform（零 SwiftUI 重绘、零 CAKeyframeAnimation m34 极分解消失缺陷、零 .compositingGroup() 裁剪）；
/// - 100% 保留完整新版正反卡面视觉与背面人物点光源彩色唤醒，且与 120Hz 刚体运动彻底解耦（翻转全程 0 SwiftUI 重绘，零翻转后卡顿）。
private struct HarborHoloCardGPUStage<Front: View, Back: View>: NSViewRepresentable {
    let brandID: String
    let tier: AIAccountCardTier
    let dailyActivity: [AgentDailyUsagePoint]
    let sheenToken: Int
    let ceremonyTiltX: Double
    let ceremonyTiltY: Double
    let isCeremonyActive: Bool
    let contentSignature: String
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    let frontContent: (CGSize) -> Front
    let backContent: (CGSize) -> Back

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class ActiveFacePivotView: NSView {
        weak var frontHost: NSView?
        weak var backHost: NSView?
        var showingBack = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            let active = showingBack ? backHost : frontHost
            return active?.hitTest(local)
        }
    }

    final class StageView: NSView {
        let physics = HoloCardPhysicsEngine()
        let frontShader = HoloCardFaceShaderState()
        let backShader = HoloCardFaceShaderState()
        let backdropShader = HoloCardFaceShaderState()

        private let backdropContainer = PassthroughView(frame: .zero)
        let backdropHost: NSHostingView<AnyView>
        private let pivotView = ActiveFacePivotView(frame: .zero)
        let frontHost: NSHostingView<AnyView>
        let backHost: NSHostingView<AnyView>

        var ceremonyTiltX: Double = 0
        var ceremonyTiltY: Double = 0
        var isCeremonyActive: Bool = false
        var reduceMotion: Bool = false

        nonisolated(unsafe) private var displayLink: CADisplayLink?
        nonisolated(unsafe) private var fallbackTimer: Timer?
        nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
        private weak var attachedScreen: NSScreen?
        private var trackingArea: NSTrackingArea?
        private var lastShaderSyncTime: TimeInterval = 0
        private var lastBackdropSyncTime: TimeInterval = 0
        private var startTimestamp: TimeInterval = 0
        private var lastLayoutSize: CGSize = .zero
        private var warmupFrameCount: Int = 0
        var lastContentKey: String = ""

        private final class DisplayLinkProxy: NSObject {
            weak var owner: StageView?
            init(owner: StageView) { self.owner = owner }
            @objc func onDisplayLink(_ link: CADisplayLink) {
                MainActor.assumeIsolated {
                    owner?.handleDisplayLink(link)
                }
            }
        }

        override init(frame frameRect: NSRect) {
            self.backdropHost = NSHostingView(rootView: AnyView(EmptyView()))
            self.frontHost = NSHostingView(rootView: AnyView(EmptyView()))
            self.backHost = NSHostingView(rootView: AnyView(EmptyView()))
            super.init(frame: frameRect)

            wantsLayer = true
            clipsToBounds = false
            layer?.masksToBounds = false
            layer?.backgroundColor = NSColor.clear.cgColor

            backdropContainer.wantsLayer = true
            backdropContainer.clipsToBounds = false
            backdropContainer.layer?.masksToBounds = false
            backdropContainer.layer?.backgroundColor = NSColor.clear.cgColor
            backdropContainer.layer?.zPosition = -400

            backdropHost.sizingOptions = []
            backdropHost.wantsLayer = true
            backdropHost.clipsToBounds = false
            backdropHost.layer?.masksToBounds = false
            backdropHost.layer?.backgroundColor = NSColor.clear.cgColor

            pivotView.wantsLayer = true
            pivotView.clipsToBounds = false
            pivotView.layer?.masksToBounds = false
            pivotView.layer?.backgroundColor = NSColor.clear.cgColor
            // 彻底分离背光阴影与 3D 卡片深度平面，杜绝倾斜/旋转时半张卡片穿过 z = 0 与阴影相交产生旋转明暗交界线
            pivotView.layer?.zPosition = 400

            frontHost.sizingOptions = []
            frontHost.wantsLayer = true
            frontHost.clipsToBounds = false
            frontHost.layer?.masksToBounds = false
            frontHost.layer?.backgroundColor = NSColor.clear.cgColor
            frontHost.layer?.opacity = 1

            backHost.sizingOptions = []
            backHost.wantsLayer = true
            backHost.clipsToBounds = false
            backHost.layer?.masksToBounds = false
            backHost.layer?.backgroundColor = NSColor.clear.cgColor
            backHost.layer?.opacity = 0.001

            pivotView.frontHost = frontHost
            pivotView.backHost = backHost

            backdropContainer.addSubview(backdropHost)
            // 先添加背面再添加正面：首帧以 0.001 透明度藏在正面背后完成 Metal 显存预热，翻转至背面零解码卡顿
            pivotView.addSubview(backHost)
            pivotView.addSubview(frontHost)
            addSubview(backdropContainer)
            addSubview(pivotView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            let w = bounds.width > 1 ? bounds.width : 292
            let h = bounds.height > 1 ? bounds.height : 202
            let targetSize = CGSize(width: w, height: h)
            // 严禁在 CALayer 带有 3D transform 时重复写入 view.frame，否则会破坏 CoreAnimation 图层几何
            guard targetSize != lastLayoutSize else { return }
            lastLayoutSize = targetSize
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pivotView.layer?.transform = CATransform3DIdentity
            backdropHost.layer?.transform = CATransform3DIdentity
            let cardRect = NSRect(x: 0, y: 0, width: w, height: h)
            let backdropRect = NSRect(x: (w - 324) * 0.5, y: (h - 344) * 0.5, width: 324, height: 344)
            backdropContainer.frame = cardRect
            backdropHost.frame = backdropRect
            pivotView.frame = cardRect
            frontHost.frame = cardRect
            backHost.frame = cardRect
            CATransaction.commit()
            if window != nil {
                applyFrame(at: CACurrentMediaTime(), forceShaderSync: false)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area = trackingArea {
                removeTrackingArea(area)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            updatePointer(from: event)
        }

        override func mouseMoved(with event: NSEvent) {
            updatePointer(from: event)
        }

        override func mouseExited(with event: NSEvent) {
            physics.endPointer()
        }

        private func updatePointer(from event: NSEvent) {
            let pt = convert(event.locationInWindow, from: nil)
            let w = max(1.0, bounds.width)
            let h = max(1.0, bounds.height)
            let normX = Double(pt.x / w)
            // AppKit 默认坐标原点在左下（isFlipped == false），换算到 SwiftUI 上 0 下 1 坐标系
            let normY = Double(isFlipped ? (pt.y / h) : (1.0 - pt.y / h))
            physics.setPointer(x: normX, y: normY)
        }

        func toggleFlip() {
            let willShowBack = physics.targetFlipAngle < 90.0
            let ts = CACurrentMediaTime()
            if startTimestamp == 0 { startTimestamp = ts }
            let elapsed = ts - startTimestamp
            let hoverAmount = physics.hover
            let idleWeight = 1.0 - hoverAmount
            let idleBreath = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(elapsed * 1.35))
            let ambientLightX = 0.5 + (reduceMotion ? 0 : 0.18 * sin(elapsed * 0.72)) * idleWeight
            let ambientLightY = 0.48 + (reduceMotion ? 0 : 0.11 * cos(elapsed * 0.58)) * idleWeight
            let unit = CGPoint(
                x: physics.lightX * hoverAmount + ambientLightX * idleWeight,
                y: physics.lightY * hoverAmount + ambientLightY * idleWeight
            )
            let idleHeat = 0.36 + 0.28 * idleBreath
            let heat = isCeremonyActive ? 1.0 : (idleHeat * idleWeight + 1.0 * hoverAmount)
            // 翻转启动前（目标面仍不可见时）预同步目标面光影，彻底消除过 90° 与翻转落地瞬间的卡顿
            let destShader = willShowBack ? backShader : frontShader
            writeShader(
                destShader,
                time: elapsed,
                unit: unit,
                hoverAmount: hoverAmount,
                tiltX: physics.tiltX,
                tiltY: physics.tiltY,
                parallax: CGSize(width: CGFloat(physics.tiltY) * 0.44, height: CGFloat(-physics.tiltX) * 0.40),
                heat: heat,
                rimPhase: physics.rimPhase,
                idleBreath: idleBreath
            )

            physics.toggleFlip(reduceMotion: reduceMotion)
            if reduceMotion {
                applyFrame(at: ts, forceShaderSync: true)
            }
        }

        private func writeShader(
            _ target: HoloCardFaceShaderState,
            time: Double,
            unit: CGPoint,
            hoverAmount: Double,
            tiltX: Double,
            tiltY: Double,
            parallax: CGSize,
            heat: Double,
            rimPhase: Double,
            idleBreath: Double
        ) {
            if abs(target.time - time) > 0.012 { target.time = time }
            if abs(target.unit.x - unit.x) > 0.001 || abs(target.unit.y - unit.y) > 0.001 { target.unit = unit }
            if abs(target.hoverAmount - hoverAmount) > 0.002 { target.hoverAmount = hoverAmount }
            if abs(target.tiltX - tiltX) > 0.02 { target.tiltX = tiltX }
            if abs(target.tiltY - tiltY) > 0.02 { target.tiltY = tiltY }
            if abs(target.parallax.width - parallax.width) > 0.05 || abs(target.parallax.height - parallax.height) > 0.05 {
                target.parallax = parallax
            }
            if abs(target.heat - heat) > 0.003 { target.heat = heat }
            if abs(target.rimPhase - rimPhase) > 0.15 { target.rimPhase = rimPhase }
            if abs(target.idleBreath - idleBreath) > 0.003 { target.idleBreath = idleBreath }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let obs = screenObserver {
                NotificationCenter.default.removeObserver(obs)
                screenObserver = nil
            }
            if let win = window {
                screenObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeScreenNotification,
                    object: win,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.ensureDisplayLinkForCurrentScreen()
                    }
                }
                if startTimestamp == 0 {
                    startTimestamp = CACurrentMediaTime()
                }
                ensureDisplayLinkForCurrentScreen()
                applyFrame(at: CACurrentMediaTime(), forceShaderSync: true)
            } else {
                stopDisplayLink()
            }
        }

        func ensureDisplayLinkForCurrentScreen() {
            guard window != nil, !reduceMotion else {
                stopDisplayLink()
                if window != nil {
                    applyFrame(at: CACurrentMediaTime(), forceShaderSync: true)
                }
                return
            }
            let currentScreen = window?.screen ?? NSScreen.primaryDisplay
            if displayLink != nil && attachedScreen === currentScreen {
                return
            }
            stopDisplayLink()
            attachedScreen = currentScreen
            let proxy = DisplayLinkProxy(owner: self)
            let link = self.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.onDisplayLink(_:)))
            let screenMaxFPS = Float(max(60, min(120, currentScreen?.maximumFramesPerSecond ?? 60)))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: min(60, screenMaxFPS),
                maximum: screenMaxFPS,
                preferred: screenMaxFPS
            )
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
            fallbackTimer?.invalidate()
            fallbackTimer = nil
            attachedScreen = nil
        }

        private func handleDisplayLink(_ link: CADisplayLink) {
            let ts = link.targetTimestamp > 0
                ? link.targetTimestamp
                : (link.timestamp > 0 ? link.timestamp : CACurrentMediaTime())
            applyFrame(at: ts, forceShaderSync: false)
        }

        func applyFrame(at ts: TimeInterval, forceShaderSync: Bool) {
            if startTimestamp == 0 { startTimestamp = ts }
            physics.step(at: ts, reduceMotion: reduceMotion)

            let clampedFlip = min(180.0, max(0.0, physics.flipAngle))
            let showingBack = clampedFlip >= 90.0
            let isFlipping = abs(physics.flipAngle - physics.targetFlipAngle) > 0.45 || abs(physics.vFlipAngle) > 2.0
            let rawFaceYaw = showingBack ? (clampedFlip - 180.0) : clampedFlip
            let safeFaceYaw: Double = {
                if abs(abs(rawFaceYaw) - 90.0) < 0.35 {
                    return rawFaceYaw >= 0 ? 89.65 : -89.65
                }
                return rawFaceYaw
            }()

            let cosFlip = abs(cos(clampedFlip * .pi / 180.0))
            let flipStability = cosFlip * cosFlip
            let flipLiftScale = 1.0 + 0.032 * sin(clampedFlip * .pi / 180.0)

            let hoverAmount = physics.hover
            let idleWeight = 1.0 - hoverAmount
            let elapsed = ts - startTimestamp
            let idleBreath = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(elapsed * 1.35))
            // Figure-8 Lissajous 从精确 (0, 0, 0) 启动，鼠标离开与打开卡片零跳变
            let phase = (elapsed * (2.0 * .pi / 7.2)).truncatingRemainder(dividingBy: 2.0 * .pi)
            let idleFloatTiltX = reduceMotion ? 0.0 : sin(phase) * 1.55 * idleWeight
            let idleFloatTiltY = reduceMotion ? 0.0 : sin(phase * 2.0) * 1.95 * idleWeight
            let idleLiftPts = reduceMotion ? 0.0 : sin(phase) * 2.50 * idleWeight

            let tiltX = (physics.tiltX + ceremonyTiltX + idleFloatTiltX) * flipStability
            let tiltY = (physics.tiltY + ceremonyTiltY + idleFloatTiltY) * flipStability
            let totalYaw = max(-89.65, min(89.65, safeFaceYaw + tiltY))
            let liftUpPts = (3.5 * hoverAmount + idleLiftPts) * flipStability
            let cardScale = CGFloat((1.0 + 0.024 * hoverAmount) * flipLiftScale)

            let w = bounds.width > 1 ? bounds.width : 292
            let h = bounds.height > 1 ? bounds.height : 202
            let cx = w * 0.5
            let cy = h * 0.5

            // AppKit 默认坐标 (+Y 向上)：rx 取 -tiltX 使光标按压上边缘时上沿向屏幕内压低，ry 取 +totalYaw，ty 取 +liftUpPts
            var rot = CATransform3DIdentity
            rot.m34 = -1.0 / 680.0
            rot = CATransform3DRotate(rot, CGFloat(-tiltX * .pi / 180.0), 1, 0, 0)
            rot = CATransform3DRotate(rot, CGFloat(totalYaw * .pi / 180.0), 0, 1, 0)
            rot = CATransform3DScale(rot, cardScale, cardScale, 1.0)
            let toOrigin = CATransform3DMakeTranslation(-cx, -cy, 0)
            let back = CATransform3DMakeTranslation(cx, cy + CGFloat(liftUpPts), 0)
            let cardTransform = CATransform3DConcat(CATransform3DConcat(toOrigin, rot), back)

            // 底层阴影与霓虹背光同步走 120Hz CALayer GPU 位移与呼吸缩放
            let bw: CGFloat = 324
            let bh: CGFloat = 344
            let bcx = bw * 0.5
            let bcy = bh * 0.5
            let glowScaleX = CGFloat((isCeremonyActive ? 1.07 : (1.0 + 0.03 * hoverAmount + 0.024 * idleWeight * idleBreath)) * (0.68 + 0.32 * cosFlip))
            let glowScaleY = CGFloat(isCeremonyActive ? 1.07 : (1.0 + 0.03 * hoverAmount + 0.024 * idleWeight * idleBreath))
            let shadowShiftX = CGFloat(-tiltY * 1.3)
            let shadowShiftY = CGFloat(-tiltX * 0.85)
            var bScale = CATransform3DMakeScale(glowScaleX, glowScaleY, 1.0)
            bScale = CATransform3DConcat(CATransform3DMakeTranslation(-bcx, -bcy, 0), bScale)
            let backdropTransform = CATransform3DConcat(bScale, CATransform3DMakeTranslation(bcx + shadowShiftX, bcy + shadowShiftY, 0))

            pivotView.showingBack = showingBack
            warmupFrameCount += 1
            let prewarmHidden = warmupFrameCount <= 4 || (isFlipping && abs(clampedFlip - 90.0) < 88.0)
            let hiddenOpacity: Float = prewarmHidden ? 0.002 : 0.0

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pivotView.layer?.transform = cardTransform
            backdropHost.layer?.transform = backdropTransform
            // 可见面始终 zPosition = 1，背面预热时置于 zPosition = -1 被 100% 不透明卡面完全遮挡，确保 Metal 显存热切换
            frontHost.layer?.zPosition = showingBack ? -1 : 1
            backHost.layer?.zPosition = showingBack ? 1 : -1
            frontHost.layer?.opacity = showingBack ? hiddenOpacity : 1
            backHost.layer?.opacity = showingBack ? 1 : hiddenOpacity
            CATransaction.commit()

            // 仅在 65°~115° 极窄侧立换面窗口跳过光影写入；其余角度（含落地阶段）以稳定节拍平滑推进，杜绝翻转后 700ms 突跳卡顿
            let inEdgeSwapWindow = clampedFlip > 65.0 && clampedFlip < 115.0
            if inEdgeSwapWindow && !forceShaderSync {
                return
            }

            let isActiveMotion = hoverAmount > 0.008 || isCeremonyActive || isFlipping
            let shaderInterval: TimeInterval = isFlipping
                ? (1.0 / 24.0)
                : (isActiveMotion ? (1.0 / 36.0) : (1.0 / 18.0))
            if forceShaderSync || (ts - lastShaderSyncTime) >= shaderInterval {
                lastShaderSyncTime = ts
                let ambientLightX = 0.5 + (reduceMotion ? 0 : 0.18 * sin(elapsed * 0.72)) * idleWeight
                let ambientLightY = 0.48 + (reduceMotion ? 0 : 0.11 * cos(elapsed * 0.58)) * idleWeight
                let unit = CGPoint(
                    x: physics.lightX * hoverAmount + ambientLightX * idleWeight,
                    y: physics.lightY * hoverAmount + ambientLightY * idleWeight
                )
                let parallax = CGSize(
                    width: CGFloat(tiltY) * 0.44,
                    height: CGFloat(-tiltX) * 0.40
                )
                let idleHeat = 0.36 + 0.28 * idleBreath
                let heat = isCeremonyActive ? 1.0 : (idleHeat * idleWeight + 1.0 * hoverAmount)

                let targetShader = showingBack ? backShader : frontShader
                writeShader(
                    targetShader,
                    time: elapsed,
                    unit: unit,
                    hoverAmount: hoverAmount,
                    tiltX: tiltX,
                    tiltY: tiltY,
                    parallax: parallax,
                    heat: heat,
                    rimPhase: physics.rimPhase,
                    idleBreath: idleBreath
                )

                // 首帧预热时同时将背面初始状态写入，保证正反两面管线一次性就绪
                if warmupFrameCount <= 2 && !showingBack {
                    writeShader(
                        backShader,
                        time: elapsed,
                        unit: unit,
                        hoverAmount: hoverAmount,
                        tiltX: 0,
                        tiltY: 0,
                        parallax: .zero,
                        heat: heat,
                        rimPhase: physics.rimPhase,
                        idleBreath: idleBreath
                    )
                }

                if forceShaderSync || (ts - lastBackdropSyncTime) >= (isActiveMotion ? (1.0 / 30.0) : (1.0 / 16.0)) {
                    lastBackdropSyncTime = ts
                    if abs(backdropShader.unit.x - unit.x) > 0.002 || abs(backdropShader.unit.y - unit.y) > 0.002 {
                        backdropShader.unit = unit
                    }
                    if abs(backdropShader.hoverAmount - hoverAmount) > 0.003 { backdropShader.hoverAmount = hoverAmount }
                    if abs(backdropShader.heat - heat) > 0.004 { backdropShader.heat = heat }
                    if abs(backdropShader.idleBreath - idleBreath) > 0.004 { backdropShader.idleBreath = idleBreath }
                }
            }
        }

        deinit {
            displayLink?.invalidate()
            fallbackTimer?.invalidate()
            if let obs = screenObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    func makeNSView(context: Context) -> StageView {
        let view = StageView(frame: NSRect(x: 0, y: 0, width: 292, height: 202))
        syncContent(into: view)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: StageView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 292, height: 202)
    }

    func updateNSView(_ nsView: StageView, context: Context) {
        syncContent(into: nsView)
    }

    static func dismantleNSView(_ nsView: StageView, coordinator: ()) {
        nsView.stopDisplayLink()
        nsView.physics.resetAll()
    }

    private func syncContent(into view: StageView) {
        let isDark = colorScheme == .dark
        view.ceremonyTiltX = ceremonyTiltX
        view.ceremonyTiltY = ceremonyTiltY
        view.isCeremonyActive = isCeremonyActive
        view.reduceMotion = reduceMotion

        let lastPt = dailyActivity.last
        let contentKey = "\(brandID)|\(tier.rawValue)|\(dailyActivity.count)|\(lastPt?.dayKey ?? "")|\(lastPt?.tokens ?? 0)|\(sheenToken)|\(isCeremonyActive)|\(isDark)|\(reduceMotion)|\(contentSignature)"
        if view.lastContentKey != contentKey {
            view.lastContentKey = contentKey
            let flipAction: () -> Void = { [weak view] in
                view?.toggleFlip()
            }

            view.backdropHost.rootView = AnyView(
                HoloCardBackdropLayerView(
                    tier: tier,
                    isDark: isDark,
                    isCeremonyActive: isCeremonyActive,
                    shader: view.backdropShader
                )
                .environment(\.colorScheme, colorScheme)
            )

            view.frontHost.rootView = AnyView(
                HoloCardFullFidelityFaceView(
                    brandID: brandID,
                    tier: tier,
                    isBackFace: false,
                    dailyActivity: dailyActivity,
                    sheenToken: sheenToken,
                    isCeremonyActive: isCeremonyActive,
                    isDark: isDark,
                    shader: view.frontShader,
                    onFlip: flipAction,
                    content: frontContent
                )
                .environment(\.colorScheme, colorScheme)
            )

            view.backHost.rootView = AnyView(
                HoloCardFullFidelityFaceView(
                    brandID: brandID,
                    tier: tier,
                    isBackFace: true,
                    dailyActivity: [],
                    sheenToken: sheenToken,
                    isCeremonyActive: isCeremonyActive,
                    isDark: isDark,
                    shader: view.backShader,
                    onFlip: flipAction,
                    content: backContent
                )
                .environment(\.colorScheme, colorScheme)
            )
        }

        if view.window != nil {
            view.ensureDisplayLinkForCurrentScreen()
        }
    }
}

/// 统一单物理引擎、120Hz CALayer GPU 驱动的完整新版可翻转 AI 会员卡舞台。
private struct HoloFlippableAccountCard<Front: View, Back: View>: View {
    let brandID: String
    let tier: AIAccountCardTier
    let dailyActivity: [AgentDailyUsagePoint]
    let sheenToken: Int
    let ceremonyTiltX: Double
    let ceremonyTiltY: Double
    let isCeremonyActive: Bool
    let contentSignature: String
    private let frontContent: (CGSize) -> Front
    private let backContent: (CGSize) -> Back

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        brandID: String,
        tier: AIAccountCardTier = .plus,
        dailyActivity: [AgentDailyUsagePoint] = [],
        sheenToken: Int = 0,
        ceremonyTiltX: Double = 0,
        ceremonyTiltY: Double = 0,
        isCeremonyActive: Bool = false,
        contentSignature: String = "",
        @ViewBuilder frontContent: @escaping (CGSize) -> Front,
        @ViewBuilder backContent: @escaping (CGSize) -> Back
    ) {
        self.brandID = brandID
        self.tier = tier
        self.dailyActivity = dailyActivity
        self.sheenToken = sheenToken
        self.ceremonyTiltX = ceremonyTiltX
        self.ceremonyTiltY = ceremonyTiltY
        self.isCeremonyActive = isCeremonyActive
        self.contentSignature = contentSignature
        self.frontContent = frontContent
        self.backContent = backContent
    }

    var body: some View {
        HarborHoloCardGPUStage(
            brandID: brandID,
            tier: tier,
            dailyActivity: dailyActivity,
            sheenToken: sheenToken,
            ceremonyTiltX: ceremonyTiltX,
            ceremonyTiltY: ceremonyTiltY,
            isCeremonyActive: isCeremonyActive,
            contentSignature: contentSignature,
            colorScheme: colorScheme,
            reduceMotion: reduceMotion,
            frontContent: frontContent,
            backContent: backContent
        )
        .frame(width: 292, height: 202)
    }
}

/// 预烘焙会员卡微雕底纹位图缓存（每档位/昼夜/正反仅离屏渲染一次，彻底移除 720 颗粒 Canvas 与 .drawingGroup 翻转卡顿）
@MainActor
private enum HoloCardTierPatternImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(tier: AIAccountCardTier, isDark: Bool, isBackFace: Bool) -> NSImage? {
        let key = "\(tier.rawValue)|\(isDark)|\(isBackFace)"
        if let hit = cache[key] { return hit }
        let base = HoloCardTierPattern(tier: tier, unit: CGPoint(x: 0.5, y: 0.5), hoverAmount: 0.5, isDark: isDark)
            .frame(width: 292, height: 202)
        let renderedView: AnyView = isBackFace
            ? AnyView(
                base.mask {
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0.0),
                            .init(color: .white.opacity(0.92), location: 0.44),
                            .init(color: .white.opacity(0.45), location: 0.66),
                            .init(color: .white.opacity(0.20), location: 0.85),
                            .init(color: .white.opacity(0.12), location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
            )
            : AnyView(base)
        let renderer = ImageRenderer(content: renderedView)
        renderer.scale = 2.0
        renderer.proposedSize = ProposedViewSize(width: 292, height: 202)
        guard let cgImage = renderer.cgImage else { return nil }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: 292, height: 202))
        cache[key] = nsImage
        return nsImage
    }
}

/// 会员卡吉祥物资产元信息与预羽化位图常驻缓存（单次预渲染，翻转与悬停零离屏遮罩开销）
private struct MascotAssetMeta {
    let assetName: String
    let colorAssetName: String
    let image: NSImage
    let colorImage: NSImage?
    let featheredMaskImage: NSImage
    let featheredDimColorImage: NSImage?
    let featheredVividColorImage: NSImage?
    let isTemplate: Bool
    let hasColorUnderlay: Bool
}

@MainActor
private enum CardMascotMetaStore {
    static var cache: [String: MascotAssetMeta?] = [:]

    private static func bakeFeathered(_ view: some View) -> NSImage? {
        let feathered = view
            .frame(width: 186, height: 204, alignment: .top)
            .mask(
                RadialGradient(
                    colors: [.white, .white.opacity(0.88), .clear],
                    center: UnitPoint(x: 0.54, y: 0.42),
                    startRadius: 34,
                    endRadius: 108
                )
            )
            .frame(width: 186, height: 204)
        let renderer = ImageRenderer(content: feathered)
        renderer.scale = 2.0
        renderer.proposedSize = ProposedViewSize(width: 186, height: 204)
        guard let cg = renderer.cgImage else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 186, height: 204))
    }

    static func meta(for brandID: String) -> MascotAssetMeta? {
        let key = brandID.lowercased()
        if let cached = cache[key] { return cached }
        guard let assetName = assetName(for: key), let img = NSImage(named: assetName) else {
            cache[key] = nil
            return nil
        }
        let colorName = "\(assetName)Color"
        let colorImg = NSImage(named: colorName)
        let isTemplate = img.isTemplate
        let maskImg: NSImage = {
            if isTemplate {
                return bakeFeathered(
                    Image(nsImage: img)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(Color.white)
                ) ?? img
            } else {
                return bakeFeathered(
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .saturation(0.72)
                ) ?? img
            }
        }()
        let dimColor = colorImg.flatMap { cImg in
            bakeFeathered(
                Image(nsImage: cImg)
                    .resizable()
                    .scaledToFit()
                    .saturation(0.70)
            )
        }
        let vividColor = colorImg.flatMap { cImg in
            bakeFeathered(
                Image(nsImage: cImg)
                    .resizable()
                    .scaledToFit()
                    .saturation(0.92)
            )
        }
        let meta = MascotAssetMeta(
            assetName: assetName,
            colorAssetName: colorName,
            image: img,
            colorImage: colorImg,
            featheredMaskImage: maskImg,
            featheredDimColorImage: dimColor,
            featheredVividColorImage: vividColor,
            isTemplate: isTemplate,
            hasColorUnderlay: colorImg != nil
        )
        cache[key] = meta
        return meta
    }

    static func assetName(for brandID: String) -> String? {
        switch brandID.lowercased() {
        case "codex", "openai", "gpt": return "CardMascotCodex"
        case "antigravity", "agy", "gemini", "google": return "CardMascotGemini"
        case "claude", "anthropic": return "CardMascotClaude"
        case "deepseek", "ds": return "CardMascotDeepSeek"
        case "grok", "xai": return "CardMascotGrok"
        case "kimi", "moonshot": return "CardMascotKimi"
        case "qwen-cloud", "qwen": return "CardMascotQwen"
        case "glm", "zhipu": return "CardMascotGLM"
        case "seed", "doubao", "doubao-desktop": return "CardMascotSeed"
        default: return nil
        }
    }
}

/// 缩略会员卡专用可动画绸缎金属扫光（无抽动、单色高级质感）
private struct HoloCompactSatinSheen: View, Animatable {
    var unit: CGPoint
    var hoverAmount: Double
    let tier: AIAccountCardTier
    let isDark: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, Double> {
        get { AnimatablePair(AnimatablePair(unit.x, unit.y), hoverAmount) }
        set {
            unit = CGPoint(x: newValue.first.first, y: newValue.first.second)
            hoverAmount = newValue.second
        }
    }

    var body: some View {
        let center = max(0.12, min(0.88, Double(unit.x))) * hoverAmount + 0.36 * (1.0 - hoverAmount)
        let bandOpacity = (isDark ? 0.08 : 0.18) + (isDark ? 0.11 : 0.16) * hoverAmount
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: max(0.0, center - 0.34)),
                    .init(color: Color.white.opacity(bandOpacity), location: center),
                    .init(color: tier.accentGlow.opacity(bandOpacity * 0.55), location: min(1.0, center + 0.14)),
                    .init(color: .clear, location: min(1.0, center + 0.36)),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [
                    Color.white.opacity((isDark ? 0.08 : 0.16) * hoverAmount),
                    Color.clear,
                ],
                center: UnitPoint(x: unit.x, y: unit.y),
                startRadius: 4,
                endRadius: 96
            )
        }
        .allowsHitTesting(false)
    }
}

private struct HoloExpandedFoil: View {
    var unit: CGPoint
    var hoverAmount: Double
    var strength: Double
    let isDark: Bool
    var tier: AIAccountCardTier = .plus
    var time: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let t = reduceMotion ? 0 : time
        let breath = 0.86 + 0.14 * sin(t * 1.05)
        let idleX = CGFloat(0.5 + 0.26 * sin(t * 0.48))
        let idleY = CGFloat(0.5 + 0.20 * cos(t * 0.38))
        let blend = CGFloat(hoverAmount)
        let focusX = idleX + (unit.x - idleX) * blend
        let focusY = idleY + (unit.y - idleY) * blend
        let counterX = CGFloat(1.0) - focusX * 0.72 - 0.14
        let counterY = CGFloat(1.0) - focusY * 0.72 - 0.14
        let palette = tier.foilColors(isDark: isDark)
        let c1 = palette.count > 1 ? palette[1] : .white
        let c2 = palette.count > 2 ? palette[2] : c1
        let c3 = palette.count > 3 ? palette[3] : c2

        ZStack {
            // 1. 柔焦环绕金属环境光晕（无斜向光柱，自然漫反射呼吸）
            RadialGradient(
                stops: [
                    .init(color: c2.opacity(0.46), location: 0.0),
                    .init(color: c1.opacity(0.24), location: 0.42),
                    .init(color: .clear, location: 1.0),
                ],
                center: UnitPoint(x: focusX, y: focusY),
                startRadius: 8,
                endRadius: 215
            )
            .opacity((isDark ? 0.50 : 0.42) * strength * breath)

            // 2. 对角柔光补色微晕（提升金属质感的柔和层次）
            RadialGradient(
                stops: [
                    .init(color: c3.opacity(0.32), location: 0.0),
                    .init(color: c1.opacity(0.12), location: 0.52),
                    .init(color: .clear, location: 1.0),
                ],
                center: UnitPoint(x: counterX, y: counterY),
                startRadius: 12,
                endRadius: 190
            )
            .opacity((isDark ? 0.34 : 0.28) * strength * (0.90 + 0.10 * cos(t * 0.85)))
        }
        .allowsHitTesting(false)
    }
}

private struct HoloExpandedGlare: View, Animatable {
    var unit: CGPoint
    var hoverAmount: Double
    let isDark: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, Double> {
        get { AnimatablePair(AnimatablePair(unit.x, unit.y), hoverAmount) }
        set {
            unit = CGPoint(x: newValue.first.first, y: newValue.first.second)
            hoverAmount = newValue.second
        }
    }

    var body: some View {
        RadialGradient(
            colors: [
                Color.white.opacity((isDark ? 0.04 : 0.08) + (isDark ? 0.08 : 0.12) * hoverAmount),
                Color(red: 0.72, green: 0.92, blue: 1.0).opacity(0.02 + 0.03 * hoverAmount),
                Color.clear,
            ],
            center: UnitPoint(x: unit.x, y: unit.y),
            startRadius: 8,
            endRadius: 115 + 30 * hoverAmount
        )
        .allowsHitTesting(false)
    }
}

/// 各会员等级专属精细微雕底纹（拉丝钛灰 / 精密格阵 / 曜石斜纹 / 极光弧纹 / 翡翠人字纹 / 玫瑰金钞票扭索纹 / 黑金尊享雕花）
private struct HoloCardTierPattern: View, Equatable {
    let tier: AIAccountCardTier
    var unit: CGPoint
    var hoverAmount: Double
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let baseInk: Color = switch tier {
            case .flagship: Color(red: 1.0, green: 0.86, blue: 0.46)
            case .max: Color(red: 1.0, green: 0.72, blue: 0.78)
            case .team: Color(red: 0.46, green: 0.94, blue: 0.76)
            case .pro: Color(red: 0.76, green: 0.96, blue: 1.0)
            case .plus: Color(red: 0.76, green: 0.80, blue: 1.0)
            case .api: Color(red: 0.52, green: 0.86, blue: 1.0)
            case .standard, .locked: isDark ? Color.white : Color.black
            }
            let alpha = (isDark ? 0.145 : 0.115) + (isDark ? 0.055 : 0.045) * hoverAmount
            let strokeColor = baseInk.opacity(alpha)
            let embossShadow = Color.black.opacity(isDark ? 0.24 : 0.07)
            let shiftX = (unit.x - 0.5) * 6.0 * CGFloat(hoverAmount)
            let shiftY = (unit.y - 0.5) * 4.0 * CGFloat(hoverAmount)

            // 全档位共享的阳极氧化喷砂金属颗粒 + 超细拉丝底纹（静态离屏缓存仅绘制一次，零每帧开销）
            do {
                var lightSpecks = Path()
                var darkSpecks = Path()
                var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
                let speckCount = 720
                for i in 0..<speckCount {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let rx = CGFloat((seed >> 33) & 0x7FFF) / 32767.0 * size.width
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let ry = CGFloat((seed >> 33) & 0x7FFF) / 32767.0 * size.height
                    let sz: CGFloat = (i % 5 == 0) ? 1.25 : 0.9
                    let r = CGRect(x: rx, y: ry, width: sz, height: sz)
                    if i % 2 == 0 { lightSpecks.addRect(r) } else { darkSpecks.addRect(r) }
                }
                ctx.fill(lightSpecks, with: .color(Color.white.opacity(isDark ? 0.058 : 0.09)))
                ctx.fill(darkSpecks, with: .color(Color.black.opacity(isDark ? 0.16 : 0.055)))

                var microGrain = Path()
                var gy: CGFloat = 2.4
                while gy < size.height {
                    microGrain.move(to: CGPoint(x: 0, y: gy))
                    microGrain.addLine(to: CGPoint(x: size.width, y: gy))
                    gy += 3.0
                }
                ctx.stroke(microGrain, with: .color((isDark ? Color.white : Color.black).opacity(isDark ? 0.030 : 0.022)), lineWidth: 0.42)
            }

            func strokeEmbossed(_ path: Path, color: Color, lineWidth: CGFloat) {
                let shadowPath = path.applying(CGAffineTransform(translationX: 0, y: 0.75))
                ctx.stroke(shadowPath, with: .color(embossShadow), lineWidth: lineWidth)
                ctx.stroke(path, with: .color(color), lineWidth: lineWidth)
            }

            switch tier {
            case .locked, .standard:
                // 哑光钛灰：双密细腻水平拉丝金属纹理 + 微凹刻蚀立体感
                var major = Path()
                var minor = Path()
                var y: CGFloat = 3.5
                var idx = 0
                while y < size.height {
                    if idx % 2 == 0 {
                        major.move(to: CGPoint(x: 0, y: y))
                        major.addLine(to: CGPoint(x: size.width, y: y))
                    } else {
                        minor.move(to: CGPoint(x: 0, y: y))
                        minor.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    y += 3.6
                    idx += 1
                }
                strokeEmbossed(major, color: baseInk.opacity(alpha * 0.78), lineWidth: 0.62)
                ctx.stroke(minor, with: .color(baseInk.opacity(alpha * 0.42)), lineWidth: 0.45)

            case .api:
                // 星海钴蓝：精密点阵 + 微型十字节点网格 + 微刻蚀阴影
                let step: CGFloat = 15
                var dots = Path()
                var ticks = Path()
                var gy: CGFloat = 9 + shiftY * 0.25
                var row = 0
                while gy < size.height {
                    var gx: CGFloat = 9 + shiftX * 0.25
                    var col = 0
                    while gx < size.width {
                        if (row + col) % 3 == 0 {
                            ticks.move(to: CGPoint(x: gx - 2.6, y: gy))
                            ticks.addLine(to: CGPoint(x: gx + 2.6, y: gy))
                            ticks.move(to: CGPoint(x: gx, y: gy - 2.6))
                            ticks.addLine(to: CGPoint(x: gx, y: gy + 2.6))
                        } else {
                            dots.addEllipse(in: CGRect(x: gx - 0.85, y: gy - 0.85, width: 1.7, height: 1.7))
                        }
                        gx += step
                        col += 1
                    }
                    gy += step
                    row += 1
                }
                ctx.fill(dots, with: .color(strokeColor))
                strokeEmbossed(ticks, color: baseInk.opacity(alpha * 0.95), lineWidth: 0.68)

            case .plus:
                // 深空曜石：精致 45° 斜向碳纤维双织斜纹
                var primary = Path()
                var cross = Path()
                let step: CGFloat = 7.5
                let span = size.width + size.height
                var x: CGFloat = -size.height + shiftX * 0.35
                while x < span {
                    primary.move(to: CGPoint(x: x, y: 0))
                    primary.addLine(to: CGPoint(x: x + size.height, y: size.height))
                    x += step
                }
                var cx: CGFloat = 0
                while cx < span {
                    cross.move(to: CGPoint(x: cx, y: 0))
                    cross.addLine(to: CGPoint(x: cx - size.height, y: size.height))
                    cx += step * 2.0
                }
                strokeEmbossed(primary, color: baseInk.opacity(alpha * 0.92), lineWidth: 0.62)
                ctx.stroke(cross, with: .color(baseInk.opacity(alpha * 0.36)), lineWidth: 0.45)

            case .pro:
                // 极光铂银：表盘级同心建筑弧纹（从左下角优雅扩散）
                let center = CGPoint(x: -18 + shiftX * 0.4, y: size.height + 24 + shiftY * 0.4)
                var major = Path()
                var minor = Path()
                var r: CGFloat = 24
                var idx = 0
                while r < size.width * 1.15 {
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    if idx % 2 == 0 { major.addEllipse(in: rect) } else { minor.addEllipse(in: rect) }
                    r += 9.5
                    idx += 1
                }
                strokeEmbossed(major, color: strokeColor, lineWidth: 0.72)
                ctx.stroke(minor, with: .color(baseInk.opacity(alpha * 0.55)), lineWidth: 0.48)

            case .team:
                // 翡翠墨玉：Art-Deco 几何菱形人字织纹 + 节点微钻
                let cellW: CGFloat = 17
                let cellH: CGFloat = 11.5
                var p = Path()
                var nodes = Path()
                var y: CGFloat = -cellH + shiftY * 0.3
                while y < size.height + cellH {
                    var x: CGFloat = -cellW + shiftX * 0.3
                    while x < size.width + cellW {
                        p.move(to: CGPoint(x: x, y: y + cellH * 0.5))
                        p.addLine(to: CGPoint(x: x + cellW * 0.5, y: y))
                        p.addLine(to: CGPoint(x: x + cellW, y: y + cellH * 0.5))
                        p.addLine(to: CGPoint(x: x + cellW * 0.5, y: y + cellH))
                        p.closeSubpath()
                        nodes.addEllipse(in: CGRect(x: x - 0.75, y: y + cellH * 0.5 - 0.75, width: 1.5, height: 1.5))
                        x += cellW
                    }
                    y += cellH
                }
                strokeEmbossed(p, color: baseInk.opacity(alpha * 0.92), lineWidth: 0.62)
                ctx.fill(nodes, with: .color(baseInk.opacity(alpha * 0.75)))

            case .max:
                // 绯红玫瑰金：经典高端金属卡扭索波浪纹（Guilloché Sine Waves）
                var waves = Path()
                for waveIdx in 0..<8 {
                    let baseY = size.height * (0.11 + CGFloat(waveIdx) * 0.112) + shiftY * 0.35
                    let phase = Double(waveIdx) * 0.72 + Double(shiftX) * 0.04
                    let amp: CGFloat = 11.0 + CGFloat(waveIdx % 3) * 2.5
                    var x: CGFloat = 0
                    while x <= size.width {
                        let norm = Double(x / max(1, size.width))
                        let y = baseY + CGFloat(sin(norm * .pi * 4.2 + phase)) * amp
                        if x == 0 { waves.move(to: CGPoint(x: x, y: y)) } else { waves.addLine(to: CGPoint(x: x, y: y)) }
                        x += 4
                    }
                }
                strokeEmbossed(waves, color: strokeColor, lineWidth: 0.72)

            case .flagship:
                // 黑金尊享：瑞士高级制表级拉丝金属斜纹 + 右下角表盘太阳纹（Sunburst Guilloché）+ Art-Deco 切角金线内框
                let hairlineStep: CGFloat = 11.5
                var fineSlant = Path()
                let span = size.width + size.height
                var sx: CGFloat = -size.height + shiftX * 0.25
                while sx < span {
                    fineSlant.move(to: CGPoint(x: sx, y: 0))
                    fineSlant.addLine(to: CGPoint(x: sx + size.height, y: size.height))
                    sx += hairlineStep
                }
                ctx.stroke(fineSlant, with: .color(baseInk.opacity(alpha * 0.44)), lineWidth: 0.45)

                // 右下角放射状表盘太阳纹（柔托右侧水印，不与左侧方案文字冲突）
                let sunOrigin = CGPoint(x: size.width * 0.90 + shiftX * 0.3, y: size.height * 0.96 + shiftY * 0.3)
                let innerR: CGFloat = 34
                let outerR: CGFloat = max(size.width, size.height) * 1.15
                var sunRays = Path()
                let rayCount = 22
                for idx in 0..<rayCount {
                    let frac = Double(idx) / Double(rayCount - 1)
                    let angle = .pi + frac * (.pi * 0.56) // 从左下 180° 向上展开至左上方 ~280°
                    let dx = cos(angle)
                    let dy = sin(angle)
                    sunRays.move(to: CGPoint(x: sunOrigin.x + dx * innerR, y: sunOrigin.y + dy * innerR))
                    sunRays.addLine(to: CGPoint(x: sunOrigin.x + dx * outerR, y: sunOrigin.y + dy * outerR))
                }
                ctx.stroke(sunRays, with: .color(baseInk.opacity(alpha * 0.50)), lineWidth: 0.42)

                // Art-Deco 45° 切角香槟金双细线内框 + 四角菱形微钻点缀
                let inset: CGFloat = 9.0
                let chamfer: CGFloat = 10.0
                let minX = inset
                let maxX = size.width - inset
                let minY = inset
                let maxY = size.height - inset
                var frame = Path()
                frame.move(to: CGPoint(x: minX + chamfer, y: minY))
                frame.addLine(to: CGPoint(x: maxX - chamfer, y: minY))
                frame.addLine(to: CGPoint(x: maxX, y: minY + chamfer))
                frame.addLine(to: CGPoint(x: maxX, y: maxY - chamfer))
                frame.addLine(to: CGPoint(x: maxX - chamfer, y: maxY))
                frame.addLine(to: CGPoint(x: minX + chamfer, y: maxY))
                frame.addLine(to: CGPoint(x: minX, y: maxY - chamfer))
                frame.addLine(to: CGPoint(x: minX, y: minY + chamfer))
                frame.closeSubpath()
                strokeEmbossed(frame, color: baseInk.opacity(alpha * 0.72), lineWidth: 0.55)

                let cornerOffsets: [(CGFloat, CGFloat)] = [
                    (minX + chamfer * 0.34, minY + chamfer * 0.34),
                    (maxX - chamfer * 0.34, minY + chamfer * 0.34),
                    (maxX - chamfer * 0.34, maxY - chamfer * 0.34),
                    (minX + chamfer * 0.34, maxY - chamfer * 0.34),
                ]
                var diamonds = Path()
                let dr: CGFloat = 1.65
                for (dx, dy) in cornerOffsets {
                    diamonds.move(to: CGPoint(x: dx, y: dy - dr))
                    diamonds.addLine(to: CGPoint(x: dx + dr, y: dy))
                    diamonds.addLine(to: CGPoint(x: dx, y: dy + dr))
                    diamonds.addLine(to: CGPoint(x: dx - dr, y: dy))
                    diamonds.closeSubpath()
                }
                ctx.fill(diamonds, with: .color(baseInk.opacity(alpha * 0.85)))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct HoloExpandedScanlines: View, Animatable {
    var unit: CGPoint
    var hoverAmount: Double
    let isDark: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, Double> {
        get { AnimatablePair(AnimatablePair(unit.x, unit.y), hoverAmount) }
        set {
            unit = CGPoint(x: newValue.first.first, y: newValue.first.second)
            hoverAmount = newValue.second
        }
    }

    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 7.5
            let shift = (unit.x - 0.5) * 16
            let diag = size.width + size.height
            var x: CGFloat = -size.height + shift.truncatingRemainder(dividingBy: step)
            let baseOpacity = 0.018 + ((isDark ? 0.018 : 0.014) * hoverAmount)
            let color = (isDark ? Color.white : Color(red: 0.35, green: 0.45, blue: 0.65))
                .opacity(baseOpacity)
            while x < diag {
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x + size.height, y: size.height))
                context.stroke(p, with: .color(color), lineWidth: 0.55)
                x += step
            }
        }
        .allowsHitTesting(false)
    }
}

private struct HoloExpandedParticles: View {
    var unit: CGPoint
    var hoverAmount: Double
    var time: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Mote {
        let x: CGFloat
        let y: CGFloat
        let size: CGFloat
        let depth: CGFloat
        let speed: CGFloat
        let phase: CGFloat
        let isSparkle: Bool
    }

    private static let particles: [Mote] = [
        Mote(x: 0.08, y: 0.12, size: 2.0, depth: 0.95, speed: 0.44, phase: 0.2, isSparkle: true),
        Mote(x: 0.14, y: 0.32, size: 1.4, depth: 0.58, speed: 0.32, phase: 1.5, isSparkle: false),
        Mote(x: 0.19, y: 0.58, size: 2.2, depth: 0.86, speed: 0.38, phase: 2.9, isSparkle: false),
        Mote(x: 0.10, y: 0.80, size: 1.6, depth: 0.72, speed: 0.28, phase: 4.1, isSparkle: false),
        Mote(x: 0.25, y: 0.18, size: 1.3, depth: 0.50, speed: 0.46, phase: 0.8, isSparkle: false),
        Mote(x: 0.29, y: 0.46, size: 2.5, depth: 1.00, speed: 0.35, phase: 5.0, isSparkle: true),
        Mote(x: 0.34, y: 0.72, size: 1.5, depth: 0.64, speed: 0.30, phase: 3.3, isSparkle: false),
        Mote(x: 0.39, y: 0.90, size: 1.8, depth: 0.78, speed: 0.41, phase: 1.2, isSparkle: false),
        Mote(x: 0.44, y: 0.10, size: 2.1, depth: 0.88, speed: 0.36, phase: 4.6, isSparkle: false),
        Mote(x: 0.49, y: 0.36, size: 1.3, depth: 0.54, speed: 0.29, phase: 2.1, isSparkle: false),
        Mote(x: 0.53, y: 0.64, size: 2.4, depth: 0.94, speed: 0.42, phase: 0.5, isSparkle: true),
        Mote(x: 0.58, y: 0.84, size: 1.4, depth: 0.60, speed: 0.27, phase: 3.8, isSparkle: false),
        Mote(x: 0.63, y: 0.22, size: 2.2, depth: 0.90, speed: 0.39, phase: 1.8, isSparkle: true),
        Mote(x: 0.68, y: 0.50, size: 1.5, depth: 0.66, speed: 0.33, phase: 4.4, isSparkle: false),
        Mote(x: 0.73, y: 0.76, size: 2.0, depth: 0.82, speed: 0.45, phase: 2.4, isSparkle: false),
        Mote(x: 0.78, y: 0.14, size: 1.6, depth: 0.70, speed: 0.31, phase: 5.5, isSparkle: false),
        Mote(x: 0.83, y: 0.40, size: 2.6, depth: 1.00, speed: 0.40, phase: 3.0, isSparkle: true),
        Mote(x: 0.88, y: 0.66, size: 1.4, depth: 0.56, speed: 0.34, phase: 0.9, isSparkle: false),
        Mote(x: 0.92, y: 0.26, size: 1.9, depth: 0.84, speed: 0.43, phase: 2.0, isSparkle: true),
        Mote(x: 0.90, y: 0.86, size: 1.7, depth: 0.74, speed: 0.37, phase: 4.9, isSparkle: false),
        Mote(x: 0.22, y: 0.92, size: 1.5, depth: 0.62, speed: 0.26, phase: 1.4, isSparkle: false),
        Mote(x: 0.46, y: 0.54, size: 1.6, depth: 0.68, speed: 0.35, phase: 3.6, isSparkle: false),
        Mote(x: 0.66, y: 0.08, size: 1.8, depth: 0.76, speed: 0.41, phase: 5.2, isSparkle: false),
        Mote(x: 0.76, y: 0.92, size: 2.2, depth: 0.92, speed: 0.39, phase: 0.4, isSparkle: true),
        Mote(x: 0.15, y: 0.44, size: 1.2, depth: 0.48, speed: 0.25, phase: 2.7, isSparkle: false),
        Mote(x: 0.84, y: 0.52, size: 1.3, depth: 0.52, speed: 0.30, phase: 4.2, isSparkle: false),
        Mote(x: 0.36, y: 0.26, size: 2.0, depth: 0.85, speed: 0.44, phase: 1.1, isSparkle: true),
        Mote(x: 0.56, y: 0.42, size: 1.4, depth: 0.60, speed: 0.28, phase: 3.5, isSparkle: false),
    ]

    private static let spectrum: [Color] = [
        .white,
        Color(red: 0.52, green: 0.94, blue: 1.0),
        Color(red: 0.78, green: 0.68, blue: 1.0),
        Color(red: 1.0, green: 0.66, blue: 0.86),
        Color(red: 1.0, green: 0.88, blue: 0.54),
    ]

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: true) { context, size in
            let t = reduceMotion ? 0 : time
            let dx = CGFloat(unit.x - 0.5) * 22
            let dy = CGFloat(unit.y - 0.5) * 18

            for (index, mote) in Self.particles.enumerated() {
                let driftX = sin(t * Double(mote.speed) + Double(mote.phase)) * 0.014
                let driftY = cos(t * Double(mote.speed) * 0.85 + Double(mote.phase)) * 0.018
                let x = (mote.x + CGFloat(driftX)) * size.width + dx * mote.depth
                let y = (mote.y + CGFloat(driftY)) * size.height + dy * mote.depth
                let twinkle = 0.55 + 0.45 * sin(t * 2.1 + Double(mote.phase) * 1.4)
                let alpha = (0.76 + 0.24 * hoverAmount) * Double(mote.depth) * twinkle
                let tint = Self.spectrum[index % Self.spectrum.count]

                if mote.isSparkle {
                    let r = mote.size * CGFloat(2.8 + 0.6 * hoverAmount) * CGFloat(0.75 + 0.25 * twinkle)
                    let glowR = r * 1.9
                    context.fill(
                        Path(ellipseIn: CGRect(x: x - glowR, y: y - glowR, width: glowR * 2, height: glowR * 2)),
                        with: .color(tint.opacity(0.16 * alpha))
                    )
                    var star = Path()
                    star.move(to: CGPoint(x: x, y: y - r))
                    star.addQuadCurve(to: CGPoint(x: x + r, y: y), control: CGPoint(x: x + r * 0.14, y: y - r * 0.14))
                    star.addQuadCurve(to: CGPoint(x: x, y: y + r), control: CGPoint(x: x + r * 0.14, y: y + r * 0.14))
                    star.addQuadCurve(to: CGPoint(x: x - r, y: y), control: CGPoint(x: x - r * 0.14, y: y + r * 0.14))
                    star.addQuadCurve(to: CGPoint(x: x, y: y - r), control: CGPoint(x: x - r * 0.14, y: y - r * 0.14))
                    star.closeSubpath()
                    context.fill(star, with: .color(tint.opacity(min(1, 0.95 * alpha))))
                } else {
                    let glowSide = mote.size * 3.8
                    context.fill(
                        Path(ellipseIn: CGRect(x: x - glowSide / 2, y: y - glowSide / 2, width: glowSide, height: glowSide)),
                        with: .color(tint.opacity(0.18 * alpha))
                    )
                    context.fill(
                        Path(ellipseIn: CGRect(x: x - mote.size / 2, y: y - mote.size / 2, width: mote.size, height: mote.size)),
                        with: .color(tint.opacity(min(1, 1.0 * alpha)))
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// Refresh only the countdown, once a minute and at the exact reset boundary.
// A finite schedule avoids keeping a timer alive after the window has expired.
private struct QuotaResetSchedule: TimelineSchedule {
    let resetDate: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        AnySequence {
            var next = startDate
            var finished = startDate > resetDate
            var isFirst = true
            return AnyIterator<Date> {
                guard !finished else { return nil }
                let date = next
                if date >= resetDate {
                    finished = true
                } else if isFirst {
                    // Align subsequent ticks to displayed minute boundaries.
                    let wholeMinutes = floor(resetDate.timeIntervalSince(date) / 60)
                    next = resetDate.addingTimeInterval(-wholeMinutes * 60)
                    if next <= date { next = min(date.addingTimeInterval(60), resetDate) }
                    isFirst = false
                } else {
                    next = min(date.addingTimeInterval(60), resetDate)
                }
                return date
            }
        }
    }
}

private struct QuotaResetCountdown: View {
    let window: AgentUsageWindow
    let palette: HarborPalette
    var compact = false

    var body: some View {
        if let reset = window.resetsAt, reset > Date().timeIntervalSince1970 {
            TimelineView(QuotaResetSchedule(resetDate: Date(timeIntervalSince1970: reset))) { timeline in
                label(now: timeline.date.timeIntervalSince1970)
            }
        } else {
            label(now: Date().timeIntervalSince1970)
        }
    }

    private func label(now: Double) -> some View {
        HStack(spacing: 3) {
            if !compact {
                Image(systemName: "clock")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(resetText(now: now))
                .harborFont(compact ? 10 : 10.5, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(palette.secondary)
        .padding(.horizontal, compact ? 0 : 6)
        .padding(.vertical, compact ? 0 : 3)
        .background {
            if !compact { Capsule().fill(palette.subtleFill) }
        }
        .accessibilityElement(children: .combine)
    }

    private func resetText(now: Double) -> String {
        guard let reset = window.resetsAt else {
            return window.usedPercent == 0 ? "满额待命" : "周期滚动"
        }
        let seconds = reset - now
        guard seconds > 0 else { return "等待重置" }
        let totalMinutes = max(1, Int(ceil(seconds / 60)))
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days)天\(hours)时后重置" }
        if hours > 0 { return minutes == 0 ? "\(hours)小时后重置" : "\(hours)时\(minutes)分后重置" }
        return "\(minutes)分后重置"
    }
}

// MARK: - Animated Quota Bar, 22-Day Cost Spark Bars & 7x28 Token Activity Heatmap

private struct QuotaAnimatedProgressBar: View {
    let remaining: Double
    let height: CGFloat
    let palette: HarborPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animatedRemaining: Double = 0

    var body: some View {
        let target = min(100, max(0, remaining))
        let displayed = reduceMotion ? target : animatedRemaining
        let fillColors: [Color] = {
            if target < 10 {
                return [palette.crimson, palette.crimson.opacity(0.84)]
            }
            if target < 25 {
                return [palette.amber, palette.amber.opacity(0.84)]
            }
            return [palette.emerald, palette.emeraldBright]
        }()
        GeometryReader { geometry in
            let totalW = geometry.size.width
            let fillW = totalW * CGFloat(displayed / 100.0)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.trackFill)
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.6))
                if fillW > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: fillColors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: fillW)
                }
            }
        }
        .frame(height: height)
        .onAppear {
            guard !reduceMotion else { animatedRemaining = target; return }
            animatedRemaining = 0
            withAnimation(.spring(response: 0.56, dampingFraction: 0.82).delay(0.05)) {
                animatedRemaining = target
            }
        }
        .onChange(of: target) { _, newValue in
            withAnimation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.82)) {
                animatedRemaining = newValue
            }
        }
        .accessibilityHidden(true)
    }
}

private struct QuotaCostSparkBars: View {
    let points: [AgentDailyUsagePoint]
    let now: Double
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealAt = Date()
    @State private var revealDone = false
    @State private var hoveredIndex: Int? = nil
    @State private var hoverExitTask: Task<Void, Never>? = nil
    @State private var chartWidth: CGFloat = 1

    private static let dayCount = 22
    @State private var seriesCache = QuotaDayCache<[AgentDailyUsagePoint], [BarDatum]>()

    private struct BarDatum {
        let label: String
        let value: Double
        let costUSD: Double?
        let tokens: Int
        let isEstimated: Bool
    }

    var body: some View {
        let series = seriesCache.resolve(points, at: Date(timeIntervalSince1970: now), build: barSeries)
        let hasAny = series.contains { $0.value > 0 }
        let peak = max(0.0001, series.map(\.value).max() ?? 1)
        let ink = colorScheme == .dark ? Color.white : Color(red: 0.10, green: 0.13, blue: 0.20)

        VStack(alignment: .leading, spacing: 4) {
            TimelineView(.animation(minimumInterval: HarborMotion.frameInterval(fps: 60), paused: reduceMotion || !hasAny || revealDone)) { timeline in
                let elapsed = (reduceMotion || revealDone) ? 2.0 : max(0, timeline.date.timeIntervalSince(revealAt))
                Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                    let n = CGFloat(Self.dayCount)
                    let spacing: CGFloat = 3.0
                    let barW = max(3.5, (size.width - spacing * (n - 1)) / n)
                    for (idx, item) in series.enumerated() {
                        let val = item.value
                        let x = CGFloat(idx) * (barW + spacing)
                        let isHovered = hoveredIndex == idx
                        if !hasAny {
                            let idleH: CGFloat = 2.5
                            let rect = CGRect(x: x, y: size.height - idleH, width: barW, height: idleH)
                            context.fill(
                                Path(roundedRect: rect, cornerRadius: 2.0),
                                with: .color(ink.opacity(colorScheme == .dark ? 0.14 : 0.12))
                            )
                            continue
                        }
                        let barDelay = Double(idx) * 0.016
                        let localP = min(1.0, max(0.0, (elapsed - barDelay) / 0.36))
                        let eased = 1.0 - pow(1.0 - localP, 3)
                        // Use a gentle power curve so low/medium/high days remain visually distinct
                        // even when a single spike day is 10x larger than typical days.
                        let linearRatio = val > 0 ? min(1, max(0, val / peak)) : 0
                        let visualRatio = val > 0 ? min(1, max(0.10, pow(linearRatio, 0.70))) : 0
                        let targetH = val > 0 ? max(4.5, size.height * CGFloat(visualRatio)) : 2.5
                        let barH = val > 0 ? max(2.5, targetH * CGFloat(eased)) : 2.5
                        let rect = CGRect(x: x, y: size.height - barH, width: barW, height: barH)
                        let baseOpacity: Double = if val <= 0 {
                            colorScheme == .dark ? 0.13 : 0.10
                        } else if visualRatio >= 0.75 {
                            colorScheme == .dark ? 0.94 : 0.88
                        } else if visualRatio >= 0.42 {
                            colorScheme == .dark ? 0.64 : 0.58
                        } else {
                            colorScheme == .dark ? 0.36 : 0.32
                        }
                        let finalOpacity = isHovered ? min(1.0, baseOpacity + 0.28) : baseOpacity
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: 2.2),
                            with: .color(ink.opacity(finalOpacity * (0.35 + 0.65 * eased)))
                        )
                    }
                }
            }
            .frame(height: 36)
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { chartWidth = max(1, geo.size.width) }
                    .onChange(of: geo.size.width) { _, w in chartWidth = max(1, w) }
            })
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverExitTask?.cancel()
                    hoverExitTask = nil
                    let step = chartWidth / CGFloat(Self.dayCount)
                    let idx = min(Self.dayCount - 1, max(0, Int(loc.x / max(1, step))))
                    if hoveredIndex != idx {
                        if hoveredIndex == nil {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                                hoveredIndex = idx
                            }
                        } else {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                                hoveredIndex = idx
                            }
                        }
                    }
                case .ended:
                    guard hoveredIndex != nil else { return }
                    hoverExitTask?.cancel()
                    hoverExitTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(240))
                        guard !Task.isCancelled else { return }
                        withAnimation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.92)) {
                            hoveredIndex = nil
                        }
                    }
                }
            }

            let displayIndex: Int? = {
                if let idx = hoveredIndex, series.indices.contains(idx) { return idx }
                if let latestActive = series.lastIndex(where: { $0.value > 0 }) { return latestActive }
                return series.isEmpty ? nil : series.count - 1
            }()
            if let idx = displayIndex, series.indices.contains(idx) {
                let item = series[idx]
                HStack(spacing: 6) {
                    Text(item.label)
                        .harborFont(9, weight: .semibold, design: .rounded)
                        .foregroundStyle(ink.opacity(0.72))
                    if let cost = item.costUSD, cost > 0 {
                        Text(item.isEstimated ? "约 \(Self.formatCost(cost))" : Self.formatCost(cost))
                            .harborFont(9.5, weight: .bold, design: .rounded)
                            .foregroundStyle(ink.opacity(0.92))
                            .contentTransition(.numericText())
                    } else if item.tokens == 0 {
                        Text("无用量")
                            .harborFont(9, weight: .medium)
                            .foregroundStyle(ink.opacity(0.45))
                    }
                    if item.tokens > 0 {
                        Text(Self.formatTokens(item.tokens))
                            .harborFont(9, weight: .medium, design: .rounded)
                            .foregroundStyle(ink.opacity(0.55))
                            .contentTransition(.numericText())
                    }
                    Spacer(minLength: 0)
                }
                .monospacedDigit()
            }
        }
        .clipped()
        .onAppear {
            revealAt = Date()
            revealDone = false
        }
        .onDisappear {
            hoverExitTask?.cancel()
            hoverExitTask = nil
        }
        .task(id: points.count) {
            revealAt = Date()
            revealDone = false
            do { try await Task.sleep(for: .milliseconds(850)) }
            catch { return }
            revealDone = true
        }
        .accessibilityHidden(true)
    }

    private func barSeries(calendar cal: Calendar, today: Date) -> [BarDatum] {
        let byKey = AgentDailyUsagePoint.groupedByDay(points)
        let fmt = Self.dayKeyFormatter
        let labelFmt = Self.shortDayFormatter
        fmt.timeZone = cal.timeZone
        labelFmt.timeZone = cal.timeZone

        let windowDays: [(key: String, label: String, point: AgentDailyUsagePoint?)] = (0..<Self.dayCount).reversed().map { offset in
            guard let d = cal.date(byAdding: .day, value: -offset, to: today) else {
                return ("", "", nil)
            }
            let key = fmt.string(from: d)
            return (key, labelFmt.string(from: d), byKey[key])
        }

        // Keep every bar in a single consistent unit: NEVER mix USD with raw token counts.
        let costDays = points.filter { ($0.costUSD ?? 0) > 0 }
        let hasCostUnit = !costDays.isEmpty
        let avgUSDPerToken: Double? = {
            let paired = costDays.filter { $0.tokens > 0 }
            let totalTokens = paired.reduce(0.0) { $0 + Double($1.tokens) }
            let totalCost = paired.reduce(0.0) { $0 + ($1.costUSD ?? 0) }
            guard totalTokens > 0, totalCost > 0 else { return nil }
            return totalCost / totalTokens
        }()

        return windowDays.map { entry in
            guard let pt = entry.point else {
                return BarDatum(label: entry.label, value: 0, costUSD: nil, tokens: 0, isEstimated: false)
            }
            if hasCostUnit {
                if let c = pt.costUSD, c > 0 {
                    return BarDatum(label: entry.label, value: c, costUSD: c, tokens: pt.tokens, isEstimated: false)
                }
                if pt.tokens > 0, let rate = avgUSDPerToken {
                    let est = Double(pt.tokens) * rate
                    return BarDatum(label: entry.label, value: est, costUSD: est, tokens: pt.tokens, isEstimated: true)
                }
                return BarDatum(label: entry.label, value: 0, costUSD: nil, tokens: pt.tokens, isEstimated: false)
            } else {
                return BarDatum(label: entry.label, value: Double(pt.tokens), costUSD: nil, tokens: pt.tokens, isEstimated: false)
            }
        }
    }

    private static func formatCost(_ usd: Double) -> String {
        if usd >= 100 { return String(format: "$%.0f", usd) }
        if usd >= 1 { return String(format: "$%.2f", usd) }
        return String(format: "$%.3f", usd)
    }

    private static func formatTokens(_ count: Int) -> String {
        let d = Double(count)
        if d >= 1_000_000_000 { return String(format: "%.2fB", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(count)"
    }

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "M/d"
        return f
    }()
}

private enum QuotaHeatmapMode: String, CaseIterable, Identifiable {
    case daily, weekly, cumulative

    var id: String { rawValue }

    var title: String {
        switch self {
        case .daily: "每天"
        case .weekly: "每周"
        case .cumulative: "累计"
        }
    }
}

private struct QuotaTokenHeatmap: View {
    let points: [AgentDailyUsagePoint]
    let mode: QuotaHeatmapMode
    @Environment(\.colorScheme) private var colorScheme

    private static let weeks = 28
    private static let rows = 7
    private struct GridInput: Equatable {
        let points: [AgentDailyUsagePoint]
        let mode: QuotaHeatmapMode
    }
    @State private var gridCache = QuotaDayCache<GridInput, GridModel>()

    private struct GridModel {
        let levels: [[Int]]          // [col][row], -1 = future day, 0...4 = intensity
        let monthLabels: [(col: Int, text: String)]
    }

    var body: some View {
        let grid = gridCache.resolve(GridInput(points: points, mode: mode), build: buildGrid)
        let isDark = colorScheme == .dark
        let ink = isDark ? Color.white : Color(red: 0.08, green: 0.14, blue: 0.22)
        let palette = HarborPalette(scheme: colorScheme)
        VStack(alignment: .leading, spacing: 5) {
            Canvas { context, size in
                let cols = CGFloat(Self.weeks)
                let rCount = CGFloat(Self.rows)
                let gap: CGFloat = 2.4
                let cellW = (size.width - gap * (cols - 1)) / cols
                let cellH = (size.height - gap * (rCount - 1)) / rCount
                let side = min(cellW, cellH)
                let xStep = (size.width - side) / max(1, cols - 1)
                let yStep = (size.height - side) / max(1, rCount - 1)

                for col in 0..<Self.weeks {
                    for row in 0..<Self.rows {
                        let lv = grid.levels[col][row]
                        let rect = CGRect(x: CGFloat(col) * xStep, y: CGFloat(row) * yStep, width: side, height: side)
                        let alpha: Double = switch lv {
                        case -1: isDark ? 0.025 : 0.025
                        case 0: isDark ? 0.068 : 0.065
                        case 1: isDark ? 0.20 : 0.22
                        case 2: isDark ? 0.38 : 0.42
                        case 3: isDark ? 0.64 : 0.66
                        default: isDark ? 0.94 : 0.90
                        }
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: 2.0),
                            with: .color(ink.opacity(alpha))
                        )
                    }
                }
            }
            .frame(height: 64)

            GeometryReader { geo in
                let colStride = geo.size.width / CGFloat(Self.weeks)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(grid.monthLabels.enumerated()), id: \.offset) { _, item in
                        Text(item.text)
                            .harborFont(8.5, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                            .offset(x: min(geo.size.width - 22, CGFloat(item.col) * colStride))
                    }
                }
            }
            .frame(height: 11)
        }
        .accessibilityHidden(true)
    }

    private func buildGrid(calendar cal: Calendar, today: Date) -> GridModel {
        let weekdayIndex = (cal.component(.weekday, from: today) + 5) % 7 // Mon=0 ... Sun=6
        let currentWeekStart = cal.date(byAdding: .day, value: -weekdayIndex, to: today) ?? today
        let gridStart = cal.date(byAdding: .day, value: -(Self.weeks - 1) * 7, to: currentWeekStart) ?? today

        var tokenMap: [String: Double] = [:]
        for pt in points {
            tokenMap[pt.dayKey, default: 0] += Double(pt.tokens)
        }
        let fmt = Self.dayKeyFormatter
        fmt.timeZone = cal.timeZone

        var rawValues = Array(repeating: Array(repeating: 0.0, count: Self.rows), count: Self.weeks)
        var isFuture = Array(repeating: Array(repeating: false, count: Self.rows), count: Self.weeks)
        var monthMarks: [(col: Int, text: String)] = []
        var lastMonth = -1
        var lastLabelCol = -4

        var runningTotal = 0.0
        for col in 0..<Self.weeks {
            var weekSum = 0.0
            for row in 0..<Self.rows {
                let dayOffset = col * 7 + row
                guard let date = cal.date(byAdding: .day, value: dayOffset, to: gridStart) else { continue }
                if row == 0 {
                    let m = cal.component(.month, from: date)
                    if m != lastMonth {
                        lastMonth = m
                        if col - lastLabelCol >= 3 && col <= Self.weeks - 2 {
                            monthMarks.append((col: col, text: "\(m)月"))
                            lastLabelCol = col
                        }
                    }
                }
                if date > today {
                    isFuture[col][row] = true
                    continue
                }
                let v = tokenMap[fmt.string(from: date)] ?? 0
                rawValues[col][row] = v
                weekSum += v
            }
            if mode == .weekly {
                for row in 0..<Self.rows where !isFuture[col][row] {
                    rawValues[col][row] = weekSum > 0 ? (rawValues[col][row] * 0.35 + (weekSum / 7.0) * 0.65) : 0
                }
            } else if mode == .cumulative {
                for row in 0..<Self.rows where !isFuture[col][row] {
                    runningTotal += rawValues[col][row]
                    rawValues[col][row] = runningTotal
                }
            }
        }

        let positiveLogs = rawValues.flatMap { $0 }.filter { $0 > 0 }.map { log1p($0) }
        let maxLog = positiveLogs.max() ?? 1
        let minLog = positiveLogs.min() ?? 0
        let span = max(0.5, maxLog - minLog)

        var levels = Array(repeating: Array(repeating: 0, count: Self.rows), count: Self.weeks)
        for col in 0..<Self.weeks {
            for row in 0..<Self.rows {
                if isFuture[col][row] {
                    levels[col][row] = -1
                } else {
                    let v = rawValues[col][row]
                    if v <= 0 {
                        levels[col][row] = 0
                    } else if mode == .cumulative {
                        let ratio = v / max(1, runningTotal)
                        levels[col][row] = ratio > 0.82 ? 4 : ratio > 0.55 ? 3 : ratio > 0.25 ? 2 : 1
                    } else {
                        let norm = (log1p(v) - minLog) / span
                        levels[col][row] = norm >= 0.78 ? 4 : norm >= 0.50 ? 3 : norm >= 0.22 ? 2 : 1
                    }
                }
            }
        }
        return GridModel(levels: levels, monthLabels: monthMarks)
    }

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// MARK: - Dual Arc Gauge & Overview Power / Vitals / Memory Components

private struct GeminiDualArcGauge: View {
    let levels: AgentProviderUsage.GeminiDualArcLevels

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outerR = min(size.width, size.height) * 0.43
            let innerR = min(size.width, size.height) * 0.25

            drawArc(in: &context, center: center, radius: outerR, lineWidth: 3.1,
                    startDeg: -79, spanDeg: 214, remaining: levels.outerMajorGemini, tint: .cyan)
            drawArc(in: &context, center: center, radius: outerR, lineWidth: 3.1,
                    startDeg: 157, spanDeg: 104, remaining: levels.outerMinorClaudeGPT, tint: .orange)

            drawArc(in: &context, center: center, radius: innerR, lineWidth: 2.8,
                    startDeg: -75, spanDeg: 202, remaining: levels.innerMajorGemini, tint: .cyan)
            drawArc(in: &context, center: center, radius: innerR, lineWidth: 2.8,
                    startDeg: 157, spanDeg: 98, remaining: levels.innerMinorClaudeGPT, tint: .orange)
        }
        .accessibilityHidden(true)
    }

    private func drawArc(
        in context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        lineWidth: CGFloat,
        startDeg: Double,
        spanDeg: Double,
        remaining: Double?,
        tint: Color
    ) {
        var track = Path()
        track.addArc(center: center, radius: radius,
                     startAngle: .degrees(startDeg),
                     endAngle: .degrees(startDeg + spanDeg),
                     clockwise: false)
        context.stroke(track, with: .color(tint.opacity(remaining == nil ? 0.38 : 0.24)),
                       style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))

        guard let remaining, remaining > 0 else { return }
        let clamped = min(100, max(0, remaining))
        let sweep = spanDeg * (clamped / 100.0)
        guard sweep > 0.5 else { return }
        var fill = Path()
        fill.addArc(center: center, radius: radius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(startDeg + sweep),
                    clockwise: false)
        context.stroke(fill, with: .color(tint),
                       style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
    }
}

private struct MenuPowerSection: View {
    let sample: MenuPowerSample?
    let measured: Bool
    @Environment(\.colorScheme) private var colorScheme
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    var body: some View {
        if sample == nil && measured {
            HStack(spacing: 5) {
                LucideIcon(glyph: .zapOff, size: 12, strokeWidth: 1.75)
                    .foregroundStyle(palette.tertiary)
                Text("暂无功率读数")
                    .harborFont(11, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
        } else {
            HStack(spacing: 6) {
                metricTile(glyph: .plug, title: "电源输入", watts: sample?.adapter, highlight: (sample?.adapter ?? 0) > 0.2)
                metricTile(
                    glyph: (sample?.battery ?? 0) > 0.05 ? .batteryCharging : .battery,
                    title: batteryTitle,
                    watts: sample?.battery.map(abs),
                    highlight: abs(sample?.battery ?? 0) > 0.2
                )
                metricTile(glyph: .laptop, title: "本机耗电", watts: sample?.system, highlight: true)
            }
        }
    }

    private var batteryTitle: LocalizedStringKey {
        guard let watts = sample?.battery else { return "电池" }
        if abs(watts) < 0.05 { return "电池待机" }
        return watts > 0 ? "电池充电" : "电池供电"
    }

    private func metricTile(glyph: LucideGlyph, title: LocalizedStringKey, watts: Double?, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                LucideIcon(glyph: glyph, size: 11.5, strokeWidth: 1.75)
                    .foregroundStyle(highlight ? palette.emerald : palette.tertiary)
                Text(title)
                    .harborFont(9, weight: .medium)
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(watts?.formatted(.number.precision(.fractionLength(1))) ?? "—")
                    .harborFont(14.5, weight: .bold, design: .rounded)
                    .foregroundStyle(palette.primary)
                    .monospacedDigit()
                if watts != nil {
                    Text("W")
                        .harborFont(9, weight: .semibold)
                        .foregroundStyle(palette.tertiary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 5.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
        .accessibilityValue(watts.map { $0.formatted(.number.precision(.fractionLength(1))) + " W" } ?? "—")
    }
}

private struct OverviewSystemSummaryCard: View {
    let sample: MenuPowerSample?
    let measured: Bool
    let openDetail: () -> Void

    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }

    var body: some View {
        let hw = monitor.sample
        let cpuFrac = hw?.cpu ?? 0
        let gpuFrac = hw?.gpu ?? 0
        let memFrac = (hw?.memoryTotal ?? 0) > 0 ? (hw?.memoryFraction ?? 0) : 0
        let tempVal = hw?.cpuTemperature
        let tempFrac = tempVal.map { min(1, max(0, ($0 - 30) / 65)) } ?? 0

        Button(action: openDetail) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    LucideIcon(glyph: .zap, size: 12.5, strokeWidth: 1.75)
                        .foregroundStyle(palette.primary)
                    Text("系统与功耗")
                        .harborFont(12, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    if let sample {
                        Circle()
                            .fill(sample.pluggedIn ? palette.emerald : palette.amber)
                            .frame(width: 5, height: 5)
                    }
                    Spacer(minLength: 4)
                    if let sys = sample?.system {
                        Text(sys.formatted(.number.precision(.fractionLength(1))) + " W")
                            .harborFont(12, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                    }
                    LucideIcon(glyph: .chevronRight, size: 12, strokeWidth: 1.75)
                        .foregroundStyle(palette.tertiary)
                }

                // 4-column monochrome hardware vitals
                HStack(spacing: 8) {
                    vitalItem("CPU", value: percent(hw?.cpu), level: cpuFrac)
                    vitalItem("GPU", value: percent(hw?.gpu), level: gpuFrac)
                    vitalItem("内存", value: memory(hw), level: memFrac)
                    vitalItem("温度", value: tempVal.map { "\(Int($0.rounded()))°C" } ?? "—", level: tempFrac)
                }

                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 1)

                // 3-column power flow
                MenuPowerSection(sample: sample, measured: measured)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .harborLiquidGlassCard(radius: 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func vitalItem(_ title: String, value: String, level: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .harborFont(9, weight: .medium)
                .foregroundStyle(palette.tertiary)
            Text(value)
                .harborFont(12.5, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : HarborMotion.quick, value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.trackFill)
                    Capsule()
                        .fill(palette.primary.opacity(0.84))
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, level))))
                }
            }
            .frame(height: 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\((value * 100).rounded().formatted())%"
    }

    private func memory(_ sample: HarborHardwareSample?) -> String {
        guard let sample, sample.memoryTotal > 0 else { return "—" }
        let gigabytes = sample.memoryUsed / 1_073_741_824
        return gigabytes.formatted(.number.precision(.fractionLength(gigabytes < 10 ? 1 : 0))) + "G"
    }
}

private struct MenuVitalsLine: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }
    let openDetail: () -> Void

    var body: some View {
        let sample = monitor.sample
        let cpuFrac = sample?.cpu ?? 0
        let gpuFrac = sample?.gpu ?? 0
        let memFrac = (sample?.memoryTotal ?? 0) > 0 ? (sample?.memoryFraction ?? 0) : 0
        let tempVal = sample?.cpuTemperature
        let tempFrac = tempVal.map { min(1, max(0, ($0 - 30) / 65)) } ?? 0

        let cpuText = percent(sample?.cpu)
        let gpuText = percent(sample?.gpu)
        let memText = memory(sample)
        let tempText = tempVal.map { "\(Int($0.rounded()))°C" } ?? "—"

        Button(action: openDetail) {
            HStack(spacing: 6) {
                vitalTile("CPU", value: cpuText, level: cpuFrac, tint: HarborHardwareRings.cpuTint)
                vitalTile("GPU", value: gpuText, level: gpuFrac, tint: HarborHardwareRings.gpuTint)
                vitalTile("内存", value: memText, level: memFrac, tint: HarborHardwareRings.memoryTint)
                vitalTile("温度", value: tempText, level: tempFrac, tint: palette.amber)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(HarborJellyButtonStyle())
        .help("点击查看功率、硬件波形与内存排行")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("硬件概览")
        .accessibilityValue("CPU \(cpuText)，GPU \(gpuText)，内存 \(memText)，温度 \(tempText)")
        .accessibilityHint("打开功率页")
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func vitalTile(_ title: LocalizedStringKey, value: String, level: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 3.5) {
                Circle()
                    .fill(tint)
                    .frame(width: 5, height: 5)
                Text(title)
                    .harborFont(9, weight: .medium)
                    .foregroundStyle(palette.secondary)
            }
            Text(value)
                .harborFont(12.5, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : HarborMotion.quick, value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.trackFill)
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, level))))
                }
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ObsidianCardModifier(radius: 11))
    }

    private func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\((value * 100).rounded().formatted())%"
    }

    private func memory(_ sample: HarborHardwareSample?) -> String {
        guard let sample, sample.memoryTotal > 0 else { return "—" }
        let gigabytes = sample.memoryUsed / 1_073_741_824
        return gigabytes.formatted(.number.precision(.fractionLength(gigabytes < 10 ? 1 : 0))) + "G"
    }
}

@MainActor
final class MenuMemoryMonitor: ObservableObject {
    static let shared = MenuMemoryMonitor()
    static let history: TimeInterval = 60

    @Published private(set) var points: [MenuMemorySnapshot] = []
    private var sampler: Task<Void, Never>?
    private var idleTimer: Task<Void, Never>?

    private init() {}

    func start() {
        idleTimer?.cancel()
        idleTimer = nil
        guard sampler == nil else { return }
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                let sample = await MenuMemoryTelemetry.shared.read()
                guard !Task.isCancelled, let self else { return }
                let now = Date()
                var history = self.points.filter { now.timeIntervalSince($0.date) <= Self.history }
                if let sample { history.append(sample) }
                self.points = history
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    func stop(after grace: Duration = .seconds(6)) {
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.sampler?.cancel()
            self?.sampler = nil
        }
    }

    deinit { sampler?.cancel(); idleTimer?.cancel() }
}

private struct MenuMemoryTrend: View {
    private struct AppUsage: Decodable, Identifiable, Equatable {
        var id: String { path }
        let path: String
        let bytes: UInt64
    }

    private struct AppEntry: Identifiable, Equatable {
        var id: String { path }
        let path: String
        let name: String
        let bytes: UInt64
        let icon: NSImage

        static func == (left: AppEntry, right: AppEntry) -> Bool {
            left.path == right.path && left.bytes == right.bytes
        }
    }

    @MainActor
    private enum AppIconCache {
        private static var icons: [String: NSImage] = [:]
        static func icon(for path: String) -> NSImage {
            if let cached = icons[path] { return cached }
            let icon = NSWorkspace.shared.icon(forFile: path)
            icons[path] = icon
            return icon
        }
    }

    let readApps: () async -> Data
    var animateEntrance: Bool = true
    @ObservedObject private var monitor = MenuMemoryMonitor.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var palette: HarborPalette { HarborPalette(scheme: colorScheme) }
    @State private var apps: [AppUsage] = []
    @State private var entries: [AppEntry] = []
    @State private var measuredApps = false
    @State private var barsRevealed = false
    @State private var chartHovered = false
    private var points: [MenuMemorySnapshot] { monitor.points }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                LucideIcon(glyph: .hardDrive, size: 12.5, strokeWidth: 1.75)
                    .foregroundStyle(Color.primary)
                Text("物理内存")
                    .harborFont(12, weight: .semibold)
                    .foregroundStyle(.primary)
                if let current = points.last {
                    let badgeTint = Color.primary.opacity(current.pressure == .normal ? 0.48 : 0.85)
                    HStack(spacing: 3.5) {
                        Circle().fill(badgeTint).frame(width: 5, height: 5)
                        Text(current.pressure.label)
                            .harborFont(9, weight: .medium)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }
                Spacer(minLength: 4)
                if let current = points.last {
                    let pct = current.total > 0 ? Int((current.used / current.total * 100).rounded()) : 0
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(format(current.used)) GB")
                            .harborFont(15, weight: .bold, design: .rounded)
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                        Text("/ \(format(current.total))G · \(pct)%")
                            .harborFont(9.5, weight: .medium)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                } else {
                    HarborShimmerBlock(cornerRadius: 4)
                        .frame(width: 78, height: 14)
                }
            }

            ZStack {
                if let current = points.last {
                    VStack(alignment: .leading, spacing: 3) {
                        chart(current)
                            .frame(maxWidth: .infinity)
                            .frame(height: 76)
                            .onHover { chartHovered = $0 }
                            .accessibilityLabel("最近 60 秒内存趋势")
                        HStack {
                            Text("60 秒前")
                            Spacer()
                            Text("现在")
                        }
                        .harborFont(8.5, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                    }
                    .transition(.opacity)
                } else {
                    HarborShimmerBlock(cornerRadius: 8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 76)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: points.last != nil)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 1)

            HStack {
                Text("高占用应用")
                    .harborFont(10.5, weight: .semibold)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("物理驻留")
                    .harborFont(9, weight: .medium)
                    .foregroundStyle(.secondary)
            }

            if apps.isEmpty {
                if !measuredApps {
                    VStack(spacing: 7) {
                        ForEach(0..<4, id: \.self) { idx in
                            HStack(spacing: 7) {
                                HarborShimmerBlock(cornerRadius: 4)
                                    .frame(width: 16, height: 16)
                                HarborShimmerBlock(cornerRadius: 4)
                                    .frame(width: idx == 0 ? 78 : idx == 1 ? 62 : 90, height: 10)
                                Spacer(minLength: 4)
                                HarborShimmerBlock(cornerRadius: 2)
                                    .frame(width: 48, height: 4)
                                HarborShimmerBlock(cornerRadius: 4)
                                    .frame(width: 42, height: 10)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .transition(.opacity)
                } else {
                    HStack(spacing: 8) {
                        HarborAnimatedSignalBadge(glyph: .hardDrive, tint: palette.secondary, size: 24, isSearching: false)
                        Text("暂无应用内存读数")
                            .harborFont(10, weight: .medium)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .transition(.opacity)
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(Array(entries.prefix(8).enumerated()), id: \.element.id) { idx, entry in
                            appRow(entry, index: idx)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxHeight: .infinity)
                .transition(.opacity.combined(with: .offset(y: 4)))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .harborLiquidGlassCard(radius: 15)
        .accessibilityIdentifier("menu-memory-trend")
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: points.last != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: apps.isEmpty)
        .onAppear {
            monitor.start()
            if !entries.isEmpty {
                barsRevealed = false
                withAnimation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.84)) {
                    barsRevealed = true
                }
            }
        }
        .onDisappear { monitor.stop() }
        .task {
            while !Task.isCancelled {
                let data = await readApps()
                guard !Task.isCancelled else { return }
                if let rows = try? JSONDecoder().decode([AppUsage].self, from: data), rows != apps {
                    let mapped = rows.map { row in
                        let bundle = Bundle(path: row.path)
                        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                            ?? URL(fileURLWithPath: row.path).deletingPathExtension().lastPathComponent
                        return AppEntry(path: row.path, name: name, bytes: row.bytes,
                                        icon: AppIconCache.icon(for: row.path))
                    }
                    let firstLoad = entries.isEmpty
                    withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                        apps = rows
                        entries = mapped
                        measuredApps = true
                    }
                    if firstLoad {
                        barsRevealed = false
                        withAnimation(reduceMotion ? nil : .spring(response: 0.50, dampingFraction: 0.84).delay(0.05)) {
                            barsRevealed = true
                        }
                    }
                } else if !measuredApps {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        measuredApps = true
                    }
                }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { break }
            }
        }
    }

    private func appRow(_ app: AppEntry, index: Int) -> some View {
        let capacity = max(1, entries.first?.bytes ?? 1)
        let ratio = min(1, Double(app.bytes) / Double(capacity))
        let barWidth = 48 * (reduceMotion || barsRevealed ? ratio : 0)
        return HStack(spacing: 6) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(verbatim: app.name)
                .harborFont(10.5, weight: .medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Capsule()
                .fill(palette.trackFill)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: barWidth)
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.84).delay(Double(index) * 0.025),
                            value: barsRevealed
                        )
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.30), value: ratio)
                }
                .frame(width: 48, height: 3.5)
                .accessibilityHidden(true)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: app.bytes), countStyle: .memory))
                .harborFont(10, weight: .semibold, design: .rounded)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(minWidth: 48, alignment: .trailing)
        }
        .opacity(reduceMotion || barsRevealed ? 1 : 0.15)
        .offset(y: reduceMotion || barsRevealed ? 0 : 4)
        .animation(
            reduceMotion ? nil : .easeOut(duration: 0.26).delay(Double(index) * 0.02),
            value: barsRevealed
        )
        .accessibilityElement(children: .combine)
    }

    private func chart(_ current: MenuMemorySnapshot) -> some View {
        HarborWaveChart(points: points.map { HarborWavePoint(date: $0.date, value: $0.used) },
                        domain: memoryDomain(current), tint: Color.primary,
                        lineWidth: 1.6, showsPeak: true, animates: chartHovered, animatesEntrance: animateEntrance)
    }

    private func memoryDomain(_ current: MenuMemorySnapshot) -> ClosedRange<Double> {
        let values = points.map(\.used)
        guard let low = values.min(), let high = values.max() else { return 0...max(1, current.total) }
        let floor = 0.2 * 1_073_741_824
        let span = max(floor, high - low)
        let lower = max(0, min(low - span * 0.22, high - span * 0.9))
        let upper = min(current.total, max(high + span * 0.22, lower + span))
        return lower...max(upper, lower + 1)
    }

    private func format(_ bytes: Double) -> String {
        (bytes / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))
    }
}

// MARK: - 额度页 Agent 目录（设置页可增删，额度页按数量自适应排版）

struct AgentQuotaDescriptor: Identifiable, Hashable {
    enum Category: String, CaseIterable, Identifiable {
        case subscription, cli, ide, api
        var id: String { rawValue }
        var title: String {
            switch self {
            case .subscription: "订阅套餐"
            case .cli: "终端 CLI"
            case .ide: "AI IDE"
            case .api: "API 平台"
            }
        }
    }

    let id: String
    let name: String
    let short: String
    let category: Category
}

extension Notification.Name {
    static let openAgentQuotaAddSheet = Notification.Name("OpenAgentQuotaAddSheet")
}

enum AgentQuotaCatalog {
    static let all: [AgentQuotaDescriptor] = [
        .init(id: "codex", name: "Codex", short: "Codex", category: .subscription),
        .init(id: "claude", name: "Claude Code", short: "Claude", category: .subscription),
        .init(id: "antigravity", name: "Antigravity", short: "AGY", category: .subscription),
        .init(id: "gemini", name: "Gemini", short: "Gemini", category: .subscription),
        .init(id: "grok", name: "Grok", short: "Grok", category: .subscription),
        .init(id: "perplexity", name: "Perplexity", short: "PPLX", category: .subscription),
        .init(id: "poe", name: "Poe", short: "Poe", category: .subscription),
        .init(id: "deepseek", name: "DeepSeek", short: "DS", category: .api),
        .init(id: "openrouter", name: "OpenRouter", short: "OR", category: .api),
        .init(id: "openai-api", name: "OpenAI API", short: "OAI", category: .api),
        .init(id: "anthropic-api", name: "Anthropic API", short: "ANT", category: .api),
        .init(id: "siliconflow", name: "硅基流动", short: "SF", category: .api),
        .init(id: "volcengine", name: "火山方舟", short: "ARK", category: .api),
        .init(id: "qwen-cloud", name: "通义千问", short: "Qwen", category: .api),
        .init(id: "kimi", name: "Kimi", short: "Kimi", category: .api),
        .init(id: "glm", name: "GLM", short: "GLM", category: .api),
        .init(id: "seed", name: "Seed", short: "Seed", category: .api),
        .init(id: "minimax", name: "MiniMax", short: "MiniMax", category: .api),
        .init(id: "mistral", name: "Mistral", short: "MST", category: .api),
        .init(id: "groq", name: "Groq", short: "Groq", category: .api),
        .init(id: "xai", name: "xAI API", short: "xAI", category: .api),
        .init(id: "together", name: "Together AI", short: "TG", category: .api),
        .init(id: "cursor", name: "Cursor", short: "CUR", category: .ide),
        .init(id: "copilot", name: "GitHub Copilot", short: "CPL", category: .ide),
        .init(id: "windsurf", name: "Windsurf", short: "WSF", category: .ide),
        .init(id: "trae", name: "Trae", short: "Trae", category: .ide),
        .init(id: "kiro", name: "Kiro", short: "Kiro", category: .ide),
        .init(id: "augment", name: "Augment Code", short: "AUG", category: .ide),
        .init(id: "zed", name: "Zed AI", short: "Zed", category: .ide),
        .init(id: "cline", name: "Cline", short: "Cline", category: .cli),
        .init(id: "opencode", name: "OpenCode", short: "OC", category: .cli),
        .init(id: "aider", name: "Aider", short: "Aider", category: .cli),
        .init(id: "roo", name: "Roo Code", short: "Roo", category: .cli),
        .init(id: "amp", name: "Amp", short: "Amp", category: .cli)
    ]

    static func canonicalID(for id: String) -> String {
        switch id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "openai", "gpt": return "codex"
        case "doubao", "doubao-desktop": return "seed"
        default: return id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    static func descriptor(for id: String) -> AgentQuotaDescriptor? {
        let cid = canonicalID(for: id)
        return all.first { $0.id == cid }
    }

    static func categoryTitle(for id: String) -> String {
        descriptor(for: id)?.category.title ?? "API 平台"
    }

    static func displayName(for id: String) -> String {
        descriptor(for: id)?.name ?? id.replacingOccurrences(of: "-", with: " ").capitalized
    }
}

enum AgentQuotaPreferences {
    static let key = "harborAgentQuotaEnabledAgents"
    static let minimumCount = 3
    static let defaultIDs = ["codex", "antigravity", "claude", "deepseek"]
    @MainActor static var pendingOpenAddSheet = false

    static var raw: String {
        UserDefaults.standard.string(forKey: key) ?? defaultIDs.joined(separator: ",")
    }

    static var ids: [String] {
        enabledIDs(from: raw)
    }

    static func enabledIDs(from raw: String) -> [String] {
        var seen = Set<String>()
        let list = raw
            .split(separator: ",")
            .map { AgentQuotaCatalog.canonicalID(for: String($0)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return list.isEmpty ? defaultIDs : list
    }

    static func setIDs(_ ids: [String]) {
        var seen = Set<String>()
        let unique = ids.map { AgentQuotaCatalog.canonicalID(for: $0) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        UserDefaults.standard.set(unique.joined(separator: ","), forKey: key)
    }

    static func isEnabled(_ id: String) -> Bool { ids.contains(id) }

    static func toggle(_ id: String, enabled: Bool) {
        var list = ids
        if enabled {
            if !list.contains(id) { list.append(id) }
        } else {
            list.removeAll { $0 == id }
        }
        setIDs(list)
    }
}

// MARK: - 额度页下钻：成本估算 / Token 活动详细页

enum QuotaDetailKind: String, Identifiable {
    case cost, tokens
    var id: String { rawValue }
    var title: String { self == .cost ? "成本估算" : "Token 活动" }
}

private enum QuotaDetailFormat {
    static func money(_ value: Double) -> String {
        if value >= 1000 { return String(format: "$%.1fk", value / 1000) }
        if value >= 100 { return String(format: "$%.0f", value) }
        return String(format: "$%.2f", value)
    }

    static func tokens(_ value: Double) -> String {
        let v = max(0, value)
        if v >= 1_000_000_000 { return String(format: "%.2fB", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.1fM", v / 1_000_000) }
        if v >= 1_000 { return String(format: "%.1fk", v / 1_000) }
        return String(format: "%.0f", v)
    }

    static let dayKey: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

/// 全量 Agent 的每日成本：堆叠柱 + 分账明细。
struct QuotaCostAnalyticsView: View {
    let providers: [AgentProviderUsage]
    var focusedProviderID: String? = nil
    let palette: HarborPalette
    let scheme: ColorScheme
    var onClose: () -> Void

    @State private var days = 30
    @State private var onlyFocused = false
    @State private var hoveredBucketID: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var scopedProviders: [AgentProviderUsage] {
        if onlyFocused, let focused = focusedProviderID, !focused.isEmpty {
            let filtered = providers.filter { AgentProviderUsage.matchesProviderID($0.id, query: focused) }
            if !filtered.isEmpty { return filtered }
        }
        return providers
    }

    private struct DayBucket: Identifiable {
        let id: String
        let date: Date
        let perProvider: [String: Double]
        var total: Double { perProvider.values.reduce(0, +) }
    }

    private struct BucketInput: Equatable {
        let providers: [AgentProviderUsage]
        let days: Int
    }
    @State private var bucketCache = QuotaDayCache<BucketInput, [DayBucket]>()

    private var buckets: [DayBucket] {
        let input = BucketInput(providers: scopedProviders, days: days)
        return bucketCache.resolve(input) { cal, today in
            makeBuckets(input, cal: cal, today: today)
        }
    }

    private func makeBuckets(_ input: BucketInput, cal: Calendar, today: Date) -> [DayBucket] {
        var map: [String: [String: Double]] = [:]
        for provider in input.providers {
            for point in provider.dailyActivity ?? [] {
                guard let cost = point.costUSD, cost > 0 else { continue }
                map[point.dayKey, default: [:]][provider.id, default: 0] += cost
            }
        }
        QuotaDetailFormat.dayKey.timeZone = cal.timeZone
        return (0..<input.days).reversed().compactMap { offset -> DayBucket? in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = QuotaDetailFormat.dayKey.string(from: date)
            return DayBucket(id: key, date: date, perProvider: map[key] ?? [:])
        }
    }

    private var providerIDs: [String] {
        var seen: [String] = []
        for provider in providers where !seen.contains(provider.id) { seen.append(provider.id) }
        return seen
    }

    private var grandTotal: Double { buckets.reduce(0) { $0 + $1.total } }

    private var perProviderTotals: [(id: String, total: Double)] {
        providerIDs.map { id in
            (id, buckets.reduce(0) { $0 + ($1.perProvider[id] ?? 0) })
        }
        .filter { $0.total > 0 }
        .sorted { $0.total > $1.total }
    }

    private var dailyAverage: Double {
        let active = buckets.filter { $0.total > 0 }.count
        guard active > 0 else { return 0 }
        return grandTotal / Double(active)
    }

    private func tint(for id: String, rank: Int) -> Color {
        let inks: [Color] = [
            palette.primary.opacity(0.92),
            palette.primary.opacity(0.62),
            palette.primary.opacity(0.42),
            palette.primary.opacity(0.28),
            palette.primary.opacity(0.18)
        ]
        return inks[min(rank, inks.count - 1)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            detailHeader

            HStack(spacing: 4) {
                ForEach([7, 30, 90], id: \.self) { value in
                    let selected = days == value
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84)) {
                            days = value
                            hoveredBucketID = nil
                        }
                    } label: {
                        Text("\(value) 天")
                            .harborFont(10, weight: selected ? .semibold : .medium)
                            .foregroundStyle(selected ? palette.primary : palette.secondary)
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .background(
                                Capsule().fill(selected ? palette.activeFill : palette.subtleFill)
                            )
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: selected ? 0.8 : 0))
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(QuotaDetailFormat.money(grandTotal))
                        .harborFont(24, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("近 \(days) 天累计")
                        .harborFont(10, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                    Spacer(minLength: 4)
                    Text("日均 \(QuotaDetailFormat.money(dailyAverage))")
                        .harborFont(10.5, weight: .semibold, design: .rounded)
                        .foregroundStyle(palette.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                Text("按月折算约 \(QuotaDetailFormat.money(dailyAverage * 30))")
                    .harborFont(9.5)
                    .foregroundStyle(palette.tertiary)
                    .contentTransition(.numericText())
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .harborLiquidGlassCard(radius: 14, emphasized: true)
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84), value: days)
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84), value: onlyFocused)

            stackedBars

            if perProviderTotals.isEmpty {
                Text("还没有成本数据。等 Agent 产生用量或配置 API 余额后，这里会按 Agent 自动分账。")
                    .harborFont(10.5)
                    .foregroundStyle(palette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    Text("按 Agent 分账")
                        .harborFont(11, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    ForEach(Array(perProviderTotals.enumerated()), id: \.offset) { rank, item in
                        let share = grandTotal > 0 ? item.total / grandTotal : 0
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Circle().fill(tint(for: item.id, rank: rank)).frame(width: 5.5, height: 5.5)
                                Text(AgentQuotaCatalog.displayName(for: item.id))
                                    .harborFont(10.5, weight: .medium)
                                    .foregroundStyle(palette.primary)
                                Spacer(minLength: 4)
                                Text("\(Int((share * 100).rounded()))%")
                                    .harborFont(9.5, weight: .medium, design: .rounded)
                                    .foregroundStyle(palette.tertiary)
                                    .monospacedDigit()
                                Text(QuotaDetailFormat.money(item.total))
                                    .harborFont(10.5, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(palette.subtleFill)
                                    Capsule().fill(tint(for: item.id, rank: rank))
                                        .frame(width: max(3, geo.size.width * share))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .harborLiquidGlassCard(radius: 14)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }

    private var detailHeader: some View {
        HStack(spacing: 7) {
            Button(action: onClose) {
                HStack(spacing: 3) {
                    HarborIcon(systemName: "chevron.left").harborFont(9, weight: .bold)
                    Text("额度")
                        .harborFont(10, weight: .medium)
                }
                .foregroundStyle(palette.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(palette.subtleFill, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
            }
            .buttonStyle(HarborJellyButtonStyle())
            Spacer(minLength: 4)
            Text("成本估算")
                .harborFont(13, weight: .bold)
                .foregroundStyle(palette.primary)
            Spacer(minLength: 4)
            Color.clear.frame(width: 44, height: 1)
        }
    }

    private var stackedBars: some View {
        let maxValue = max(0.0001, buckets.map(\.total).max() ?? 0)
        let order = perProviderTotals.map(\.id)
        let activeBucket = hoveredBucketID.flatMap { id in buckets.first { $0.id == id } }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let activeBucket {
                    Text(String(activeBucket.id.suffix(5)))
                        .harborFont(9.5, weight: .semibold, design: .rounded)
                        .foregroundStyle(palette.secondary)
                        .monospacedDigit()
                    Text(QuotaDetailFormat.money(activeBucket.total))
                        .harborFont(10.5, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                } else {
                    Text("每日堆叠成本（悬停查看单日）")
                        .harborFont(9, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                }
                Spacer()
                if let focused = focusedProviderID, !focused.isEmpty, providers.count > 1 {
                    Button {
                        harborAnimate(HarborMotion.micro) { onlyFocused.toggle() }
                    } label: {
                        Text(onlyFocused ? AgentQuotaAccountStore.shared.displayName(for: focused) : "全部 Agent")
                            .harborFont(8.5, weight: .semibold)
                            .foregroundStyle(palette.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                }
            }
            HStack(alignment: .bottom, spacing: 1.6) {
                ForEach(buckets) { bucket in
                    let isHovered = hoveredBucketID == bucket.id
                    GeometryReader { geo in
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            VStack(spacing: 0.6) {
                                ForEach(Array(order.enumerated()), id: \.offset) { rank, id in
                                    let value = bucket.perProvider[id] ?? 0
                                    if value > 0 {
                                        RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                                            .fill(tint(for: id, rank: rank))
                                            .opacity(hoveredBucketID == nil || isHovered ? 1 : 0.42)
                                            .frame(height: max(1, geo.size.height * value / maxValue * 0.92))
                                    }
                                }
                            }
                        }
                    }
                    .frame(height: 78)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        hoveredBucketID = inside ? bucket.id : (hoveredBucketID == bucket.id ? nil : hoveredBucketID)
                    }
                }
            }
            HStack {
                Text(buckets.first.map { QuotaDetailFormat.dayKey.string(from: $0.date).suffix(5) }.map(String.init) ?? "")
                    .harborFont(8.5)
                    .foregroundStyle(palette.tertiary)
                Spacer()
                Text("今天")
                    .harborFont(8.5)
                    .foregroundStyle(palette.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .harborLiquidGlassCard(radius: 14)
    }
}

/// 全量 Agent 的 Token 活动：12 个月热力图 + 连续活跃 + 排行。
struct QuotaTokenAnalyticsView: View {
    let providers: [AgentProviderUsage]
    var focusedProviderID: String? = nil
    let palette: HarborPalette
    let scheme: ColorScheme
    var onClose: () -> Void

    @State private var onlyFocused = false

    private static let weeks = 53
    private static let rows = 7

    private var scopedProviders: [AgentProviderUsage] {
        if onlyFocused, let focused = focusedProviderID, !focused.isEmpty {
            let filtered = providers.filter { AgentProviderUsage.matchesProviderID($0.id, query: focused) }
            if !filtered.isEmpty { return filtered }
        }
        return providers
    }

    private var tokenMap: [String: Double] {
        var map: [String: Double] = [:]
        for provider in scopedProviders {
            for point in provider.dailyActivity ?? [] where point.tokens > 0 {
                map[point.dayKey, default: 0] += Double(point.tokens)
            }
        }
        return map
    }

    private var isDark: Bool { scheme == .dark }

    private var totals: (all: Double, activeDays: Int, streak: Int, peak: (String, Double)?) {
        let map = tokenMap
        let all = map.values.reduce(0, +)
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        let today = cal.startOfDay(for: Date())
        var streak = 0
        for offset in 0..<400 {
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { break }
            let key = QuotaDetailFormat.dayKey.string(from: date)
            if (map[key] ?? 0) > 0 { streak += 1 }
            else if offset > 0 { break }
        }
        let peak = map.max { $0.value < $1.value }.map { ($0.key, $0.value) }
        return (all, map.count, streak, peak)
    }

    private var providerRanking: [(id: String, tokens: Double)] {
        providers.compactMap { provider in
            let total = (provider.dailyActivity ?? []).reduce(0.0) { $0 + Double($1.tokens) }
            let fallback = provider.tokensAllTime.map(Double.init) ?? 0
            let value = total > 0 ? total : fallback
            return value > 0 ? (provider.id, value) : nil
        }
        .sorted { $0.tokens > $1.tokens }
    }

    var body: some View {
        let stats = totals
        let ranking = providerRanking
        let rankingTotal = ranking.reduce(0) { $0 + $1.tokens }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Button(action: onClose) {
                    HStack(spacing: 3) {
                        HarborIcon(systemName: "chevron.left").harborFont(9, weight: .bold)
                        Text("额度")
                            .harborFont(10, weight: .medium)
                    }
                    .foregroundStyle(palette.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(palette.subtleFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.7))
                }
                .buttonStyle(HarborJellyButtonStyle())
                Spacer(minLength: 4)
                Text("Token 活动")
                    .harborFont(13, weight: .bold)
                    .foregroundStyle(palette.primary)
                Spacer(minLength: 4)
                if let focused = focusedProviderID, !focused.isEmpty, providers.count > 1 {
                    Button {
                        harborAnimate(HarborMotion.micro) { onlyFocused.toggle() }
                    } label: {
                        Text(onlyFocused ? AgentQuotaAccountStore.shared.displayName(for: focused) : "全部")
                            .harborFont(9, weight: .semibold)
                            .foregroundStyle(palette.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(palette.subtleFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.6))
                    }
                    .buttonStyle(HarborJellyButtonStyle())
                } else {
                    Color.clear.frame(width: 44, height: 1)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(QuotaDetailFormat.tokens(stats.all))
                        .harborFont(24, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .monospacedDigit()
                    Text("累计 Tokens")
                        .harborFont(10, weight: .medium)
                        .foregroundStyle(palette.tertiary)
                    Spacer(minLength: 4)
                    if stats.activeDays > 0 {
                        Text("\(stats.activeDays) 天有记录")
                            .harborFont(9.5, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                    }
                }
                HStack(spacing: 10) {
                    statPill(title: "连续活跃", value: stats.streak > 0 ? "\(stats.streak) 天" : "—")
                    statPill(title: "单日峰值", value: stats.peak.map { QuotaDetailFormat.tokens($0.1) } ?? "—")
                    if let peak = stats.peak {
                        statPill(title: "峰值日期", value: String(peak.0.suffix(5)))
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .harborLiquidGlassCard(radius: 14, emphasized: true)

            heatmap

            if !ranking.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("按 Agent 排行")
                        .harborFont(11, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    ForEach(Array(ranking.enumerated()), id: \.offset) { rank, item in
                        let share = rankingTotal > 0 ? item.tokens / rankingTotal : 0
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text("\(rank + 1)")
                                    .harborFont(9, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.tertiary)
                                    .frame(width: 9)
                                Text(AgentQuotaCatalog.displayName(for: item.id))
                                    .harborFont(10.5, weight: .medium)
                                    .foregroundStyle(palette.primary)
                                Spacer(minLength: 4)
                                Text(QuotaDetailFormat.tokens(item.tokens))
                                    .harborFont(10.5, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(palette.subtleFill)
                                    Capsule().fill(palette.primary.opacity(rank == 0 ? 0.9 : 0.5))
                                        .frame(width: max(3, geo.size.width * share))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .harborLiquidGlassCard(radius: 14)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }

    private func statPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .harborFont(8.5)
                .foregroundStyle(palette.tertiary)
            Text(value)
                .harborFont(11, weight: .semibold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var heatmap: some View {
        let grid = buildGrid()
        let ink = isDark ? Color.white : Color(red: 0.08, green: 0.14, blue: 0.22)
        return VStack(alignment: .leading, spacing: 4) {
            Text("近 12 个月")
                .harborFont(10.5, weight: .medium)
                .foregroundStyle(palette.secondary)
            Canvas { context, size in
                let cols = CGFloat(Self.weeks)
                let rCount = CGFloat(Self.rows)
                let gap: CGFloat = 1.8
                let side = min((size.width - gap * (cols - 1)) / cols, (size.height - gap * (rCount - 1)) / rCount)
                let xStep = (size.width - side) / max(1, cols - 1)
                let yStep = (size.height - side) / max(1, rCount - 1)
                for col in 0..<Self.weeks {
                    for row in 0..<Self.rows {
                        let level = grid[col][row]
                        let alpha: Double = switch level {
                        case -1: 0.022
                        case 0: isDark ? 0.066 : 0.062
                        case 1: isDark ? 0.20 : 0.22
                        case 2: isDark ? 0.38 : 0.42
                        case 3: isDark ? 0.64 : 0.66
                        default: isDark ? 0.94 : 0.90
                        }
                        let rect = CGRect(x: CGFloat(col) * xStep, y: CGFloat(row) * yStep, width: side, height: side)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1.6), with: .color(ink.opacity(alpha)))
                    }
                }
            }
            .frame(height: 62)
            HStack {
                // 直接标真实月份，避免「9 月」被读成今年 9 月；年份不同的月份带两位年份。
                let axis = heatmapAxisLabels
                ForEach(Array(axis.enumerated()), id: \.offset) { index, label in
                    Text(label)
                        .harborFont(8)
                        .foregroundStyle(palette.tertiary)
                        .lineLimit(1)
                    if index != axis.count - 1 { Spacer() }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .harborLiquidGlassCard(radius: 14)
        .accessibilityHidden(true)
    }

    /// 热力图底部坐标：按 12 个月前的真实月份生成，跨年时补上两位年份。
    private var heatmapAxisLabels: [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        let today = Date()
        let currentYear = cal.component(.year, from: today)
        return [12, 9, 6, 3, 0].map { offset in
            let date = cal.date(byAdding: .month, value: -offset, to: today) ?? today
            let month = cal.component(.month, from: date)
            let year = cal.component(.year, from: date)
            if year != currentYear {
                return "\(String(format: "%02d", year % 100))/\(month)"
            }
            return offset == 0 ? "本月" : "\(month) 月"
        }
    }

    private func buildGrid() -> [[Int]] {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        let today = cal.startOfDay(for: Date())
        let weekdayIndex = (cal.component(.weekday, from: today) + 5) % 7
        let currentWeekStart = cal.date(byAdding: .day, value: -weekdayIndex, to: today) ?? today
        let gridStart = cal.date(byAdding: .day, value: -(Self.weeks - 1) * 7, to: currentWeekStart) ?? today
        let map = tokenMap

        var raw = Array(repeating: Array(repeating: 0.0, count: Self.rows), count: Self.weeks)
        for col in 0..<Self.weeks {
            for row in 0..<Self.rows {
                guard let date = cal.date(byAdding: .day, value: col * 7 + row, to: gridStart) else { continue }
                if date > today {
                    raw[col][row] = -1
                } else {
                    raw[col][row] = map[QuotaDetailFormat.dayKey.string(from: date)] ?? 0
                }
            }
        }
        let positives = raw.flatMap { $0 }.filter { $0 > 0 }.sorted()
        func quantile(_ q: Double) -> Double {
            guard !positives.isEmpty else { return 1 }
            let idx = min(positives.count - 1, max(0, Int(Double(positives.count - 1) * q)))
            return positives[idx]
        }
        let p25 = quantile(0.25), p50 = quantile(0.5), p80 = quantile(0.8)
        return raw.map { column in
            column.map { value in
                if value < 0 { return -1 }
                if value == 0 { return 0 }
                if value <= p25 { return 1 }
                if value <= p50 { return 2 }
                if value <= p80 { return 3 }
                return 4
            }
        }
    }
}

// MARK: - Large Agent HUD Analytics Window (Expanded Detail View)

@MainActor
@Observable
private final class QuotaHUDWindowState {
    var initialFocusedID: String? = nil
    var initialFocus: QuotaDetailKind = .tokens
    var presentationToken: Int = 0
}

@MainActor
private final class QuotaAnalyticsHUDWindowController: NSObject, NSWindowDelegate {
    static let shared = QuotaAnalyticsHUDWindowController()

    private let hudState = QuotaHUDWindowState()
    private var window: NSWindow?
    private var hostingController: NSHostingController<QuotaAgentHUDWindowView>?
    private var isDismissing: Bool = false
    private var appearanceObserver: AnyCancellable?
    private var screenObserver: NSObjectProtocol?

    private func applyAppearance(to win: NSWindow) {
        switch Defaults[.appAppearance] {
        case .dark: win.appearance = NSAppearance(named: .darkAqua)
        case .light: win.appearance = NSAppearance(named: .aqua)
        case .system: win.appearance = nil
        }
    }

    private func bindAppearanceObserver() {
        appearanceObserver?.cancel()
        appearanceObserver = Defaults.publisher(.appAppearance)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let win = self.window else { return }
                self.applyAppearance(to: win)
            }
    }

    private func preferredFrame() -> NSRect? {
        let screen = NSScreen.screen(containing: NSEvent.mouseLocation) ?? NSScreen.primaryDisplay
        guard let screen else { return nil }
        var visible = screen.visibleFrame
        let reportedMenuBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let unreservedMenuBar = max(0, screen.effectiveMenuBarHeight - reportedMenuBar)
        visible.size.height = max(240, visible.size.height - unreservedMenuBar)
        let finalW: CGFloat = min(980, max(780, visible.width - 64))
        let finalH: CGFloat = min(710, max(540, visible.height - 64))
        let finalX = visible.midX - finalW * 0.5
        let finalY = visible.midY - finalH * 0.5
        return NSRect(x: finalX, y: finalY, width: finalW, height: finalH)
    }

    private func keepWindowOnConnectedScreen() {
        guard let win = window, win.isVisible else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let current = win.frame
        let best = screens.max { lhs, rhs in
            let li = lhs.visibleFrame.intersection(current)
            let ri = rhs.visibleFrame.intersection(current)
            return li.width * li.height < ri.width * ri.height
        }
        let target: NSScreen
        if let best, best.visibleFrame.intersection(current).width >= 160,
           best.visibleFrame.intersection(current).height >= 120 {
            target = best
        } else {
            target = NSScreen.primaryDisplay ?? screens[0]
        }
        var safe = target.visibleFrame
        let reportedMenuBar = max(0, target.frame.maxY - target.visibleFrame.maxY)
        let unreservedMenuBar = max(0, target.effectiveMenuBarHeight - reportedMenuBar)
        safe.size.height = max(240, safe.size.height - unreservedMenuBar)
        let margin: CGFloat = 20
        let width = min(current.width, max(win.minSize.width, safe.width - margin * 2))
        let height = min(current.height, max(win.minSize.height, safe.height - margin * 2))
        let x = min(max(current.minX, safe.minX + margin), max(safe.minX + margin, safe.maxX - width - margin))
        let y = min(max(current.minY, safe.minY + margin), max(safe.minY + margin, safe.maxY - height - margin))
        let clamped = NSRect(x: round(x), y: round(y), width: round(width), height: round(height))
        if clamped != current {
            win.setFrame(clamped, display: true)
        }
    }

    private func ensureWindowBuilt() -> NSWindow {
        if let existing = window {
            return existing
        }
        let rootView = QuotaAgentHUDWindowView(
            hudState: hudState
        ) { [weak self] in
            self?.dismiss()
        }
        let host = NSHostingController(rootView: rootView)
        let initialFrame = preferredFrame() ?? NSRect(x: 0, y: 0, width: 960, height: 700)
        let win = NSWindow(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Agent 用量详情"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.isOpaque = false
        win.hasShadow = true
        win.minSize = NSSize(width: 780, height: 540)
        win.backgroundColor = .clear
        applyAppearance(to: win)
        win.contentViewController = host
        win.delegate = self
        if preferredFrame() == nil {
            win.center()
        } else {
            win.setFrame(initialFrame, display: false)
        }
        self.window = win
        self.hostingController = host
        bindAppearanceObserver()
        if let existing = screenObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.keepWindowOnConnectedScreen()
            }
        }
        return win
    }

    /// 鼠标悬停在成本/Token 卡片上时提前在离屏预建液态玻璃窗口与图表快照，实现点击即刻 0ms 零卡顿展开。
    func prewarmIfNeeded(focusedProviderID: String?) {
        guard window == nil else { return }
        hudState.initialFocusedID = focusedProviderID
        let win = ensureWindowBuilt()
        win.alphaValue = 0
        win.layoutIfNeeded()
    }

    private func animateOpen(window win: NSWindow, token: Int) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 严禁对包含 macOS 26 .glassEffect() 的窗口做 NSWindow.setFrame 动画；
        // 改用纯 GPU 合成的 alphaValue + CALayer 中心微缩放弹簧（0 次 SwiftUI body 重算，锁定 120fps）。
        let layer = hostingController?.view.layer
        layer?.removeAnimation(forKey: "harborQuotaHUDTransform")
        let targetFrameSize = hostingController?.view.bounds.size ?? win.frame.size
        let center = CGPoint(x: targetFrameSize.width * 0.5, y: targetFrameSize.height * 0.5)
        func scaled(_ s: CGFloat) -> CATransform3D {
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, center.x, center.y, 0)
            t = CATransform3DScale(t, s, s, 1)
            t = CATransform3DTranslate(t, -center.x, -center.y, 0)
            return t
        }

        win.alphaValue = reduceMotion ? 1.0 : 0.0
        win.layoutIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        guard !reduceMotion else { return }
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = scaled(0.968)
            CATransaction.commit()
        }
        DispatchQueue.main.async { [weak self, weak win] in
            guard let self, let win, self.hudState.presentationToken == token, !self.isDismissing else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 1.0, 0.32, 1.0)
                win.animator().alphaValue = 1.0
            }
            if let layer = self.hostingController?.view.layer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.transform = CATransform3DIdentity
                CATransaction.commit()
                let spring = CASpringAnimation(keyPath: "transform")
                spring.fromValue = NSValue(caTransform3D: scaled(0.968))
                spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                spring.mass = 1.0
                spring.stiffness = 320
                spring.damping = 28
                spring.duration = spring.settlingDuration
                layer.add(spring, forKey: "harborQuotaHUDTransform")
            }
        }
    }

    func present(
        focusedProviderID: String?,
        initialFocus: QuotaDetailKind,
        scheme: ColorScheme
    ) {
        _ = scheme
        isDismissing = false
        hudState.initialFocusedID = focusedProviderID
        hudState.initialFocus = initialFocus
        hudState.presentationToken += 1
        let token = hudState.presentationToken

        let win = ensureWindowBuilt()
        applyAppearance(to: win)
        bindAppearanceObserver()
        if !win.isVisible, let frame = preferredFrame() {
            win.setFrame(frame, display: false)
        }
        if win.isVisible && win.alphaValue > 0.95 {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        } else {
            animateOpen(window: win, token: token)
        }
    }

    func dismiss() {
        guard let win = window, !isDismissing else { return }
        isDismissing = true
        let dismissToken = hudState.presentationToken
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            win.orderOut(nil)
            win.alphaValue = 1
            isDismissing = false
            return
        }
        if let layer = hostingController?.view.layer {
            let size = hostingController?.view.bounds.size ?? win.frame.size
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, center.x, center.y, 0)
            t = CATransform3DScale(t, 0.976, 0.976, 1)
            t = CATransform3DTranslate(t, -center.x, -center.y, 0)
            let fromT = layer.presentation()?.transform ?? layer.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = t
            CATransaction.commit()
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: fromT)
            anim.toValue = NSValue(caTransform3D: t)
            anim.duration = 0.18
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.64, 1.0)
            layer.add(anim, forKey: "harborQuotaHUDTransform")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.17
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.64, 1.0)
            win.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.hudState.presentationToken == dismissToken, self.window === win else { return }
                if let layer = self.hostingController?.view.layer {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.removeAnimation(forKey: "harborQuotaHUDTransform")
                    layer.transform = CATransform3DIdentity
                    CATransaction.commit()
                }
                win.orderOut(nil)
                win.alphaValue = 1
                self.isDismissing = false
            }
        })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isDismissing else { return false }
        dismiss()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        appearanceObserver?.cancel()
        appearanceObserver = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        window = nil
        hostingController = nil
        isDismissing = false
    }
}

private enum QuotaHUDRange: Int, CaseIterable, Identifiable {
    case today = 1
    case week = 7
    case month = 30
    case quarter = 90
    case year = 365

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .today: "今天"
        case .week: "7 天"
        case .month: "30 天"
        case .quarter: "90 天"
        case .year: "一年"
        }
    }
}

/// 将 NSScrollView 滚动条强制设为 iOS 风格悬浮自动隐藏细条（.overlay），消除传统桌面常驻粗滚动条槽
private struct HarborIOSOverlayScrollConfigurator: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { applyOverlayStyle(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { applyOverlayStyle(from: nsView) }
    }

    private func applyOverlayStyle(from view: NSView) {
        var cursor: NSView? = view.superview
        while let current = cursor {
            if let scroll = current as? NSScrollView {
                scroll.scrollerStyle = .overlay
                scroll.autohidesScrollers = true
                scroll.hasVerticalScroller = true
                scroll.hasHorizontalScroller = false
                scroll.drawsBackground = false
                scroll.scrollerKnobStyle = isDark ? .light : .dark
                scroll.verticalScroller?.scrollerStyle = .overlay
                scroll.verticalScroller?.controlSize = .small
                break
            }
            cursor = current.superview
        }
    }
}

/// 详细额度页专用克制磨砂玻璃底板：
/// 固定采用原生 macOS 26 .regular 磨砂玻璃与烟熏/柔瓷滤层，不随全局通透度滑块变动，
/// 确保图表、数字与热力图始终冷静清晰。
private struct QuotaHUDLiquidGlassBackdrop: View {
    let isDark: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack {
            if reduceTransparency {
                shape.fill(isDark ? Color(red: 0.065, green: 0.072, blue: 0.088) : Color(red: 0.94, green: 0.95, blue: 0.97))
            } else {
                if #available(macOS 26.0, *) {
                    if isDark {
                        Color.clear
                            .glassEffect(
                                .regular.tint(Color(red: 0.04, green: 0.048, blue: 0.065).opacity(0.28)),
                                in: shape
                            )
                    } else {
                        Color.clear
                            .glassEffect(
                                .regular.tint(Color.white.opacity(0.38)),
                                in: shape
                            )
                    }
                } else {
                    HarborVisualEffectBackdrop(material: isDark ? .hudWindow : .popover)
                        .clipShape(shape)
                }

                // 夜间模式保留暗色烟熏，日间模式采用柔瓷磨砂浅底隔绝后方窗口文字穿帮
                shape.fill(
                    LinearGradient(
                        stops: isDark
                            ? [
                                .init(color: Color(red: 0.042, green: 0.050, blue: 0.066).opacity(0.58), location: 0.0),
                                .init(color: Color(red: 0.052, green: 0.060, blue: 0.078).opacity(0.46), location: 0.50),
                                .init(color: Color(red: 0.042, green: 0.050, blue: 0.066).opacity(0.56), location: 1.0),
                            ]
                            : [
                                .init(color: Color(red: 0.965, green: 0.972, blue: 0.985).opacity(0.68), location: 0.0),
                                .init(color: Color(red: 0.972, green: 0.978, blue: 0.990).opacity(0.58), location: 0.52),
                                .init(color: Color(red: 0.965, green: 0.972, blue: 0.985).opacity(0.64), location: 1.0),
                            ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                // 顶部极淡液态环境光折射
                RadialGradient(
                    colors: [
                        Color(red: 0.24, green: 0.80, blue: 0.64).opacity(isDark ? 0.08 : 0.065),
                        Color(red: 0.38, green: 0.60, blue: 1.0).opacity(isDark ? 0.055 : 0.04),
                        .clear,
                    ],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: 560
                )
                .clipShape(shape)

                // 顶部光学斜切高光线 + 底部微弱光学回弹
                shape.fill(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(isDark ? 0.14 : 0.48), location: 0.0),
                            .init(color: Color.clear, location: 0.065),
                            .init(color: Color.clear, location: 0.90),
                            .init(color: Color.white.opacity(isDark ? 0.045 : 0.16), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                // 精致 1px 边缘描边
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(isDark ? 0.38 : 0.90), location: 0.0),
                            .init(color: Color.white.opacity(isDark ? 0.13 : 0.36), location: 0.28),
                            .init(color: Color.white.opacity(isDark ? 0.20 : 0.52), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// 详细额度页顶部时间分段胶囊：固定使用克制 .regular 磨砂材质
private struct QuotaHUDGlassCapsuleBackground: View {
    let isDark: Bool
    let fallbackFill: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let capsule = Capsule(style: .continuous)
        if reduceTransparency {
            capsule.fill(fallbackFill)
        } else if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(
                    .regular.tint(isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.32)),
                    in: capsule
                )
        } else {
            capsule.fill(fallbackFill)
        }
    }
}

/// 可交互 KPI 曲线卡片：支持鼠标沿折线划过实时查看任意一天的精确日期与数值，切换页面时曲线平滑动态展开
private struct QuotaHUDInteractiveKPICard: View {
    let title: String
    let value: String
    let subtitle: String
    let points: [(label: String, formatted: String, value: Double)]
    let tint: Color
    let reveal: CGFloat
    let palette: HarborPalette
    let isDark: Bool
    var isFocused: Bool = false

    @State private var hoverIdx: Int? = nil
    @State private var isHovered: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activePoint: (label: String, formatted: String, value: Double)? = {
            guard let hoverIdx, points.indices.contains(hoverIdx) else { return nil }
            return points[hoverIdx]
        }()

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title)
                    .harborFont(10.5, weight: .medium)
                    .foregroundStyle(palette.tertiary)
                Spacer(minLength: 2)
                if let activePoint {
                    Text(activePoint.label)
                        .harborFont(9.5, weight: .semibold, design: .rounded)
                        .foregroundStyle(tint)
                        .transition(.opacity)
                }
            }
            Text(activePoint?.formatted ?? value)
                .harborFont(20, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(activePoint != nil ? "悬停单日数据" : subtitle)
                .harborFont(9.5, weight: .regular)
                .foregroundStyle(palette.tertiary)
                .lineLimit(1)

            GeometryReader { geo in
                let values = points.map(\.value)
                let maxVal = max(1, values.max() ?? 1)
                ZStack {
                    Canvas(opaque: false, rendersAsynchronously: true) { ctx, size in
                        guard values.count >= 2 else { return }
                        var path = Path()
                        for (i, v) in values.enumerated() {
                            let x = size.width * CGFloat(i) / CGFloat(max(1, values.count - 1))
                            let y = size.height - (size.height - 4) * CGFloat(v / maxVal) * reveal - 2
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        var fillPath = path
                        fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                        fillPath.addLine(to: CGPoint(x: 0, y: size.height))
                        fillPath.closeSubpath()
                        ctx.fill(
                            fillPath,
                            with: .linearGradient(
                                Gradient(colors: [tint.opacity(isHovered ? 0.32 : 0.22), tint.opacity(0.0)]),
                                startPoint: CGPoint(x: 0, y: 0),
                                endPoint: CGPoint(x: 0, y: size.height)
                            )
                        )
                        ctx.stroke(path, with: .color(tint.opacity(0.95)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))

                        if let hoverIdx, values.indices.contains(hoverIdx) {
                            let x = size.width * CGFloat(hoverIdx) / CGFloat(max(1, values.count - 1))
                            let y = size.height - (size.height - 4) * CGFloat(values[hoverIdx] / maxVal) * reveal - 2
                            var guide = Path()
                            guide.move(to: CGPoint(x: x, y: 0))
                            guide.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(guide, with: .color(tint.opacity(0.45)), style: StrokeStyle(lineWidth: 0.9, dash: [2, 2]))
                            let halo = CGRect(x: x - 4.5, y: y - 4.5, width: 9, height: 9)
                            ctx.fill(Path(ellipseIn: halo), with: .color(tint.opacity(0.28)))
                            let dot = CGRect(x: x - 2.6, y: y - 2.6, width: 5.2, height: 5.2)
                            ctx.fill(Path(ellipseIn: dot), with: .color(tint))
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let pt):
                        guard !points.isEmpty else { return }
                        let ratio = max(0, min(1, pt.x / max(1, geo.size.width)))
                        let idx = Int((ratio * CGFloat(max(0, points.count - 1))).rounded())
                        if hoverIdx != idx {
                            hoverIdx = idx
                        }
                    case .ended:
                        hoverIdx = nil
                    }
                }
            }
            .frame(height: 24)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .harborLiquidGlassCard(radius: 14, emphasized: isHovered || isFocused)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isFocused ? tint.opacity(isDark ? 0.55 : 0.42) : .clear, lineWidth: 1.0)
        )
        .scaleEffect(isHovered && !reduceMotion ? 1.012 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.80), value: isHovered)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.84), value: hoverIdx)
        .onHover { isHovered = $0 }
    }
}

/// 可点击筛选的按智能体明细液态玻璃卡片
private struct QuotaHUDAgentInteractiveCard<Content: View>: View {
    let isSelected: Bool
    let tint: Color
    let onTap: () -> Void
    @ViewBuilder let content: Content

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onTap) {
            content
                .padding(14)
                .harborLiquidGlassCard(radius: 15, emphasized: isHovered || isSelected)
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(
                            isSelected ? tint.opacity(0.65) : (isHovered ? Color.white.opacity(0.24) : .clear),
                            lineWidth: isSelected ? 1.2 : 0.85
                        )
                )
                .scaleEffect(isHovered && !reduceMotion ? 1.012 : 1.0)
                .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.80), value: isHovered)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82), value: isSelected)
        .onHover { isHovered = $0 }
    }
}

private struct QuotaAgentHUDWindowView: View {
    @AppStorage(AgentQuotaPreferences.key) private var enabledQuotaAgentsRaw = AgentQuotaPreferences.defaultIDs.joined(separator: ",")
    @State private var usage = UnifiedActivities.shared.agentUsage
    private var providers: [AgentProviderUsage] {
        QuotaAnalyticsStore.enabled(AgentQuotaPreferences.enabledIDs(from: enabledQuotaAgentsRaw), from: usage)
    }
    let hudState: QuotaHUDWindowState
    let onClose: () -> Void

    @Default(.appAppearance) private var appAppearance
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var hudFilterNS
    @Namespace private var hudRangeNS
    @State private var selectedProviderID: String? = nil
    @State private var focusedKind: QuotaDetailKind = .tokens
    @State private var range: QuotaHUDRange = .month
    @State private var hoveredDayKey: String? = nil
    @State private var pinnedDayKey: String? = nil
    @State private var hoveredBarDayKey: String? = nil
    @State private var pinnedBarDayKey: String? = nil
    @State private var hoveredShareID: String? = nil
    @State private var chartReveal: CGFloat = 1.0

    private var resolvedScheme: ColorScheme { appAppearance.colorScheme ?? systemColorScheme }
    private var isDark: Bool { resolvedScheme == .dark }
    private var palette: HarborPalette { HarborPalette(scheme: resolvedScheme) }
    private var cardBG: Color { isDark ? Color.white.opacity(0.07) : Color.white.opacity(0.38) }
    private var cardBorder: Color { isDark ? Color.white.opacity(0.15) : Color.white.opacity(0.68) }

    @State private var analytics = QuotaAnalyticsStore()
    private typealias DayAggregate = QuotaAnalyticsStore.Day

    private func compactTokensHUD(_ value: Int) -> String { QuotaAnalyticsStore.tokens(value) }
    private func formatUSDHUD(_ value: Double) -> String { QuotaAnalyticsStore.money(value) }

    private func triggerDataTransition() {
        guard !reduceMotion else {
            chartReveal = 1.0
            return
        }
        chartReveal = 0.08
        withAnimation(.spring(response: 0.52, dampingFraction: 0.80)) {
            chartReveal = 1.0
        }
    }

    var body: some View {
        let providers = self.providers
        let snapshot = analytics.snapshot(providers: providers, selection: selectedProviderID, days: range.rawValue)
        let series = snapshot.series
        let yearSeries = snapshot.year.series
        let totalTokens = snapshot.totalTokens
        let totalCost = snapshot.totalCost
        let activeDays = snapshot.activeDays
        let avgActiveTokens = activeDays > 0 ? totalTokens / activeDays : 0
        let peakDay = snapshot.peakDay
        let yearActiveDays = snapshot.year.activeDays
        let yearAvgTokens = snapshot.year.average
        let yearPeak = snapshot.year.peak
        let streaks = snapshot.year.streaks
        let providerShares = snapshot.providerShares
        let tokenPoints = snapshot.tokenPoints
        let costPoints = snapshot.costPoints
        let activePoints = snapshot.activePoints

        VStack(spacing: 0) {
            // Top Agent HUD Filter Bar
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        hudFilterPill(id: nil, title: "全部 Agent", isSelected: selectedProviderID == nil)
                        ForEach(providers, id: \.id) { p in
                            hudFilterPill(
                                id: p.id,
                                title: AgentQuotaAccountStore.shared.displayName(for: p.id),
                                isSelected: selectedProviderID.map { AgentProviderUsage.matchesProviderID(p.id, query: $0) } ?? false
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }

                Spacer(minLength: 8)

                HStack(spacing: 2) {
                    ForEach(QuotaHUDRange.allCases) { item in
                        let selected = range == item
                        Button {
                            withAnimation(reduceMotion ? nil : HarborMotion.glide) {
                                range = item
                                pinnedBarDayKey = nil
                            }
                            triggerDataTransition()
                        } label: {
                            Text(item.title)
                                .harborFont(11, weight: selected ? .semibold : .medium)
                                .foregroundStyle(selected ? palette.primary : palette.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background {
                                    if selected {
                                        Capsule(style: .continuous)
                                            .fill(isDark ? Color.white.opacity(0.18) : Color.white.opacity(0.88))
                                            .overlay(
                                                Capsule(style: .continuous)
                                                    .strokeBorder(Color.white.opacity(isDark ? 0.30 : 0.95), lineWidth: 0.75)
                                            )
                                            .shadow(color: Color.black.opacity(isDark ? 0.24 : 0.08), radius: 4, y: 1)
                                            .matchedGeometryEffect(id: "hud-range-pill", in: hudRangeNS)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background {
                    QuotaHUDGlassCapsuleBackground(isDark: isDark, fallbackFill: cardBG)
                }
                .overlay(Capsule(style: .continuous).strokeBorder(cardBorder, lineWidth: 0.75))
            }
            .padding(.horizontal, 20)
            .padding(.top, 36)
            .padding(.bottom, 12)

            ScrollViewReader { scrollProxy in
            ScrollView(.vertical, showsIndicators: true) {
                Color.clear
                    .frame(height: 0)
                    .background(HarborIOSOverlayScrollConfigurator(isDark: isDark))

                VStack(alignment: .leading, spacing: 14) {
                    // 1. 5-Column Interactive KPI Strip
                    HStack(spacing: 10) {
                        QuotaHUDInteractiveKPICard(
                            title: "Token",
                            value: compactTokensHUD(totalTokens),
                            subtitle: "近 \(range.title) 总用量",
                            points: tokenPoints,
                            tint: Color(red: 0.22, green: 0.84, blue: 0.54),
                            reveal: chartReveal,
                            palette: palette,
                            isDark: isDark,
                            isFocused: focusedKind == .tokens
                        )
                        QuotaHUDInteractiveKPICard(
                            title: "按 API 价格折合",
                            value: formatUSDHUD(totalCost),
                            subtitle: "估算等值 API 成本",
                            points: costPoints,
                            tint: Color(red: 0.34, green: 0.64, blue: 1.0),
                            reveal: chartReveal,
                            palette: palette,
                            isDark: isDark,
                            isFocused: focusedKind == .cost
                        )
                        QuotaHUDInteractiveKPICard(
                            title: "活跃日均",
                            value: compactTokensHUD(avgActiveTokens),
                            subtitle: "平均每日 Token",
                            points: tokenPoints,
                            tint: Color(red: 0.62, green: 0.48, blue: 1.0),
                            reveal: chartReveal,
                            palette: palette,
                            isDark: isDark
                        )
                        QuotaHUDInteractiveKPICard(
                            title: "活跃天数",
                            value: "\(activeDays) / \(series.count)",
                            subtitle: "有用量的天数",
                            points: activePoints,
                            tint: Color(red: 0.96, green: 0.68, blue: 0.24),
                            reveal: chartReveal,
                            palette: palette,
                            isDark: isDark
                        )
                        QuotaHUDInteractiveKPICard(
                            title: "最高单日",
                            value: compactTokensHUD(peakDay?.totalTokens ?? 0),
                            subtitle: peakDay.map { $0.label } ?? "—",
                            points: tokenPoints,
                            tint: Color(red: 0.94, green: 0.42, blue: 0.56),
                            reveal: chartReveal,
                            palette: palette,
                            isDark: isDark
                        )
                    }

                    // 2. Full-Width Usage Rhythm 52-Week Heatmap Card
                    let inspectedDayKey = hoveredDayKey ?? pinnedDayKey
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("使用节奏")
                                    .harborFont(13.5, weight: .semibold)
                                    .foregroundStyle(palette.primary)
                                Text("每天的 Token · 悬停或点击任意格子固定查看当日用量与成本")
                                    .harborFont(10.5, weight: .regular)
                                    .foregroundStyle(palette.tertiary)
                            }
                            Spacer()
                            if let inspectedDayKey,
                               let hit = yearSeries.first(where: { $0.dayKey == inspectedDayKey }) {
                                HStack(spacing: 8) {
                                    Text(hit.label)
                                        .harborFont(11, weight: .semibold)
                                        .foregroundStyle(palette.primary)
                                    Text(compactTokensHUD(hit.totalTokens) + " Tokens")
                                        .harborFont(11, weight: .bold, design: .rounded)
                                        .foregroundStyle(Color(red: 0.22, green: 0.84, blue: 0.54))
                                        .monospacedDigit()
                                        .contentTransition(.numericText())
                                    if hit.totalCostUSD > 0 {
                                        Text(formatUSDHUD(hit.totalCostUSD))
                                            .harborFont(11, weight: .medium, design: .rounded)
                                            .foregroundStyle(palette.secondary)
                                            .monospacedDigit()
                                            .contentTransition(.numericText())
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(palette.activeFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(isDark ? 0.18 : 0.72), lineWidth: 0.7))
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            }
                        }
                        .animation(reduceMotion ? nil : HarborMotion.snappy, value: inspectedDayKey)

                        hudYearHeatmap(year: snapshot.year, activeKey: inspectedDayKey)

                        Divider().opacity(0.35)

                        HStack(spacing: 16) {
                            hudMiniStat(title: "活跃天数", value: "\(yearActiveDays) / \(yearSeries.count)", caption: "有用量的天数")
                            hudMiniStat(title: "活跃日平均", value: compactTokensHUD(yearAvgTokens), caption: "平均 Token")
                            hudMiniStat(
                                title: "用得最多的一天",
                                value: compactTokensHUD(yearPeak?.totalTokens ?? 0),
                                caption: yearPeak.map { $0.label } ?? "—"
                            )
                            hudMiniStat(title: "连续使用", value: "\(streaks.current) 天", caption: "最长 \(streaks.longest) 天")
                        }
                    }
                    .padding(16)
                    .harborLiquidGlassCard(radius: 16, emphasized: focusedKind == .tokens)
                    .id("hud-section-tokens")

                    // 3. Two-Column Row: Animated Token Trend Bars + Animated Interactive Agent Share Donut
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Token 趋势")
                                        .harborFont(13.5, weight: .semibold)
                                        .foregroundStyle(palette.primary)
                                    Text("悬停或点击柱条查看当日各 Agent 分布")
                                        .harborFont(10, weight: .regular)
                                        .foregroundStyle(palette.tertiary)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(compactTokensHUD(totalTokens))
                                        .harborFont(15, weight: .bold, design: .rounded)
                                        .foregroundStyle(palette.primary)
                                        .monospacedDigit()
                                        .contentTransition(.numericText())
                                    Text("按 API 价格估算 ≈\(formatUSDHUD(totalCost))")
                                        .harborFont(10, weight: .regular)
                                        .foregroundStyle(palette.tertiary)
                                        .contentTransition(.numericText())
                                }
                            }
                            hudStackedTrendBars(series: series)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, minHeight: 234, alignment: .topLeading)
                        .harborLiquidGlassCard(radius: 16, emphasized: focusedKind == .cost)
                        .id("hud-section-cost")

                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("各 Agent 占比")
                                    .harborFont(13.5, weight: .semibold)
                                    .foregroundStyle(palette.primary)
                                Text("悬停高亮 · 点击任意 Agent 筛选详情")
                                    .harborFont(10, weight: .regular)
                                    .foregroundStyle(palette.tertiary)
                            }
                            HStack(spacing: 14) {
                                hudDonutChart(shares: providerShares, totalTokens: totalTokens, totalCost: totalCost)
                                    .frame(width: 114, height: 114)
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(providerShares.prefix(5), id: \.provider.id) { item in
                                        let isRowFocused = hoveredShareID == item.provider.id
                                            || (selectedProviderID.map { AgentProviderUsage.matchesProviderID(item.provider.id, query: $0) } ?? false)
                                        Button {
                                            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)) {
                                                if selectedProviderID == item.provider.id {
                                                    selectedProviderID = nil
                                                } else {
                                                    selectedProviderID = item.provider.id
                                                }
                                            }
                                            triggerDataTransition()
                                        } label: {
                                            HStack(spacing: 6) {
                                                Circle()
                                                    .fill(QuotaBrandInk.color(for: item.provider.id))
                                                    .frame(width: 7, height: 7)
                                                    .scaleEffect(isRowFocused ? 1.25 : 1.0)
                                                QuotaBrandCircleBadge(id: item.provider.id, size: 14)
                                                Text(AgentQuotaAccountStore.shared.displayName(for: item.provider.id))
                                                    .harborFont(11, weight: isRowFocused ? .semibold : .medium)
                                                    .foregroundStyle(palette.primary)
                                                    .lineLimit(1)
                                                Spacer(minLength: 4)
                                                Text(compactTokensHUD(item.tokens))
                                                    .harborFont(10.5, weight: .semibold, design: .rounded)
                                                    .foregroundStyle(palette.primary)
                                                    .monospacedDigit()
                                                    .contentTransition(.numericText())
                                                Text("\(Int((item.share * 100).rounded()))%")
                                                    .harborFont(10, weight: .medium, design: .rounded)
                                                    .foregroundStyle(palette.tertiary)
                                                    .monospacedDigit()
                                                    .contentTransition(.numericText())
                                                    .frame(width: 28, alignment: .trailing)
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(isRowFocused ? palette.activeFill : Color.clear)
                                            )
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .onHover { hovering in
                                            withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82)) {
                                                hoveredShareID = hovering ? item.provider.id : (hoveredShareID == item.provider.id ? nil : hoveredShareID)
                                            }
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: .infinity, alignment: .center)
                        }
                        .padding(16)
                        .frame(minWidth: 344, maxWidth: 344, minHeight: 234, alignment: .topLeading)
                        .harborLiquidGlassCard(radius: 16)
                    }

                    // 4. Bottom "按智能体" Interactive Per-Agent Breakdown Grid
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("按智能体")
                                .harborFont(13.5, weight: .semibold)
                                .foregroundStyle(palette.primary)
                            Spacer()
                            Text("点击卡片聚焦筛选 · 共 \(providerShares.count) 个")
                                .harborFont(10.5, weight: .medium)
                                .foregroundStyle(palette.tertiary)
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 340), spacing: 12)], spacing: 12) {
                            ForEach(providerShares, id: \.provider.id) { item in
                                hudAgentDetailCard(item: item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onAppear {
                focusedKind = hudState.initialFocus
                if hudState.initialFocus == .cost {
                    scrollProxy.scrollTo("hud-section-cost", anchor: .center)
                }
            }
            .onChange(of: hudState.presentationToken) { _, _ in
                focusedKind = hudState.initialFocus
                let targetID = hudState.initialFocus == .cost ? "hud-section-cost" : "hud-section-tokens"
                scrollProxy.scrollTo(targetID, anchor: hudState.initialFocus == .cost ? .center : .top)
            }
            }
        }
        .background {
            QuotaHUDLiquidGlassBackdrop(isDark: isDark)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, resolvedScheme)
        .preferredColorScheme(appAppearance.colorScheme)
        .onAppear {
            focusedKind = hudState.initialFocus
            selectedProviderID = hudState.initialFocusedID
            chartReveal = 1.0
        }
        .onReceive(UnifiedActivities.shared.$agentUsage) { latest in
            if latest != usage { usage = latest }
        }
        .onChange(of: hudState.presentationToken) { _, _ in
            focusedKind = hudState.initialFocus
            selectedProviderID = hudState.initialFocusedID
            pinnedDayKey = nil
            pinnedBarDayKey = nil
            hoveredDayKey = nil
            hoveredBarDayKey = nil
            chartReveal = 1.0
        }
        .onExitCommand(perform: onClose)
    }

    @ViewBuilder
    private func hudFilterPill(id: String?, title: String, isSelected: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)) {
                selectedProviderID = id
                pinnedDayKey = nil
                pinnedBarDayKey = nil
            }
            triggerDataTransition()
        } label: {
            HStack(spacing: 5) {
                if let id {
                    QuotaBrandCircleBadge(id: id, size: 14)
                }
                Text(title)
                    .harborFont(11, weight: isSelected ? .semibold : .medium)
                    .foregroundStyle(isSelected ? palette.primary : palette.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(isDark ? Color.white.opacity(0.18) : Color.white.opacity(0.88))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(isDark ? 0.32 : 0.94), lineWidth: 0.8)
                        )
                        .shadow(color: Color.black.opacity(isDark ? 0.24 : 0.08), radius: 5, y: 1.5)
                        .matchedGeometryEffect(id: "hud-filter-pill", in: hudFilterNS)
                } else {
                    Capsule(style: .continuous)
                        .fill(cardBG)
                        .overlay(Capsule(style: .continuous).strokeBorder(cardBorder.opacity(0.65), lineWidth: 0.7))
                }
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func hudMiniStat(title: String, value: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .harborFont(10, weight: .medium)
                .foregroundStyle(palette.tertiary)
            Text(value)
                .harborFont(15, weight: .bold, design: .rounded)
                .foregroundStyle(palette.primary)
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(caption)
                .harborFont(9.5, weight: .regular)
                .foregroundStyle(palette.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func hudYearHeatmap(year: QuotaAnalyticsStore.Year, activeKey: String?) -> some View {
        let weeks = 53
        let rows = 7
        let maxTokens = max(1, year.peak?.totalTokens ?? 0)
        let gridDays = year.grid

        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let gap: CGFloat = 2.5
                let cellW = max(6, (geo.size.width - gap * CGFloat(weeks - 1)) / CGFloat(weeks))
                let cellH = min(cellW, 13)
                Canvas(opaque: false, rendersAsynchronously: true) { ctx, size in
                    for col in 0..<weeks {
                        for row in 0..<rows {
                            let x = CGFloat(col) * (cellW + gap)
                            let y = CGFloat(row) * (cellH + gap)
                            let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                            guard let day = gridDays[col][row] else {
                                ctx.fill(
                                    Path(roundedRect: rect, cornerRadius: 2.5),
                                    with: .color(isDark ? Color.white.opacity(0.025) : Color.black.opacity(0.025))
                                )
                                continue
                            }
                            let tk = day.totalTokens
                            let ratio = tk > 0 ? pow(Double(tk) / Double(maxTokens), 0.55) : 0
                            let color: Color = tk == 0
                                ? (isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07))
                                : Color(red: 0.14, green: 0.84, blue: 0.44).opacity((0.24 + 0.76 * ratio) * Double(max(0.35, chartReveal)))
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 2.5), with: .color(color))
                            if activeKey == day.dayKey {
                                ctx.stroke(
                                    Path(roundedRect: rect.insetBy(dx: -0.6, dy: -0.6), cornerRadius: 3),
                                    with: .color(isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.75)),
                                    lineWidth: 1.3
                                )
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let pt):
                        let col = min(weeks - 1, max(0, Int(pt.x / max(1, cellW + gap))))
                        let row = min(rows - 1, max(0, Int(pt.y / max(1, cellH + gap))))
                        let key = gridDays[col][row]?.dayKey
                        if key != hoveredDayKey { hoveredDayKey = key }
                    case .ended:
                        if hoveredDayKey != nil { hoveredDayKey = nil }
                    }
                }
                .onTapGesture { location in
                    let col = min(weeks - 1, max(0, Int(location.x / max(1, cellW + gap))))
                    let row = min(rows - 1, max(0, Int(location.y / max(1, cellH + gap))))
                    guard let key = gridDays[col][row]?.dayKey else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84)) {
                        pinnedDayKey = (pinnedDayKey == key) ? nil : key
                    }
                }
            }
            .frame(height: 7 * 13 + 6 * 2.5)

            HStack {
                Text("近 52 周活跃热力图（周一至周日对齐）")
                    .harborFont(9.5, weight: .regular)
                    .foregroundStyle(palette.tertiary)
                Spacer()
                HStack(spacing: 3) {
                    Text("少").harborFont(9, weight: .regular).foregroundStyle(palette.tertiary)
                    ForEach(0..<5, id: \.self) { lv in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(lv == 0
                                  ? (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                                  : Color(red: 0.14, green: 0.84, blue: 0.44).opacity(0.22 + Double(lv) * 0.19))
                            .frame(width: 9, height: 9)
                    }
                    Text("多").harborFont(9, weight: .regular).foregroundStyle(palette.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func hudStackedTrendBars(series: [DayAggregate]) -> some View {
        let maxTokens = max(1, series.map(\.totalTokens).max() ?? 1)
        let activeBarKey = hoveredBarDayKey ?? pinnedBarDayKey

        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let count = max(1, series.count)
                let gap: CGFloat = count > 90 ? 0.8 : (count > 35 ? 1.6 : 3.5)
                let step = (geo.size.width + gap) / CGFloat(count)
                let barW = max(1.8, step - gap)
                let maxH = max(20, geo.size.height)

                Canvas(opaque: false, rendersAsynchronously: true) { ctx, size in
                    let emptyColor = palette.tertiary.opacity(0.26)
                    for (idx, day) in series.enumerated() {
                        let isActive = activeBarKey == day.dayKey
                        let dimmed = activeBarKey != nil && !isActive
                        let x = CGFloat(idx) * step
                        let drawW = isActive ? min(step, barW * 1.14) : barW
                        let drawX = x - (drawW - barW) * 0.5

                        if day.totalTokens <= 0 {
                            let rect = CGRect(x: drawX, y: size.height - 2.5, width: drawW, height: 2.5)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(emptyColor))
                            continue
                        }

                        let totalH = max(4, maxH * CGFloat(Double(day.totalTokens) / Double(maxTokens)) * chartReveal)
                        let radius: CGFloat = drawW >= 5 ? 2.2 : 1.2
                        var cursorY = size.height
                        let segGap: CGFloat = day.byProvider.count > 1 ? 0.8 : 0

                        if isActive && isDark {
                            let glowRect = CGRect(x: drawX - 1.2, y: max(0, size.height - totalH - 1.2), width: drawW + 2.4, height: totalH + 2.4)
                            ctx.fill(Path(roundedRect: glowRect, cornerRadius: radius + 1), with: .color(Color.white.opacity(0.16)))
                        }

                        for seg in day.byProvider {
                            let segH = max(1.5, totalH * CGFloat(Double(seg.tokens) / Double(max(1, day.totalTokens))) - segGap)
                            let y = max(0, cursorY - segH)
                            let rect = CGRect(x: drawX, y: y, width: drawW, height: max(1.2, cursorY - y))
                            let color = QuotaBrandInk.color(for: seg.id).opacity(dimmed ? 0.42 : 0.94)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(color))
                            cursorY = y - segGap
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let pt):
                        guard !series.isEmpty else { return }
                        let idx = min(series.count - 1, max(0, Int(pt.x / max(1, step))))
                        let key = series[idx].dayKey
                        if hoveredBarDayKey != key { hoveredBarDayKey = key }
                    case .ended:
                        if hoveredBarDayKey != nil { hoveredBarDayKey = nil }
                    }
                }
                .onTapGesture { location in
                    guard !series.isEmpty else { return }
                    let idx = min(series.count - 1, max(0, Int(location.x / max(1, step))))
                    let key = series[idx].dayKey
                    withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82)) {
                        pinnedBarDayKey = (pinnedBarDayKey == key) ? nil : key
                    }
                }
            }
            .frame(height: 138)

            if let key = activeBarKey, let day = series.first(where: { $0.dayKey == key }) {
                HStack(spacing: 8) {
                    Text(day.label)
                        .harborFont(10.5, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    Text(compactTokensHUD(day.totalTokens) + " Tokens")
                        .harborFont(10.5, weight: .bold, design: .rounded)
                        .foregroundStyle(palette.primary)
                        .contentTransition(.numericText())
                    if day.totalCostUSD > 0 {
                        Text(formatUSDHUD(day.totalCostUSD))
                            .harborFont(10.5, weight: .medium, design: .rounded)
                            .foregroundStyle(palette.secondary)
                            .contentTransition(.numericText())
                    }
                    Spacer()
                }
                .transition(.opacity)
            } else {
                HStack {
                    Text(series.first.map { $0.label } ?? "")
                        .harborFont(9.5, weight: .regular)
                        .foregroundStyle(palette.tertiary)
                    Spacer()
                    Text(series.last.map { $0.label } ?? "")
                        .harborFont(9.5, weight: .regular)
                        .foregroundStyle(palette.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func hudDonutChart(
        shares: [(provider: AgentProviderUsage, tokens: Int, cost: Double, share: Double)],
        totalTokens: Int,
        totalCost: Double
    ) -> some View {
        let segments: [(id: String, start: CGFloat, end: CGFloat, color: Color)] = {
            var out: [(String, CGFloat, CGFloat, Color)] = []
            var cursor: CGFloat = 0
            for item in shares where item.share > 0.005 {
                let sweep = CGFloat(item.share)
                let start = cursor
                let end = max(start + 0.004, cursor + sweep - 0.008)
                out.append((item.provider.id, start, end, QuotaBrandInk.color(for: item.provider.id)))
                cursor += sweep
            }
            return out
        }()
        let focusedShare = hoveredShareID.flatMap { id in shares.first(where: { $0.provider.id == id }) }

        ZStack {
            Circle()
                .stroke(isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08), lineWidth: 12)
                .padding(8)

            ForEach(segments, id: \.id) { seg in
                let isFocused = hoveredShareID == seg.id
                    || (selectedProviderID.map { AgentProviderUsage.matchesProviderID(seg.id, query: $0) } ?? false)
                let dimmed = hoveredShareID != nil && hoveredShareID != seg.id
                Circle()
                    .trim(from: seg.start * chartReveal, to: seg.end * chartReveal)
                    .stroke(
                        seg.color.opacity(dimmed ? 0.35 : 0.96),
                        style: StrokeStyle(lineWidth: isFocused ? 14 : 12, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .padding(8)
                    .shadow(color: isFocused ? seg.color.opacity(0.55) : .clear, radius: 5)
            }
            .animation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.80), value: chartReveal)
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: hoveredShareID)

            VStack(spacing: 1) {
                Text(compactTokensHUD(focusedShare?.tokens ?? totalTokens))
                    .harborFont(13.5, weight: .bold, design: .rounded)
                    .foregroundStyle(palette.primary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(focusedShare.map { formatUSDHUD($0.cost) } ?? formatUSDHUD(totalCost))
                    .harborFont(9, weight: .medium, design: .rounded)
                    .foregroundStyle(palette.tertiary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
    }

    @ViewBuilder
    private func hudAgentDetailCard(item: (provider: AgentProviderUsage, tokens: Int, cost: Double, share: Double)) -> some View {
        let p = item.provider
        let tint = QuotaBrandInk.color(for: p.id)
        let recent = (p.dailyActivity ?? []).suffix(20).map { Double($0.tokens) }
        let isCardSelected = selectedProviderID.map { AgentProviderUsage.matchesProviderID(p.id, query: $0) } ?? false

        QuotaHUDAgentInteractiveCard(
            isSelected: isCardSelected,
            tint: tint,
            onTap: {
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)) {
                    selectedProviderID = isCardSelected ? nil : p.id
                }
                triggerDataTransition()
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    QuotaBrandCircleBadge(id: p.id, size: 18)
                    Text(AgentQuotaAccountStore.shared.displayName(for: p.id))
                        .harborFont(13, weight: .semibold)
                        .foregroundStyle(palette.primary)
                    Spacer()
                    Text("\(Int((item.share * 100).rounded()))%")
                        .harborFont(10, weight: .semibold, design: .rounded)
                        .foregroundStyle(palette.secondary)
                        .contentTransition(.numericText())
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(compactTokensHUD(item.tokens))
                            .harborFont(22, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        Text("估算费用 ≈\(formatUSDHUD(item.cost))")
                            .harborFont(10, weight: .medium)
                            .foregroundStyle(palette.tertiary)
                            .contentTransition(.numericText())
                    }
                    Spacer()
                    Canvas { ctx, size in
                        let mx = max(1, recent.max() ?? 1)
                        let n = max(1, recent.count)
                        let gap: CGFloat = 2
                        let bw = max(2, (size.width - gap * CGFloat(n - 1)) / CGFloat(n))
                        for (i, v) in recent.enumerated() {
                            let h = v > 0 ? max(3, size.height * CGFloat(v / mx) * chartReveal) : 2
                            let rect = CGRect(x: CGFloat(i) * (bw + gap), y: size.height - h, width: bw, height: h)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(tint.opacity(v > 0 ? 0.9 : 0.22)))
                        }
                    }
                    .frame(width: 82, height: 28)
                }

                Divider().opacity(0.3)

                if let bill = p.billing, let balance = bill.balance {
                    HStack {
                        Text("API 账户余额")
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(palette.secondary)
                        Spacer()
                        Text(AgentUsageSelection.amount(balance, bill.currencyCode))
                            .harborFont(12, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.primary)
                            .monospacedDigit()
                    }
                } else if !p.windows.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(Array(p.windows.prefix(2).enumerated()), id: \.offset) { _, win in
                            let rem = min(100, max(0, win.remaining))
                            HStack(spacing: 6) {
                                Text(win.label ?? win.cycle)
                                    .harborFont(10, weight: .medium)
                                    .foregroundStyle(palette.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text("剩余 \(Int(rem.rounded()))%")
                                    .harborFont(10, weight: .semibold, design: .rounded)
                                    .foregroundStyle(palette.primary)
                                    .monospacedDigit()
                            }
                        }
                    }
                } else {
                    Text("暂无实时额度窗口，仅统计本地 Token")
                        .harborFont(10, weight: .regular)
                        .foregroundStyle(palette.tertiary)
                }
            }
        }
    }
}
