import SwiftUI

/// 设置 → 智能助手 里的「Agent 额度与账号」统一管理区：
/// 支持添加/移除市面上主流 Agent 与自定义 OpenAI 兼容平台、调整排序、本机安装扫描、
/// 手动设定会员卡套餐方案，以及按平台保存 API 密钥并查询余额（DeepSeek 直接复用 DeepSeekBalanceStore）。
struct AgentQuotaSettingsSection: View {
    @AppStorage(AgentQuotaPreferences.key) private var enabledAgentsRaw = AgentQuotaPreferences.defaultIDs.joined(separator: ",")
    @ObservedObject private var accountStore = AgentQuotaAccountStore.shared
    @ObservedObject private var deepSeekBalance = DeepSeekBalanceStore.shared
    @ObservedObject private var hub = UnifiedActivities.shared

    @State private var showAddSheet = false
    @State private var expandedIDs: Set<String> = []
    @State private var keyDrafts: [String: String] = [:]
    @State private var saveMessages: [String: String] = [:]
    @State private var manualPlans: [String: String] = (
        UserDefaults.standard.dictionary(forKey: "notchHarbor.manualProviderPlans") as? [String: String]
    ) ?? [:]

    private var enabledIDs: [String] {
        AgentQuotaPreferences.enabledIDs(from: enabledAgentsRaw)
    }

    private var layoutModeHint: String {
        switch enabledIDs.count {
        case ...4: "完整胶囊模式（图标 + 短名，最少 \(AgentQuotaPreferences.minimumCount) 个）"
        case 5...6: "Dock 放大模式（悬浮放大并显示名称）"
        default: "Dock 放大 + 快捷跳转模式"
        }
    }

    private var unaddedDetectedIDs: [String] {
        let current = Set(enabledIDs)
        return AgentQuotaCatalog.all
            .map(\.id)
            .filter { accountStore.detectedLocalIDs.contains($0) && !current.contains($0) }
    }

    var body: some View {
        Section("Agent 额度与账号") {
            HStack(spacing: 8) {
                Button {
                    showAddSheet = true
                } label: {
                    HarborLabel("添加 Agent", systemImage: "plus")
                }
                .buttonStyle(HarborSystemButtonStyle(.prominent))
                .controlSize(.small)

                Button {
                    accountStore.scanLocalAgents(silent: false)
                } label: {
                    HarborLabel("扫描本机", systemImage: "magnifyingglass")
                }
                .buttonStyle(HarborSystemButtonStyle(.bordered))
                .controlSize(.small)

                Button {
                    accountStore.refreshAllEnabled()
                } label: {
                    HarborLabel("刷新余额", systemImage: "arrow.clockwise")
                }
                .buttonStyle(HarborSystemButtonStyle(.bordered))
                .controlSize(.small)

                Spacer()

                Text("已启用 \(enabledIDs.count) 个")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if let summary = accountStore.lastScanSummary {
                HStack(spacing: 8) {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !unaddedDetectedIDs.isEmpty {
                        Button("一键添加 (\(unaddedDetectedIDs.count))") {
                            var next = enabledIDs
                            for id in unaddedDetectedIDs where !next.contains(id) {
                                next.append(id)
                            }
                            updateEnabledIDs(next)
                        }
                        .buttonStyle(HarborSystemButtonStyle(.bordered))
                        .controlSize(.mini)
                    }
                }
            }

            ForEach(Array(enabledIDs.enumerated()), id: \.element) { index, agentID in
                agentRow(id: agentID, index: index, total: enabledIDs.count)
            }

            HStack {
                Text("当前排版：\(layoutModeHint) · 额度页顶部图标也支持长按拖动换序")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if enabledIDs != AgentQuotaPreferences.defaultIDs {
                    Button("恢复默认 4 个") {
                        updateEnabledIDs(AgentQuotaPreferences.defaultIDs)
                    }
                    .buttonStyle(HarborSystemButtonStyle(.bordered))
                    .controlSize(.mini)
                }
            }
        }
        .onAppear {
            if AgentQuotaPreferences.pendingOpenAddSheet {
                AgentQuotaPreferences.pendingOpenAddSheet = false
                DispatchQueue.main.async {
                    showAddSheet = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAgentQuotaAddSheet)) { _ in
            AgentQuotaPreferences.pendingOpenAddSheet = false
            showAddSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let latest = (UserDefaults.standard.dictionary(forKey: "notchHarbor.manualProviderPlans") as? [String: String]) ?? [:]
            if latest != manualPlans {
                manualPlans = latest
            }
        }
        .sheet(isPresented: $showAddSheet) {
            AgentQuotaCatalogPickerSheet(
                enabledIDs: enabledIDs,
                onToggle: { id, enabled in
                    var next = enabledIDs
                    if enabled {
                        if !next.contains(id) { next.append(id) }
                    } else {
                        guard next.count > AgentQuotaPreferences.minimumCount else { return }
                        next.removeAll { $0 == id }
                    }
                    updateEnabledIDs(next)
                },
                onAddCustom: { name, short, baseURL in
                    if let created = accountStore.addCustomAgent(name: name, short: short, baseURL: baseURL) {
                        var next = enabledIDs
                        if !next.contains(created.id) { next.append(created.id) }
                        updateEnabledIDs(next)
                        expandedIDs.insert(created.id)
                    }
                }
            )
        }
    }

    @ViewBuilder
    private func agentRow(id: String, index: Int, total: Int) -> some View {
        let isExpanded = Binding<Bool>(
            get: { expandedIDs.contains(id) },
            set: { open in
                if open { expandedIDs.insert(id) } else { expandedIDs.remove(id) }
            }
        )
        let title = accountStore.displayName(for: id)
        let category = accountStore.customAgent(for: id) != nil ? "自定义 API" : AgentQuotaCatalog.categoryTitle(for: id)
        let badge = statusText(for: id)
        let planLabel = resolvedPlanLabel(for: id)

        DisclosureGroup(isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                // 套餐方案（同步影响额度页 3D 会员卡外观与等级）
                HStack(spacing: 8) {
                    Text("会员卡方案")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("会员卡方案", selection: planBinding(for: id)) {
                        Text("自动识别").tag("")
                        ForEach(planOptions(for: id), id: \.self) { option in
                            Text(option).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 140)
                }

                // API 密钥配置（支持余额/连通性查询的平台）
                if accountStore.supportsAPIKey(for: id) {
                    apiKeyEditor(for: id, title: title)
                } else {
                    Text("订阅或桌面客户端 Agent：额度与会员卡自动同步，也可在上方手动切换会员卡方案。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let custom = accountStore.customAgent(for: id) {
                    HStack {
                        Text("接口地址：\(custom.baseURL)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("彻底删除平台", role: .destructive) {
                            accountStore.removeCustomAgent(id: id)
                            var next = enabledIDs
                            next.removeAll { $0 == id }
                            for fallback in AgentQuotaPreferences.defaultIDs where next.count < AgentQuotaPreferences.minimumCount {
                                if !next.contains(fallback) { next.append(fallback) }
                            }
                            updateEnabledIDs(next)
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 2)
        } label: {
            HStack(spacing: 8) {
                QuotaBrandCircleBadge(id: id, size: 22)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.body.weight(.medium))
                        Text(category)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                        if let planLabel, !planLabel.isEmpty {
                            Text(planLabel)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                    if let badge {
                        Text(badge)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 6)
                HStack(spacing: 2) {
                    Button {
                        moveAgent(from: index, offset: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)
                    .help("上移")

                    Button {
                        moveAgent(from: index, offset: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(index >= total - 1)
                    .help("下移")

                    Button {
                        removeAgent(id: id)
                    } label: {
                        Image(systemName: "minus.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(total <= AgentQuotaPreferences.minimumCount)
                    .help(total <= AgentQuotaPreferences.minimumCount ? "额度页最少保留 \(AgentQuotaPreferences.minimumCount) 个 Agent" : "从额度页移除")
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func apiKeyEditor(for id: String, title: String) -> some View {
        let lower = id.lowercased()
        let hasKey = lower == "deepseek" ? deepSeekBalance.hasKey : accountStore.hasKey(for: lower)
        let draftBinding = Binding<String>(
            get: { keyDrafts[lower] ?? "" },
            set: { keyDrafts[lower] = $0 }
        )
        let currentStatus: String = {
            if let msg = saveMessages[lower] { return msg }
            if lower == "deepseek" { return deepSeekBalance.status }
            if accountStore.refreshingIDs.contains(lower) { return "正在查询..." }
            if let r = accountStore.readings[lower] {
                if let bal = r.balance {
                    return "可用余额 \(AgentUsageSelection.amount(bal, r.currencyCode)) · \(r.statusText)"
                }
                return r.statusText
            }
            return hasKey ? "已保存密钥，可点击立即刷新" : "配置 API 密钥后可查询余额或校验连通性"
        }()

        VStack(alignment: .leading, spacing: 6) {
            SecureField(
                "\(title) API 密钥",
                text: draftBinding,
                prompt: Text(hasKey ? "已保存，输入新密钥可替换" : "输入 \(title) API 密钥")
            )
            HStack(spacing: 6) {
                Button("保存并查询") {
                    let raw = keyDrafts[lower] ?? ""
                    if accountStore.saveKey(raw, for: lower) {
                        keyDrafts[lower] = ""
                        saveMessages[lower] = nil
                    } else {
                        saveMessages[lower] = "无法保存密钥，请检查磁盘权限"
                    }
                }
                .disabled((keyDrafts[lower] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .controlSize(.small)

                if hasKey {
                    Button("删除密钥", role: .destructive) {
                        if accountStore.removeKey(for: lower) {
                            saveMessages[lower] = "密钥已删除"
                        } else {
                            saveMessages[lower] = "删除密钥失败"
                        }
                    }
                    .controlSize(.small)

                    Button("立即刷新") {
                        saveMessages[lower] = nil
                        Task { await accountStore.refresh(id: lower) }
                    }
                    .controlSize(.small)
                }

                Spacer()
                Text(currentStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func resolvedPlanLabel(for id: String) -> String? {
        if let live = hub.agentUsage.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: id) }),
           let plan = live.planName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plan.isEmpty {
            return plan
        }
        if let manual = manualPlans[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !manual.isEmpty {
            return manual
        }
        let canonical = AgentQuotaCatalog.canonicalID(for: id)
        if let canonicalManual = manualPlans[canonical]?.trimmingCharacters(in: .whitespacesAndNewlines), !canonicalManual.isEmpty {
            return canonicalManual
        }
        if canonical == "deepseek" || accountStore.hasKey(for: id) {
            return "API"
        }
        return nil
    }

    private func statusText(for id: String) -> String? {
        let lower = id.lowercased()
        if lower == "deepseek" {
            if let bill = deepSeekBalance.snapshot?.billing, let bal = bill.balance {
                return "余额 \(AgentUsageSelection.amount(bal, bill.currencyCode))"
            }
            return deepSeekBalance.hasKey ? deepSeekBalance.status : "未配置密钥"
        }
        return accountStore.statusBadgeText(for: lower)
    }

    private func planOptions(for id: String) -> [String] {
        switch AgentQuotaCatalog.canonicalID(for: id) {
        case "codex": return ["Free", "Plus", "Team", "Pro", "API"]
        case "claude": return ["Free", "Pro", "Max 5x", "Max 20x", "API"]
        case "antigravity", "gemini": return ["Free", "AI Pro", "AI Ultra", "API"]
        case "deepseek", "openrouter", "minimax", "mistral": return ["Free", "API", "Enterprise"]
        case "kimi", "qwen-cloud", "glm", "seed": return ["Free", "Pro", "API"]
        case "grok": return ["Free", "SuperGrok", "API"]
        case "cursor": return ["Free", "Pro", "Pro+", "Ultra"]
        case "copilot": return ["Free", "Pro", "Pro+", "Business"]
        case "windsurf": return ["Free", "Pro", "Teams", "Enterprise"]
        case "cline": return ["BYOK", "API", "Team"]
        default: return ["Free", "API", "Pro", "Max"]
        }
    }

    private func planBinding(for id: String) -> Binding<String> {
        Binding<String>(
            get: { manualPlans[id] ?? "" },
            set: { newValue in
                if newValue.isEmpty {
                    manualPlans.removeValue(forKey: id)
                } else {
                    manualPlans[id] = newValue
                }
                UserDefaults.standard.set(manualPlans, forKey: "notchHarbor.manualProviderPlans")
            }
        )
    }

    private func updateEnabledIDs(_ ids: [String]) {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        let final = unique.isEmpty ? AgentQuotaPreferences.defaultIDs : unique
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            enabledAgentsRaw = final.joined(separator: ",")
            AgentQuotaPreferences.setIDs(final)
        }
    }

    private func moveAgent(from index: Int, offset: Int) {
        var list = enabledIDs
        let target = index + offset
        guard list.indices.contains(index), list.indices.contains(target) else { return }
        list.swapAt(index, target)
        updateEnabledIDs(list)
    }

    private func removeAgent(id: String) {
        var list = enabledIDs
        guard list.count > AgentQuotaPreferences.minimumCount else { return }
        list.removeAll { $0 == id }
        guard list.count >= AgentQuotaPreferences.minimumCount else { return }
        updateEnabledIDs(list)
    }
}

/// 紧凑圆形品牌徽标（用于设置页列表与添加弹窗）。
private struct AgentQuotaSettingsBadge: View {
    let id: String
    let short: String

    private var tint: Color {
        switch id.lowercased() {
        case "codex", "openai", "gpt": return Color(red: 0.16, green: 0.18, blue: 0.22)
        case "antigravity": return Color(red: 0.46, green: 0.30, blue: 0.96)
        case "gemini": return Color(red: 0.16, green: 0.48, blue: 0.96)
        case "claude": return Color(red: 0.84, green: 0.43, blue: 0.28)
        case "deepseek": return Color(red: 0.12, green: 0.34, blue: 0.90)
        case "cursor": return Color(red: 0.22, green: 0.26, blue: 0.34)
        case "copilot": return Color(red: 0.16, green: 0.45, blue: 0.88)
        case "windsurf": return Color(red: 0.06, green: 0.62, blue: 0.54)
        case "cline": return Color(red: 0.38, green: 0.32, blue: 0.88)
        case "qwen-cloud": return Color(red: 0.38, green: 0.28, blue: 0.92)
        case "kimi": return Color(red: 0.10, green: 0.46, blue: 0.92)
        case "openrouter": return Color(red: 0.40, green: 0.36, blue: 0.94)
        case "grok": return Color(red: 0.18, green: 0.20, blue: 0.24)
        case "minimax": return Color(red: 0.86, green: 0.28, blue: 0.42)
        case "doubao": return Color(red: 0.18, green: 0.50, blue: 0.96)
        case "mistral": return Color(red: 0.92, green: 0.44, blue: 0.14)
        default: return Color(red: 0.22, green: 0.44, blue: 0.78)
        }
    }

    var body: some View {
        // 直接复用额度页的品牌圆标：有官方图标就画图标，没有就退回首字母，
        // 白底黑字在暗色设置页里也不会像原来那样几乎看不见。
        QuotaBrandCircleBadge(id: id, size: 24)
    }
}

/// 添加 Agent 弹窗：支持搜索、按分类筛选主流 Agent，以及创建自定义 OpenAI 兼容平台。
private struct AgentQuotaCatalogPickerSheet: View {
    let enabledIDs: [String]
    let onToggle: (String, Bool) -> Void
    let onAddCustom: (String, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var accountStore = AgentQuotaAccountStore.shared

    @State private var searchText = ""
    @State private var selectedCategory: AgentQuotaDescriptor.Category? = nil
    @State private var customName = ""
    @State private var customShort = ""
    @State private var customBaseURL = "https://api.openai.com/v1"

    private var filteredBuiltins: [AgentQuotaDescriptor] {
        AgentQuotaCatalog.all.filter { item in
            if let selectedCategory, item.category != selectedCategory {
                return false
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return item.name.lowercased().contains(q)
                || item.short.lowercased().contains(q)
                || item.id.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("添加 Agent 到额度页")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            TextField("搜索 Agent（如 Cursor、Trae、OpenCode、硅基流动、Kimi...）", text: $searchText)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 6) {
                categoryChip(title: "全部", category: nil)
                ForEach(AgentQuotaDescriptor.Category.allCases) { cat in
                    categoryChip(title: cat.title, category: cat)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(filteredBuiltins) { item in
                        let isEnabled = enabledIDs.contains(item.id)
                        let detected = accountStore.detectedLocalIDs.contains(item.id)
                        HStack(spacing: 10) {
                            QuotaBrandCircleBadge(id: item.id, size: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(item.name)
                                        .font(.body.weight(.medium))
                                    Text(item.short)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if detected {
                                        Text("本机已装")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green.opacity(0.14), in: Capsule())
                                    }
                                }
                                Text(item.category.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { isEnabled },
                                set: { onToggle(item.id, $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(isEnabled && enabledIDs.count <= AgentQuotaPreferences.minimumCount)
                            .help(isEnabled && enabledIDs.count <= AgentQuotaPreferences.minimumCount ? "额度页最少保留 \(AgentQuotaPreferences.minimumCount) 个 Agent" : (isEnabled ? "从额度页移除" : "添加到额度页"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    Divider().padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("自定义 OpenAI 兼容平台")
                            .font(.subheadline.weight(.semibold))
                        HStack(spacing: 8) {
                            TextField("平台名称（如 SiliconFlow）", text: $customName)
                                .textFieldStyle(.roundedBorder)
                            TextField("短名（如 SF）", text: $customShort)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 96)
                        }
                        HStack(spacing: 8) {
                            TextField("API Base URL", text: $customBaseURL)
                                .textFieldStyle(.roundedBorder)
                            Button("添加") {
                                onAddCustom(customName, customShort, customBaseURL)
                                customName = ""
                                customShort = ""
                                customBaseURL = "https://api.openai.com/v1"
                            }
                            .buttonStyle(HarborSystemButtonStyle(.prominent))
                            .disabled(customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .padding(18)
        .frame(width: 460, height: 500)
    }

    @ViewBuilder
    private func categoryChip(title: String, category: AgentQuotaDescriptor.Category?) -> some View {
        let selected = selectedCategory == category
        Button(title) {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                selectedCategory = category
            }
        }
        .buttonStyle(.plain)
        .font(.caption.weight(selected ? .semibold : .medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(selected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12))
        )
        .foregroundStyle(selected ? .primary : .secondary)
    }
}
