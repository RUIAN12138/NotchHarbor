import AppKit
import Charts
import Darwin
import Security
import SwiftUI

/// DeepSeek balance is fetched directly by the app. Credentials never enter the activity bridge.
@MainActor
final class DeepSeekBalanceStore: ObservableObject {
    static let shared = DeepSeekBalanceStore()
    @Published private(set) var snapshot: AgentProviderUsage?
    @Published private(set) var status = "请在设置 → Agent 中添加 DeepSeek API 密钥"
    @Published private(set) var hasKey = false
    private var poll: Task<Void, Never>?
    private let service = "com.notchharbor.deepseek.balance"
    private let account = "api-key"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private init() {
        hasKey = readKey() != nil
        restart()
    }

    private func readKey() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        return key
    }

    @discardableResult
    func saveKey(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return false }
        let code = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if code != errSecSuccess {
            guard code == errSecItemNotFound else { return false }
            var item = query
            item[kSecValueData as String] = data
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return false }
        }
        hasKey = true
        restart()
        return true
    }

    @discardableResult
    func removeKey() -> Bool {
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { return false }
        hasKey = false
        restart()
        return true
    }

    func restart() {
        poll?.cancel()
        snapshot = nil
        guard hasKey else {
            status = "请在设置 → Agent 中添加 DeepSeek API 密钥"
            return
        }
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
        guard let key = readKey(), let url = URL(string: "https://api.deepseek.com/user/balance") else {
            snapshot = nil
            status = "无法读取 DeepSeek 密钥"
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
            drawRing(center: center, radius: 7, remaining: levels.outer)
            drawRing(center: center, radius: 3.75, remaining: levels.inner)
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
            // Outer concentric ring: 214° major arc (Gemini) + 104° minor arc (Claude/GPT)
            drawSplitConcentricRing(
                center: center,
                radius: 7.05,
                lineWidth: 1.4,
                majorStart: 79,
                majorSpan: 214,
                majorRemaining: levels.outerMajorGemini,
                minorStart: -157,
                minorSpan: 104,
                minorRemaining: levels.outerMinorClaudeGPT
            )
            // Inner concentric ring: 202° major arc (Gemini) + 98° minor arc (Claude/GPT)
            drawSplitConcentricRing(
                center: center,
                radius: 3.85,
                lineWidth: 1.32,
                majorStart: 75,
                majorSpan: 202,
                majorRemaining: levels.innerMajorGemini,
                minorStart: -157,
                minorSpan: 98,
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
        track.lineWidth = 1.4
        NSColor.black.withAlphaComponent(remaining == nil ? 0.17 : 0.32).setStroke()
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
        if button.title != reading { button.title = reading }
        let label = "Notch Harbor · \(metric.title) \(reading)\(metric.unit) 波形"
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    private static let cpuIcon = NSImage(
        systemSymbolName: "cpu", accessibilityDescription: "CPU"
    )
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

    private init() {
        Task { [weak self] in
            while let self {
                self.sample()
                try? await Task.sleep(for: .seconds(1))
            }
        }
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
        case "doubao", "doubao-desktop": name = "AgentDoubao"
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

struct AgentUsagePopover: View {
    @ObservedObject private var hub = UnifiedActivities.shared
    @ObservedObject private var apiUsage = AgentAPIUsageLedger.shared
    @ObservedObject private var deepSeek = DeepSeekBalanceStore.shared
    @AppStorage(AgentUsageSelection.key) private var preferred = ""
    @AppStorage(AgentQuickReplySource.preferenceKey) private var quickReplySource = AgentQuickReplySource.current
    private var apiEnabled: Bool { quickReplySource == .api }
    /// The menu is an at-a-glance dashboard, so it lands on 概览 unless you
    /// were on another tab moments ago - then it picks up where you left off.
    /// A plain "remember the last page" kept reopening on 额度 weeks later,
    /// which is why the memory expires (see `PageMemory.window`).
    @State private var page: Page = .overview
    /// +1 / −1：菜单里的三个页签也按方向推进，从左往右选就左进右出。
    @State private var pageStep: Int = 1
    @State private var inspectedTabID: String? = nil
    @AppStorage(PageMemory.pageKey) private var recentPage = ""
    @AppStorage(PageMemory.atKey) private var recentPageAt = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measured = false
    @State private var sample: MenuPowerSample?

    /// Which tab the menu reopens on. "Recently used" is a short window on
    /// purpose: a tab you poked at ten minutes ago is still what you were doing,
    /// a tab you left yesterday is not.
    private enum PageMemory {
        static let pageKey = "agentUsageRecentPage"
        static let atKey = "agentUsageRecentPageAt"
        static let window: TimeInterval = 45
    }

    private enum Page: String, CaseIterable {
        case overview, quota, power

        var title: LocalizedStringKey {
            switch self {
            case .overview: "概览"
            case .quota: "额度"
            case .power: "功率"
            }
        }

        var icon: String {
            switch self {
            case .overview: "square.grid.2x2"
            case .quota: "gauge.with.dots.needle.50percent"
            case .power: "bolt"
            }
        }
    }

    var initialProvider: String? = nil
    var readMemoryApps: () async -> Data = { Data() }
    let openSettings: () -> Void

    private var effectivePreferred: String {
        if page == .quota, let inspectedTabID {
            return inspectedTabID
        }
        return preferred
    }

    private var selection: AgentUsageSelection {
        AgentUsageSelection.resolve(hub.agentUsage, preferred: effectivePreferred, active: hub.activeQuotaAgentSource,
                                    apiEnabled: apiEnabled, today: apiUsage.today)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                HarborSelectionTrack(items: Page.allCases, selection: page, height: 26, spacing: 2) {
                    RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.10))
                } item: { destination in
                    Button {
                        guard destination != page else { return }
                        let order = Page.allCases
                        if let from = order.firstIndex(of: page),
                           let to = order.firstIndex(of: destination) {
                            pageStep = to > from ? 1 : -1
                        }
                        harborAnimate(HarborMotion.snappy) { page = destination }
                        remember(destination)
                    } label: {
                        HarborLabel(destination.title, systemImage: destination.icon)
                            .harborFont(11, weight: .semibold)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NotchControlStyle())
                    .accessibilityAddTraits(page == destination ? .isSelected : [])
                    .accessibilityIdentifier("menu-harbor-tab-\(destination.rawValue)")
                }
                .padding(2)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                Button(action: openSettings) {
                    HarborIcon(systemName: "gearshape")
                        .harborFont(13, weight: .medium)
                        .frame(width: 25, height: 27)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotchControlStyle())
                .help("设置")
                .accessibilityLabel("设置")
                .accessibilityIdentifier("menu-harbor-settings")
                .keyboardShortcut(",", modifiers: .command)
            }

            ZStack(alignment: .topLeading) {
                pageContent
                    .id(page)
                    .transition(pageTransition)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .animation(HarborMotion.snappy, value: page)
        }
        .padding(9)
        .frame(width: 272)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("agent-usage-details")
        .onAppear {
            if let initialProvider {
                inspectedTabID = initialProvider
                page = .quota
            } else if let remembered = Page(rawValue: recentPage), remembered != .quota,
                      Date().timeIntervalSince1970 - recentPageAt < PageMemory.window {
                page = remembered
            } else {
                page = .overview
            }
        }
        // Only the pages that show watts pay for watts. This loop used to run
        // at 1 Hz from the moment the popover appeared, so opening the menu on
        // 额度 still did an SMC read and a registry lookup every second for a
        // number nobody was looking at.
        .task(id: showsPower) {
            guard showsPower else { return }
            let telemetry = MenuPowerTelemetry.shared
            while !Task.isCancelled {
                let reading = await telemetry.read()
                guard !Task.isCancelled else { return }
                if sample != reading { sample = reading }
                // Same reading as the headline, so the sparkline adds no cost.
                if page == .power { HarborPowerTrace.shared.append(reading?.system, gpu: HarborGPURail.shared.watts) }
                if !measured { measured = true }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { break }
            }
        }
    }

    /// 概览里只有一行读数，功率页才是完整波形；两页都要实时，其余页面不需要。
    private var showsPower: Bool { page == .overview || page == .power }

    /// Only a tab the user actually picked is worth remembering; restoring on
    /// appear must not overwrite the stamp with 概览, or the memory dies.
    private func remember(_ destination: Page) {
        // 额度 is the page the menu used to get stuck on, and it already has
        // its own entry points (clicking a provider). Remembering it is what
        // made the menu open on quota weeks after the fact, so it is exempt.
        guard destination != .quota else {
            recentPage = ""
            recentPageAt = 0
            return
        }
        recentPage = destination.rawValue
        recentPageAt = Date().timeIntervalSince1970
    }

    /// 页签之间不再硬切：新页从选中方向进场，旧页原地淡出。菜单是宽 276 的
    /// 小窗，位移只能给 12 pt，再大就会看到内容被边缘裁掉。
    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let step = CGFloat(pageStep)
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(x: step * 12))
                .combined(with: .scale(scale: 0.99, anchor: .top)),
            removal: .opacity
        )
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .overview:
            VStack(alignment: .leading, spacing: 7) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(sourceName).harborFont(12, weight: .semibold)
                    quotaSummary
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .harborMenuCard()
                MenuPowerSection(sample: sample, measured: measured)
                    .padding(7)
                    .harborMenuCard()
                // 概览只回答"现在忙不忙"：一行 CPU / GPU / 内存，点一下才进
                // 功率页看波形和温度。保持概览，不做第二个详情页。
                MenuVitalsLine {
                    pageStep = 1
                    harborAnimate(HarborMotion.snappy) { page = .power }
                    remember(.power)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .harborMenuCard()
            }
        case .quota:
            VStack(alignment: .leading, spacing: 9) {
                sourceTabs
                quotaDetail
            }
        case .power:
            VStack(alignment: .leading, spacing: 9) {
                MenuPowerFlowDetail(sample: sample, measured: measured, animates: !reduceMotion)
                HarborPowerBreakdown(total: sample?.system)
                HarborMetricRows()
                HarborHardwareInfoBar()
                MenuMemoryTrend(readApps: readMemoryApps)
            }
            // The breakdown view renders nothing until the first rail sample
            // lands, so the sampler has to hang off the page, not the card.
            .onAppear { HarborGPURail.shared.start() }
            .onDisappear {
                HarborGPURail.shared.stop()
                HarborPowerTrace.shared.clear()
            }
        }
    }

    @ViewBuilder
    private var sourceTabs: some View {
        let selectedTab = inspectedTabID ?? preferred
        ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    sourceTab("自动", id: "", selectedID: selectedTab) {
                        inspectedTabID = nil
                        preferred = ""
                    }
                    ForEach(hub.agentUsage) { usage in
                        sourceTab(usage.name, id: usage.id, selectedID: selectedTab) {
                            inspectedTabID = usage.id
                        }
                    }
                    if !hub.agentUsage.contains(where: { $0.isGeminiDualPool }) {
                        sourceTab("Gemini", id: "gemini", selectedID: selectedTab) {
                            inspectedTabID = "gemini"
                        }
                    }
                    if !hub.agentUsage.contains(where: { $0.id == "doubao" }) {
                        sourceTab("豆包", id: "doubao", selectedID: selectedTab) {
                            inspectedTabID = "doubao"
                        }
                    }
                    if !hub.agentUsage.contains(where: { $0.id == "deepseek" }) {
                        sourceTab("DeepSeek", id: "deepseek", selectedID: selectedTab) {
                            inspectedTabID = "deepseek"
                        }
                    }
                    if apiEnabled || apiUsage.today != nil {
                        sourceTab(AgentUsageSelection.replyAPIName, id: AgentUsageSelection.replyAPIID, selectedID: selectedTab) {
                            inspectedTabID = AgentUsageSelection.replyAPIID
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: 25)
        HStack(spacing: 6) {
            Text(sourceName)
                .harborFont(12, weight: .semibold)
            if effectivePreferred.isEmpty {
                Text("自动跟随当前 Agent")
                    .harborFont(10, weight: .medium)
                    .foregroundStyle(.secondary)
            } else {
                if let inspectedTabID, inspectedTabID != preferred,
                   hub.agentUsage.contains(where: { $0.id == inspectedTabID }) {
                    Button("显示在菜单栏") {
                        preferred = inspectedTabID
                        UserDefaults.standard.set(HarborMenuMetric.quota.rawValue, forKey: HarborMenuMetric.key)
                    }
                    .buttonStyle(NotchControlStyle())
                    .harborFont(10, weight: .semibold)
                    .foregroundStyle(Color.accentColor)
                }
                Button("恢复自动跟随") {
                    preferred = ""
                    inspectedTabID = nil
                }
                .buttonStyle(NotchControlStyle())
                .harborFont(10, weight: .semibold)
                .foregroundStyle(Color.accentColor)
            }
            Spacer(minLength: 0)
        }
    }

    private func sourceTab(_ title: String, id: String, selectedID: String, action: @escaping () -> Void) -> some View {
        let isSelected = selectedID == id
        return Button(action: action) {
            Group {
                if id.isEmpty {
                    HarborIcon(systemName: "sparkles")
                } else if id == AgentUsageSelection.replyAPIID {
                    HarborIcon(systemName: "network")
                } else if let image = AgentProviderBrand.image(for: id) {
                    Image(nsImage: image).resizable().scaledToFit().harborIconMotion()
                } else {
                    HarborIcon(systemName: "cpu")
                }
            }
                .harborFont(13, weight: .medium)
                .frame(width: 17, height: 17)
                .padding(6)
                .background(.primary.opacity(isSelected ? 0.16 : 0.05), in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(isSelected ? 0.10 : 0), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(NotchControlStyle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var quotaSummary: some View {
        if unavailableQuotaProvider != nil {
            Text("暂无用量").font(.caption).foregroundStyle(.secondary)
        } else {
            availableQuotaSummary
        }
    }

    @ViewBuilder
    private var availableQuotaSummary: some View {
        switch selection {
        case .provider(let provider) where provider.isGeminiDualPool:
            geminiDualArcSummaryView(provider, now: Date().timeIntervalSince1970)
        case .provider(let provider):
            let windows = sortedWindows(provider)
            if windows.isEmpty {
                HarborLabel(AgentUsageSelection.compactBilling(provider) ?? "—", systemImage: "chart.bar")
                    .font(.callout.monospacedDigit())
            } else {
                HStack(spacing: 8) {
                    ForEach(Array(windows.prefix(2).enumerated()), id: \.offset) { _, window in
                        let current = provider.isCurrent(window, at: Date().timeIntervalSince1970)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 4) {
                                HarborIcon(systemName: cycleIcon(window)).foregroundStyle(.secondary)
                                Text(window.cycle).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(current ? "\(Int(window.remaining))%" : "—").fontWeight(.semibold)
                            }
                            quotaTrack(remaining: current ? window.remaining : 0, height: 3)
                        }
                        .font(.caption.monospacedDigit())
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        case .replyAPI(let today):
            HarborLabel(AgentUsageSelection.apiLabel(today), systemImage: "chart.bar")
                .font(.callout.monospacedDigit())
        case .unavailable:
            Text("暂无用量").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func geminiDualArcSummaryView(_ provider: AgentProviderUsage, now: Double) -> some View {
        let levels = provider.geminiDualArcLevels(at: now)
        func summaryText(outer: Double?, inner: Double?) -> String {
            switch (outer, inner) {
            case let (o?, i?): return "\(Int(o.rounded()))% · 周 \(Int(i.rounded()))%"
            case let (o?, nil): return "\(Int(o.rounded()))%"
            case let (nil, i?): return "周 \(Int(i.rounded()))%"
            case (nil, nil): return "—"
            }
        }
        return HStack(spacing: 10) {
            GeminiDualArcGauge(levels: levels)
                .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle().fill(Color.cyan).frame(width: 6, height: 6)
                    Text("优弧 · Gemini")
                        .harborFont(11, weight: .medium)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(summaryText(outer: levels.outerMajorGemini, inner: levels.innerMajorGemini))
                        .harborFont(11, weight: .semibold).monospacedDigit()
                }
                HStack(spacing: 5) {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                    Text("劣弧 · Claude/GPT")
                        .harborFont(11, weight: .medium)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(summaryText(outer: levels.outerMinorClaudeGPT, inner: levels.innerMinorClaudeGPT))
                        .harborFont(11, weight: .semibold).monospacedDigit()
                }
            }
        }
    }

    private var unavailableQuotaProvider: String? {
        let target = effectivePreferred
        guard ["doubao", "deepseek"].contains(target),
              !hub.agentUsage.contains(where: { AgentProviderUsage.matchesProviderID($0.id, query: target) }) else { return nil }
        return target
    }

    private var quotaDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let provider = unavailableQuotaProvider {
                HarborLabel(provider == "deepseek" ? "暂无 DeepSeek 余额" : "暂无豆包余量",
                      systemImage: "gauge.with.dots.needle.0percent")
                    .harborFont(12, weight: .semibold)
                if provider == "deepseek" {
                    Text(deepSeek.status).font(.caption).foregroundStyle(.secondary)
                    Button("打开 Agent 设置", action: openSettings)
                        .buttonStyle(NotchControlStyle()).font(.caption)
                    if deepSeek.hasKey {
                        Button("重新查询") { deepSeek.restart() }
                            .buttonStyle(NotchControlStyle()).font(.caption)
                    }
                } else {
                    Button {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.bot.pc.doubao") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        HarborLabel("打开豆包查看额度", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(NotchControlStyle())
                    .font(.caption)
                }
            } else {
                switch selection {
                case .provider(let provider):
                    providerContent(provider, now: Date().timeIntervalSince1970)
                case .replyAPI(let today):
                    apiContent(today)
                case .unavailable:
                    Text("暂无用量").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .harborMenuCard()
        .accessibilityIdentifier("menu-quota-detail")
    }

    private func cycleIcon(_ window: AgentUsageWindow) -> String {
        (window.windowMinutes ?? 0) >= 1440 ? "calendar" : "clock"
    }

    private var sourceName: String {
        switch unavailableQuotaProvider {
        case "gemini": return "Gemini"
        case "doubao": return "豆包"
        case "deepseek": return "DeepSeek"
        default: break
        }
        return switch selection {
        case .provider(let provider): provider.name
        case .replyAPI: AgentUsageSelection.replyAPIName
        case .unavailable: "Agent 用量"
        }
    }

    private func shortTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInTomorrow(date) {
            return "明天 " + date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private func sortedWindows(_ provider: AgentProviderUsage) -> [AgentUsageWindow] {
        let periods = [AgentQuotaRings.outerMinutes, AgentQuotaRings.innerMinutes]
        return provider.windows.sorted { lhs, rhs in
            if provider.isGeminiDualPool {
                let lhsClaude = AgentProviderUsage.isClaudeGPTWindow(lhs) ? 1 : 0
                let rhsClaude = AgentProviderUsage.isClaudeGPTWindow(rhs) ? 1 : 0
                if lhsClaude != rhsClaude { return lhsClaude < rhsClaude }
            }
            return (periods.firstIndex(of: lhs.windowMinutes ?? 0) ?? periods.count)
                < (periods.firstIndex(of: rhs.windowMinutes ?? 0) ?? periods.count)
        }
    }

    private func windowDisplayTitle(_ window: AgentUsageWindow, provider: AgentProviderUsage) -> String {
        guard provider.isGeminiDualPool else { return window.cycle }
        let poolPrefix = AgentProviderUsage.isClaudeGPTWindow(window) ? "Claude/GPT · " : "Gemini · "
        if let label = window.label, !label.isEmpty {
            let lower = label.lowercased()
            if lower.contains("gemini") || lower.contains("claude") || lower.contains("gpt") {
                return label
            }
        }
        return poolPrefix + window.cycle
    }

    private func providerContent(_ provider: AgentProviderUsage, now: Double) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if provider.isGeminiDualPool {
                geminiDualArcSummaryView(provider, now: now)
                Divider()
                if provider.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("外圈 5h · 内圈每周（优弧 Gemini / 劣弧 Claude & GPT）")
                            .harborFont(10.5, weight: .medium)
                            .foregroundStyle(.secondary)
                        Text("尚未读取到 CodexBar 的 Gemini / Antigravity 实时余量，请在 CodexBar 中启用并登录对应账号。")
                            .harborFont(10.5)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.steipete.codexbar") {
                                Button {
                                    NSWorkspace.shared.open(appURL)
                                } label: {
                                    HarborLabel("打开 CodexBar", systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(NotchControlStyle())
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            }
                            if let url = URL(string: "https://gemini.google.com/usage") {
                                Link("Gemini 用量页", destination: url)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }
            ForEach(Array(sortedWindows(provider).enumerated()), id: \.offset) { index, window in
                if index > 0 { Divider() }
                quotaRow(window, provider: provider, now: now)
            }
            if provider.id == "deepseek", deepSeek.status != "已更新" {
                Text(deepSeek.status).font(.caption).foregroundStyle(.secondary)
            }
            if let bill = provider.billing {
                if let balance = bill.balance {
                    HStack(alignment: .center, spacing: 9) {
                        HarborIcon(systemName: "creditcard")
                            .harborFont(15, weight: .medium)
                            .frame(width: 30, height: 30)
                            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("账户余额").harborFont(10, weight: .medium).foregroundStyle(.secondary)
                            Text(AgentUsageSelection.amount(balance, bill.currencyCode))
                                .harborFont(16, weight: .semibold, design: .rounded).monospacedDigit()
                        }
                        Spacer(minLength: 0)
                    }
                }
                if let used = bill.used { row("计费用量", AgentUsageSelection.amount(used, bill.currencyCode)) }
                if let limit = bill.limit, limit > 0 { row("预算", AgentUsageSelection.amount(limit, bill.currencyCode)) }
            }
            if let tokens = provider.localTokens30Days {
                row("本机近 30 天", "\(tokens.formatted()) Tokens")
            }
        }
        .help("用量更新 · " + Date(timeIntervalSince1970: provider.updatedAt).formatted(date: .abbreviated, time: .shortened))
    }

    private func quotaRow(_ window: AgentUsageWindow, provider: AgentProviderUsage, now: Double) -> some View {
        let current = provider.isCurrent(window, at: now)
        let reset = window.resetsAt.map { Date(timeIntervalSince1970: $0) }
        let recovery = reset.map { date in
            if date.timeIntervalSince1970 <= now { return "等待新额度" }
            return shortTime(date)
        } ?? (window.usedPercent == 0 ? "满额待命" : "未知")
        let forecast: String = switch provider.exhaustion(for: window, at: now) {
        case .depleted: "已用完"
        case .beforeReset(let date): shortTime(date)
        case .lastsUntilReset: "可用至恢复"
        case .unavailable: "—"
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                HarborLabel(windowDisplayTitle(window, provider: provider), systemImage: cycleIcon(window)).font(.callout.weight(.medium))
                Spacer(minLength: 6)
                if current {
                    Text("\(Int(window.remaining))%").harborFont(15, weight: .semibold, design: .rounded)
                        .monospacedDigit()
                        .accessibilityLabel("剩余 \(Int(window.remaining))%")
                } else {
                    Text("等待更新").font(.caption).foregroundStyle(.secondary)
                }
            }
            quotaTrack(remaining: current ? window.remaining : 0, height: 4)
            HStack(spacing: 8) {
                HarborLabel(recovery, systemImage: "arrow.clockwise")
                    .help("额度恢复时间")
                    .accessibilityLabel("恢复时间 " + recovery)
                Spacer(minLength: 0)
                HarborLabel(forecast, systemImage: "hourglass")
                    .help("预计用完时间")
                    .accessibilityLabel("预计用完 " + forecast)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
    }

    private func quotaTrack(remaining: Double, height: CGFloat) -> some View {
        GeometryReader { geometry in
            Capsule().fill(.primary.opacity(0.10))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.accentColor)
                        .frame(width: geometry.size.width * min(1, max(0, remaining / 100)))
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func apiContent(_ today: AgentAPIUsageLedger.DailyUsage?) -> some View {
        if let today {
            row("今日成功请求", "\(today.requests) 次")
            if today.requestsWithTokens > 0 {
                row("已报告的 Token", today.tokens.formatted())
            }
            row("返回 Token 数的请求", "\(today.requestsWithTokens) 次")
        } else {
            Text("暂无请求记录").foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private struct GeminiDualArcGauge: View {
    let levels: AgentProviderUsage.GeminiDualArcLevels

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outerR = min(size.width, size.height) * 0.43
            let innerR = min(size.width, size.height) * 0.25

            // Outer concentric ring (5h / primary): 214° Major Arc (Gemini) + 104° Minor Arc (Claude/GPT)
            drawArc(in: &context, center: center, radius: outerR, lineWidth: 3.0,
                    startDeg: -79, spanDeg: 214, remaining: levels.outerMajorGemini, tint: .cyan)
            drawArc(in: &context, center: center, radius: outerR, lineWidth: 3.0,
                    startDeg: 157, spanDeg: 104, remaining: levels.outerMinorClaudeGPT, tint: .orange)

            // Inner concentric ring (weekly / secondary): 202° Major Arc (Gemini) + 98° Minor Arc (Claude/GPT)
            drawArc(in: &context, center: center, radius: innerR, lineWidth: 2.7,
                    startDeg: -75, spanDeg: 202, remaining: levels.innerMajorGemini, tint: .cyan)
            drawArc(in: &context, center: center, radius: innerR, lineWidth: 2.7,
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

    var body: some View {
        if sample == nil && measured {
            HarborLabel("暂无功率", systemImage: "bolt.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 0) {
                metric(icon: "MenuPowerInput", title: "输入", detail: "充电器输入", watts: sample?.adapter)
                Divider().frame(height: 23)
                metric(icon: "MenuPowerBattery", title: batteryTitle, detail: batteryTitle, watts: sample?.battery.map(abs))
                Divider().frame(height: 23)
                metric(icon: "MenuPowerLoad", title: "整机", detail: "整机功耗", watts: sample?.system)
            }
        }
    }

    private var batteryTitle: LocalizedStringKey {
        guard let watts = sample?.battery else { return "电池" }
        if abs(watts) < 0.05 { return "待机" }
        return watts > 0 ? "充电" : "供电"
    }

    private func metric(icon: String, title: LocalizedStringKey, detail: LocalizedStringKey, watts: Double?) -> some View {
        VStack(spacing: 3) {
            Image(icon).resizable().frame(width: 19, height: 19).harborIconMotion(icon)
                .foregroundStyle(.primary).accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(watts?.formatted(.number.precision(.fractionLength(1))) ?? "—")
                    .harborFont(15, weight: .semibold, design: .rounded)
                    .monospacedDigit()
                if watts != nil {
                    Text("W").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .help(Text(detail) + (sample?.isLive == false ? Text(" · 系统采样") : Text("")))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(detail))
        .accessibilityValue(watts.map { $0.formatted(.number.precision(.fractionLength(1))) + " W" } ?? "—")
    }
}

/// One line of live hardware numbers for the overview page.
///
/// The overview has one job: answer "is the machine busy right now". A full
/// ring grid would turn it into the 功率 page, so the numbers stay in a single
/// compact row with a dot per metric, and the detail lives one click away.
/// Compact per-metric menu-bar readouts follow Stats (exelban/stats, MIT).
private struct MenuVitalsLine: View {
    @ObservedObject private var monitor = HarborHardwareMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let openDetail: () -> Void

    var body: some View {
        let sample = monitor.sample
        let cpu = percent(sample?.cpu)
        let gpu = percent(sample?.gpu)
        let memoryValue = memory(sample)
        Button(action: openDetail) {
            HStack(spacing: 2) {
                reading("CPU", value: cpu, tint: HarborMetricTint.cpu)
                reading("GPU", value: gpu, tint: HarborMetricTint.gpu)
                reading("内存", value: memoryValue, tint: HarborMetricTint.memory)
                HarborIcon(systemName: "chevron.right")
                    .harborFont(8, weight: .semibold)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .help("CPU、GPU、内存与温度的详情在功率页")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("硬件概览")
        .accessibilityValue("CPU \(cpu)，GPU \(gpu)，内存 \(memoryValue)")
        .accessibilityHint("打开功率页")
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func reading(_ title: LocalizedStringKey, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 4.5, height: 4.5)
                .accessibilityHidden(true)
            Text(title)
                .harborFont(9.5, weight: .medium, relativeTo: .caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .harborFont(11, weight: .semibold, relativeTo: .caption, design: .rounded)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : HarborMotion.quick, value: value)
        }
        .lineLimit(1)
        .fixedSize()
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

/// `NSWorkspace.icon(forFile:)` hits the disk and the IconServices cache on
/// every call, and the ranking redraws every time a sample lands. One lookup per
/// bundle is enough for the life of the panel.
@MainActor
enum AppIconCache {
    private static var storage: [String: NSImage] = [:]

    static func icon(for path: String) -> NSImage {
        if let cached = storage[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        storage[path] = image
        return image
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

    /// Sampling only matters while the memory card is on screen. It used to run
    /// from launch at 1 Hz, publishing to every observer forever.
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
        /// Shares since the previous pass. Optional so an older helper that
        /// predates these fields still decodes.
        var cpu: Double?
        var gpu: Double?

        private enum CodingKeys: String, CodingKey { case path, bytes, cpu, gpu }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            bytes = try container.decode(UInt64.self, forKey: .bytes)
            cpu = try container.decodeIfPresent(Double.self, forKey: .cpu)
            gpu = try container.decodeIfPresent(Double.self, forKey: .gpu)
        }

        /// One number for the row: a bundle that leans on Metal costs real watts
        /// while its CPU time sits near zero, so both are counted.
        var load: Double { (cpu ?? 0) + (gpu ?? 0) }
    }

    let readApps: () async -> Data
    @ObservedObject private var monitor = MenuMemoryMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var apps: [AppUsage] = []
    @State private var measuredApps = false
    @AppStorage("menuRankExpanded") private var rankExpanded = false
    /// Five rows answer "who is heavy right now"; the rest is a detail the user
    /// asks for once and then expects to stay asked.
    private var visibleApps: [AppUsage] {
        rankExpanded ? Array(apps.prefix(10)) : Array(apps.prefix(5))
    }
    private var points: [MenuMemorySnapshot] { monitor.points }
    private var motion: Animation? { reduceMotion ? nil : .smooth(duration: 0.26) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HarborLabel("内存", systemImage: "memorychip").font(.callout.weight(.semibold))
                Spacer()
            }
            if let current = points.last {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(format(current.used)) GB")
                        .harborFont(22, weight: .semibold, design: .rounded)
                        .monospacedDigit()
                        // numericText rolls force the whole glass layer to
                        // repaint at 60 Hz; a 1 s value can just snap.
                        .animation(motion, value: current.used)
                    Text("/ \(format(current.total)) GB").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("近 60 秒").font(.caption2).foregroundStyle(.secondary)
                }
                chart(current)
                    .frame(height: 39)
                    // The area fill is drawn against the plot rect, not the
                    // 39 pt slot, and without this it ran down behind the
                    // ranking rows below.
                    .clipped()
                    .accessibilityLabel("最近 60 秒内存趋势")
            } else {
                Text("暂无内存读数").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack(spacing: 4) {
                Text("占用排行").font(.caption.weight(.semibold))
                Spacer()
                Text("物理内存").font(.caption2).foregroundStyle(.secondary)
                if apps.count > 5 {
                    Button {
                        harborAnimate(HarborMotion.snappy) { rankExpanded.toggle() }
                    } label: {
                        HarborIcon(systemName: rankExpanded ? "chevron.up" : "chevron.down")
                            .harborFont(9, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .frame(width: 15, height: 13)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NotchControlStyle())
                    .help(rankExpanded ? "收起" : "显示前 10 名")
                    .accessibilityLabel(rankExpanded ? "收起排行" : "展开排行")
                    .accessibilityIdentifier("menu-rank-expand")
                }
            }
            if apps.isEmpty {
                Text(measuredApps ? "暂无应用读数" : "正在读取…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(visibleApps) { app in
                appRow(app)
            }
            .animation(motion, value: visibleApps)
        }
        .padding(9)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("menu-memory-trend")
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
        .task {
            while !Task.isCancelled {
                let data = await readApps()
                guard !Task.isCancelled else { return }
                if let rows = try? JSONDecoder().decode([AppUsage].self, from: data), rows != apps {
                    apps = rows
                }
                measuredApps = true
                do { try await Task.sleep(for: .seconds(2)) }
                catch { break }
            }
        }
    }

    private func appRow(_ app: AppUsage) -> some View {
        let bundle = Bundle(path: app.path)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent
        let capacity = max(1, apps.first?.bytes ?? 1)
        let ratio = min(1, Double(app.bytes) / Double(capacity))
        return HStack(spacing: 6) {
            Image(nsImage: AppIconCache.icon(for: app.path))
                .resizable().frame(width: 16, height: 16).accessibilityHidden(true)
            Text(verbatim: name).harborFont(11, weight: .medium).lineLimit(1)
            Spacer(minLength: 0)
            // Always shown: a row of pure memory numbers cannot tell a settled
            // app from one that is quietly burning a core, and hiding the chip
            // below 1% made the whole metric look absent.
            Text(app.load.formatted(.percent.precision(.fractionLength(app.load < 0.01 ? 1 : 0))))
                .harborFont(9, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .foregroundStyle(app.load >= 0.5 ? Color.orange : .secondary)
                .frame(minWidth: 27, alignment: .trailing)
                // numericText rolls force the whole glass layer to
                // repaint at 60 Hz; a 1 s value can just snap.
                .help("最近一次采样的处理器与图形占用")
                .accessibilityLabel("处理器与图形占用")
            Capsule().fill(.primary.opacity(0.08))
                .overlay(alignment: .leading) {
                    Capsule().fill(.blue.opacity(0.65)).frame(width: 38 * ratio)
                }
                .frame(width: 38, height: 3)
                .accessibilityHidden(true)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: app.bytes), countStyle: .memory))
                .font(.caption2.weight(.semibold)).monospacedDigit()
                // numericText rolls force the whole glass layer to
                // repaint at 60 Hz; a 1 s value can just snap.
                .frame(minWidth: 43, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func chart(_ current: MenuMemorySnapshot) -> some View {
        let tint = Color.blue
        return Chart {
            ForEach(points) { point in
                AreaMark(x: .value("时间", point.date), y: .value("已用", point.used))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(.linearGradient(colors: [tint.opacity(0.32), tint.opacity(0.02)],
                                                     startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("时间", point.date), y: .value("已用", point.used))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
            PointMark(x: .value("时间", current.date), y: .value("已用", current.used))
                .foregroundStyle(tint)
                .symbolSize(21)
        }
        .chartXScale(domain: current.date.addingTimeInterval(-MenuMemoryMonitor.history)...current.date.addingTimeInterval(1))
        // Against 0…total a settled machine draws a solid 39 pt slab of blue
        // that hides the only thing a sparkline is for. Zoom to the data.
        .chartYScale(domain: Self.band(for: points))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
    }

    static func band(for points: [MenuMemorySnapshot]) -> ClosedRange<Double> {
        let values = points.map(\.used)
        guard let low = values.min(), let high = values.max() else { return 0...1 }
        let pad = max(0.4 * 1_073_741_824, (high - low) * 0.5)
        return max(0, low - pad)...(high + pad)
    }

    private func format(_ bytes: Double) -> String {
        (bytes / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))
    }
}
