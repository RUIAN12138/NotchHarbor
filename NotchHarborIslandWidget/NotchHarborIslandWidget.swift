import ActivityKit
import AppKit
import SwiftUI
import WidgetKit

// MARK: - 图标加载与缓存（沙盒扩展包内 BrandIcons —— 已优先同步 Agent HUD 图标）

private enum HarborWidgetIconLoader {
    private static var cache: [NativeIslandAgentBrand: NSImage] = [:]
    private static let lock = NSLock()

    static func icon(for brand: NativeIslandAgentBrand) -> NSImage? {
        guard brand != .generic else { return nil }
        lock.lock()
        if let hit = cache[brand] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        var loaded: NSImage?
        if let url = Bundle.main.url(
            forResource: brand.iconFileName,
            withExtension: "png",
            subdirectory: "BrandIcons"
        ) {
            loaded = NSImage(contentsOf: url)
        }
        if loaded == nil, let res = Bundle.main.resourcePath {
            let direct = URL(fileURLWithPath: res)
                .appendingPathComponent("BrandIcons")
                .appendingPathComponent("\(brand.iconFileName).png")
            if FileManager.default.fileExists(atPath: direct.path) {
                loaded = NSImage(contentsOf: direct)
            }
        }
        if let img = loaded {
            lock.lock()
            cache[brand] = img
            lock.unlock()
        }
        return loaded
    }
}

// MARK: - Agent HUD 风格图标（白底圆牌 + 实时单/双池动态额度环 + 数字下标支持）

private struct AgentHUDQuotaAvatar: View {
    let brand: NativeIslandAgentBrand
    let quotaPrimary: Double?
    let quotaSecondary: Double?
    let urgency: NativeIslandUrgency
    var size: CGFloat = 19
    var subscriptNumber: Int = 0
    var highlighted: Bool = false

    private var ringLineWidth: CGFloat { max(1.5, size * 0.118) }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                quotaRingOverlay

                Circle()
                    .fill(Color.white)
                    .frame(width: size * 0.78, height: size * 0.78)
                    .shadow(color: .black.opacity(0.18), radius: 1, x: 0, y: 0.5)

                if let img = HarborWidgetIconLoader.icon(for: brand) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size * 0.56, height: size * 0.56)
                        .clipShape(Circle())
                } else {
                    Image(systemName: brand.taskSymbolName)
                        .font(.system(size: size * 0.44, weight: .bold))
                        .foregroundStyle(brand.brandColor)
                }

                if highlighted {
                    Circle()
                        .stroke(Color.white.opacity(0.65), lineWidth: 0.9)
                        .frame(width: size * 0.96, height: size * 0.96)
                }
            }
            .frame(width: size, height: size)

            if subscriptNumber > 1 {
                Text("\(subscriptNumber)")
                    .font(.system(size: max(7.5, size * 0.42), weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 2.5)
                    .frame(minWidth: max(10, size * 0.52), minHeight: max(10, size * 0.52))
                    .background(Color.black.opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.8))
                    .offset(x: 2.5, y: 2)
            }
        }
    }

    @ViewBuilder
    private var quotaRingOverlay: some View {
        if let q1 = quotaPrimary, let q2 = quotaSecondary {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: ringLineWidth)
                Circle()
                    .trim(from: 0, to: max(0.04, min(1, q1)) * 0.46)
                    .stroke(ringColor(for: q1), style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(98))
                Circle()
                    .trim(from: 0, to: max(0.04, min(1, q2)) * 0.46)
                    .stroke(ringColor(for: q2, isSecondary: true), style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-82))
            }
        } else if let q1 = quotaPrimary {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: ringLineWidth)
                Circle()
                    .trim(from: 0, to: max(0.04, min(1, q1)))
                    .stroke(ringColor(for: q1), style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        } else {
            Circle()
                .stroke(
                    (urgency.requiresIntervention ? urgency.tintColor : brand.brandColor).opacity(0.85),
                    lineWidth: ringLineWidth * 0.85
                )
        }
    }

    private func ringColor(for remaining: Double, isSecondary: Bool = false) -> Color {
        if remaining <= 0.16 { return Color(red: 0.96, green: 0.28, blue: 0.28) }
        if remaining <= 0.38 { return Color(red: 0.98, green: 0.68, blue: 0.16) }
        return isSecondary ? Color(red: 0.22, green: 0.78, blue: 0.98) : Color(red: 0.16, green: 0.84, blue: 0.46)
    }
}

// MARK: - 主徽标封装（Agent 使用 Agent HUD 额度图标；非 Agent 一律简约黑白）

private struct AgentHUDIconBadge: View {
    let state: NotchHarborIslandContentState
    var size: CGFloat = 19

    var body: some View {
        ZStack {
            if state.kind == .agent {
                AgentHUDQuotaAvatar(
                    brand: state.brand,
                    quotaPrimary: state.quotaPrimaryRemaining,
                    quotaSecondary: state.quotaSecondaryRemaining,
                    urgency: state.urgency,
                    size: size
                )
            } else {
                Circle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: size, height: size)
                    .overlay(
                        Circle().stroke(Color.white.opacity(0.24), lineWidth: 0.75)
                    )
                    .overlay(
                        Image(systemName: nonAgentSymbol)
                            .font(.system(size: size * 0.50, weight: .semibold))
                            .foregroundStyle(.white)
                    )
            }
        }
        .frame(width: size, height: size)
    }

    private var nonAgentSymbol: String {
        switch state.kind {
        case .shelf: return state.symbolName.isEmpty ? "tray.fill" : state.symbolName
        case .clipboard: return "doc.on.clipboard.fill"
        case .calendar: return "calendar"
        case .battery: return state.symbolName.isEmpty ? "bolt.fill" : state.symbolName
        case .headphones: return state.symbolName.isEmpty ? "airpodspro" : state.symbolName
        case .weather: return "exclamationmark.triangle.fill"
        case .hud: return state.symbolName.isEmpty ? "speaker.wave.2.fill" : state.symbolName
        case .music: return "music.note"
        case .idle: return "sparkles"
        case .agent: return state.brand.taskSymbolName
        }
    }
}

// MARK: - 统一 ThinkingOrbs 思考动画封装（全部 9 种设计）

private struct HarborOrbIndicator: View {
    let state: NotchHarborIslandContentState
    var size: CGFloat = 20

    var body: some View {
        let tint: Color = state.kind == .agent
            ? (state.urgency.requiresIntervention ? state.urgency.tintColor : state.brand.brandColor)
            : Color.white
        ThinkingOrbStaticView(
            design: state.orbDesign,
            size: size >= 40 ? .regular : .small,
            time: Double(state.animPhase) * 0.55 + 0.6,
            tint: tint,
            darkBackground: true,
            diameter: size
        )
    }
}

// MARK: - NotchHarbor 原生灵动岛 Widget（去重高可读 · 无时间 · 图标切换 Agent · 紧凑多 Agent 叠加/下标 · 非 Agent 全黑白）

#if DEBUG
private struct HarborIslandLayoutProbeKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct HarborIslandLayoutProbeModifier: ViewModifier {
    let name: String
    func body(content: Content) -> some View {
        content.background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: HarborIslandLayoutProbeKey.self,
                    value: [name: geometry.frame(in: .named("harborIslandLayoutAcceptance"))]
                )
            }
        }
    }
}
#endif

private extension View {
    @ViewBuilder
    func harborIslandLayoutProbe(_ name: String) -> some View {
        #if DEBUG
        modifier(HarborIslandLayoutProbeModifier(name: name))
        #else
        self
        #endif
    }
}

struct NotchHarborLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NotchHarborIslandAttributes.self) { context in
            HarborBannerCard(state: context.state)
                .widgetURL(deepLink(for: context.state))
        } dynamicIsland: { context in
            let s = context.state
            let accent = keylineAccent(for: s)

            return DynamicIsland {
                // 顶部左侧：单一品牌胶囊 / 多 Agent 图标切换栏
                DynamicIslandExpandedRegion(.leading) {
                    leadSwitcherHeader(s)
                        .harborIslandLayoutProbe("header")
                        .padding(.leading, 8)
                        .padding(.top, 6)
                }

                // 顶部右侧：唯一状态标识胶囊（思考动画/对勾 + 一眼看懂的清晰状态词）
                DynamicIslandExpandedRegion(.trailing) {
                    trailingStatusPill(s)
                        .harborIslandLayoutProbe("status")
                        .padding(.trailing, 8)
                        .padding(.top, 6)
                }

                // 下半区：共享固定行高，状态切换只替换内容，不改变岛体尺寸。
                DynamicIslandExpandedRegion(.bottom) {
                    expandedBottomContent(s)
                }
            } compactLeading: {
                // 紧凑态左侧：不同工具叠加，同一工具多会话数字下标
                compactLeadingAgents(s)
                    .padding(.leading, 2)
            } compactTrailing: {
                // 紧凑态右侧：Agent 思考动画 / 完成勾；剪贴板完成打勾；其他全黑白极简
                compactTrailingView(s)
                    .padding(.trailing, 2)
            } minimal: {
                AgentHUDIconBadge(state: s, size: 19)
            }
            .widgetURL(deepLink(for: s))
            .keylineTint(accent)
        }
    }

    private func expandedBottomContent(_ s: NotchHarborIslandContentState) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            // 主行：任务名称 + 当前工具/额度，不重复品牌与状态。
            HStack(alignment: .center, spacing: 10) {
                Text(s.title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .harborIslandLayoutProbe("title")

                Spacer(minLength: 8)

                middleRightContextPill(s)
                    .harborIslandLayoutProbe("context")
            }
            .frame(height: s.kind == .agent ? 26 : nil)

            if (s.kind == .battery || s.kind == .hud), let frac = s.progressFraction {
                progressBarRow(fraction: frac)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(s.subtitle)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(2)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if s.kind != .agent && !s.badgeValueText.isEmpty && s.kind != .clipboard {
                    Text(s.badgeValueText)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                }
            }
            .frame(height: s.kind == .agent ? 34 : nil, alignment: .topLeading)
            .harborIslandLayoutProbe("summary")

            // 审批与普通元信息使用同一固定高度，审批不会让岛体继续增高。
            Group {
                if s.kind == .agent && s.urgency == .approval,
                   let reqID = s.approvalRequestID, let sesID = s.approvalSessionID {
                    approvalActionRow(reqID: reqID, sesID: sesID, state: s)
                } else {
                    agentMetadataRow(s)
                }
            }
            .harborIslandLayoutProbe("footer")
        }
        .frame(minWidth: 360, maxWidth: .infinity, alignment: .topLeading)
        .padding(.horizontal, 14)
        .padding(.top, 7)
        .padding(.bottom, 10)
        .harborIslandLayoutProbe("bottom")
    }

    // MARK: - 紧凑态左侧（不同 Agent 工具叠加，同一 Agent 工具数字下标）

    @ViewBuilder
    private func compactLeadingAgents(_ s: NotchHarborIslandContentState) -> some View {
        if s.kind == .agent && !s.agentBrandGroups.isEmpty {
            let groups = s.agentBrandGroups
            if groups.count == 1, let only = groups.first {
                AgentHUDQuotaAvatar(
                    brand: only.brand,
                    quotaPrimary: only.quotaPrimaryRemaining,
                    quotaSecondary: only.quotaSecondaryRemaining,
                    urgency: only.urgency,
                    size: 19,
                    subscriptNumber: only.sessionCount > 1 ? only.sessionCount : 0
                )
            } else {
                HStack(spacing: -6) {
                    ForEach(Array(groups.prefix(3).enumerated()), id: \.element.id) { idx, group in
                        AgentHUDQuotaAvatar(
                            brand: group.brand,
                            quotaPrimary: group.quotaPrimaryRemaining,
                            quotaSecondary: group.quotaSecondaryRemaining,
                            urgency: group.urgency,
                            size: idx == 0 ? 19 : 16,
                            subscriptNumber: group.sessionCount > 1 ? group.sessionCount : 0
                        )
                        .overlay(
                            Circle()
                                .stroke(Color.black, lineWidth: idx == 0 ? 0 : 1.2)
                        )
                        .zIndex(Double(10 - idx))
                    }
                }
            }
        } else {
            AgentHUDIconBadge(state: s, size: 19)
        }
    }

    // MARK: - 紧凑态右侧（ThinkingOrb 动画 / 打勾 / 简约黑白）

    @ViewBuilder
    private func compactTrailingView(_ s: NotchHarborIslandContentState) -> some View {
        switch s.kind {
        case .agent:
            if s.urgency.isBusy || s.urgency.requiresIntervention {
                HarborOrbIndicator(state: s, size: 20)
            } else if s.urgency == .done {
                Image(systemName: "checkmark")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                HarborOrbIndicator(state: s, size: 18)
            }
        case .clipboard:
            Image(systemName: "checkmark")
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(.white)
        case .battery, .hud, .headphones, .shelf, .calendar:
            Text(s.badgeValueText)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
        case .weather:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
        default:
            HarborOrbIndicator(state: s, size: 18)
        }
    }

    // MARK: - 展开态顶部左侧：单 Agent 品牌胶囊 / 多 Agent 图标直接切换

    @ViewBuilder
    private func leadSwitcherHeader(_ s: NotchHarborIslandContentState) -> some View {
        if s.kind == .agent {
            let switchers = s.agentSwitchers
            if switchers.count > 1 {
                HStack(spacing: 6) {
                    ForEach(switchers) { item in
                        let encID = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                        let dest = URL(string: "notchharbor://island?focus=\(encID)")!
                        Link(destination: dest) {
                            if item.isFocused {
                                HStack(spacing: 5.5) {
                                    AgentHUDQuotaAvatar(
                                        brand: item.brand,
                                        quotaPrimary: item.quotaPrimaryRemaining,
                                        quotaSecondary: item.quotaSecondaryRemaining,
                                        urgency: item.urgency,
                                        size: 17,
                                        subscriptNumber: item.sessionIndex
                                    )
                                    Text(item.brand.shortBrandTitle)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.96))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(item.brand.pillBackgroundTint, in: Capsule(style: .continuous))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(item.brand.pillBorderTint, lineWidth: 0.8)
                                )
                            } else {
                                AgentHUDQuotaAvatar(
                                    brand: item.brand,
                                    quotaPrimary: item.quotaPrimaryRemaining,
                                    quotaSecondary: item.quotaSecondaryRemaining,
                                    urgency: item.urgency,
                                    size: 19,
                                    subscriptNumber: item.sessionIndex
                                )
                                .opacity(0.86)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    AgentHUDIconBadge(state: s, size: 17)
                    Text(s.brand.shortBrandTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            Capsule(style: .continuous)
                                .fill(s.brand.pillBackgroundTint)
                        )
                }
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(s.brand.pillBorderTint, lineWidth: 0.75)
                )
            }
        } else {
            HStack(spacing: 6) {
                AgentHUDIconBadge(state: s, size: 17)
                Text(kindHeader(s.kind))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(Color.white.opacity(0.11), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.20), lineWidth: 0.75)
            )
        }
    }

    // MARK: - 展开态顶部右侧：唯一高可读状态胶囊（无多余重复数字）

    @ViewBuilder
    private func trailingStatusPill(_ s: NotchHarborIslandContentState) -> some View {
        let doneGreen = Color(red: 0.19, green: 0.84, blue: 0.44)
        let bgColor: Color = {
            if s.kind == .agent {
                if s.urgency == .done { return Color(red: 0.14, green: 0.56, blue: 0.28).opacity(0.32) }
                if s.urgency.requiresIntervention { return s.urgency.tintColor.opacity(0.28) }
                if s.urgency.isBusy { return s.brand.brandColor.opacity(0.22) }
            }
            return Color.white.opacity(0.12)
        }()
        let borderColor: Color = {
            if s.kind == .agent {
                if s.urgency == .done { return doneGreen.opacity(0.38) }
                if s.urgency.requiresIntervention { return s.urgency.tintColor.opacity(0.45) }
                return s.brand.brandColor.opacity(0.38)
            }
            return Color.white.opacity(0.20)
        }()

        HStack(spacing: 6) {
            if s.kind == .agent {
                if s.urgency == .done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(doneGreen)
                } else {
                    HarborOrbIndicator(state: s, size: 15)
                }
                Text(s.statusSummaryLabel.isEmpty ? s.urgency.compactLabel : s.statusSummaryLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            } else if s.kind == .clipboard {
                Image(systemName: "checkmark")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("已复制")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
            } else {
                Text(s.badgeValueText)
                    .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.95))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(bgColor, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(borderColor, lineWidth: 0.75)
        )
    }

    // MARK: - 中行右侧上下文胶囊（工具名 / 剩余额度 / 操作，彻底去除时间）

    @ViewBuilder
    private func middleRightContextPill(_ s: NotchHarborIslandContentState) -> some View {
        if s.kind == .agent {
            if !s.currentToolName.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                    Text(s.currentToolName)
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium).monospaced())
                .padding(.horizontal, 9.5)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.13), in: Capsule(style: .continuous))
            } else if !s.quotaBadgeText.isEmpty {
                Text(s.quotaBadgeText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.12), in: Capsule(style: .continuous))
            }
        } else if let actionURLString = s.actionURL, let url = URL(string: actionURLString), let label = s.actionLabel {
            Link(destination: url) {
                HStack(spacing: 4) {
                    Text(label)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.90))
            }
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 9.5)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.13), in: Capsule(style: .continuous))
        }
    }

    // MARK: - 简约黑白进度条

    @ViewBuilder
    private func progressBarRow(fraction: Double) -> some View {
        let clamped = max(0.02, min(1.0, fraction))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.16))
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: max(8, geo.size.width * clamped))
            }
        }
        .frame(height: 5)
    }

    // MARK: - 高价值单行元信息（最多三项，不重复主行内容）

    private func agentMetadataItems(_ s: NotchHarborIslandContentState) -> [String] {
        guard s.kind == .agent else { return [] }
        var items: [String] = []
        if s.activeCount > 1 { items.append("\(s.activeCount) 运行") }
        if s.attentionCount > 0 { items.append("\(s.attentionCount) 待处理") }
        if s.stepCount > 0 { items.append("\(s.stepCount) 步") }
        if !s.currentToolName.isEmpty && !s.quotaBadgeText.isEmpty {
            items.append(s.quotaBadgeText)
        }
        return Array(items.prefix(3))
    }

    @ViewBuilder
    private func agentMetadataRow(_ s: NotchHarborIslandContentState) -> some View {
        let items = agentMetadataItems(s)
        if !items.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Text("·")
                            .foregroundStyle(.white.opacity(0.28))
                    }
                    Text(item)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.58))
            .frame(height: 26, alignment: .leading)
            .accessibilityLabel(items.joined(separator: "，"))
        }
    }

    // MARK: - 审批快捷按钮行

    @ViewBuilder
    private func approvalActionRow(reqID: String, sesID: String, state: NotchHarborIslandContentState) -> some View {
        let encodedID = state.activityID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        HStack(spacing: 8) {
            if let allowURL = URL(string: "notchharbor://approve?req=\(reqID)&session=\(sesID)&choice=allow") {
                Link(destination: allowURL) {
                    Label("允许执行", systemImage: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color(red: 0.16, green: 0.68, blue: 0.36).opacity(0.85), in: Capsule())
                }
            }
            if let denyURL = URL(string: "notchharbor://approve?req=\(reqID)&session=\(sesID)&choice=deny") {
                Link(destination: denyURL) {
                    Label("拒绝", systemImage: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color(red: 0.82, green: 0.25, blue: 0.25).opacity(0.82), in: Capsule())
                }
            }
            Spacer(minLength: 0)
            if let detailURL = URL(string: "notchharbor://workspace?tab=agent&id=\(encodedID)") {
                Link(destination: detailURL) {
                    Text("详情")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
            }
        }
        .frame(height: 26, alignment: .leading)
    }

    private func keylineAccent(for s: NotchHarborIslandContentState) -> Color {
        guard s.kind == .agent else { return Color.white.opacity(0.55) }
        if s.urgency.requiresIntervention { return s.urgency.tintColor }
        return s.brand.brandColor
    }

    private func kindHeader(_ kind: NativeIslandKind) -> String {
        switch kind {
        case .shelf: return "文件架"
        case .clipboard: return "剪贴板"
        case .calendar: return "日历"
        case .battery: return "电池"
        case .headphones: return "音频设备"
        case .weather: return "气象预警"
        case .hud: return "系统控制"
        default: return "Notch Harbor"
        }
    }

    private func deepLink(for s: NotchHarborIslandContentState) -> URL {
        if let urlStr = s.actionURL, let u = URL(string: urlStr) {
            return u
        }
        let encodedID = s.activityID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return URL(string: "notchharbor://workspace?tab=\(s.targetTab)&id=\(encodedID)")!
    }
}

private struct HarborBannerCard: View {
    let state: NotchHarborIslandContentState

    var body: some View {
        HStack(spacing: 12) {
            AgentHUDIconBadge(state: state, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(state.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer(minLength: 10)
            if state.kind == .agent && (state.urgency.isBusy || state.urgency.requiresIntervention) {
                HarborOrbIndicator(state: state, size: 22)
            } else if state.kind == .clipboard {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .activityBackgroundTint(Color.black.opacity(0.92))
        .activitySystemActionForegroundColor(.white)
    }
}

#if DEBUG
private final class HarborIslandLayoutMeasurementBox {
    var frames: [String: CGRect] = [:]
}

extension NotchHarborLiveActivityWidget {
    @MainActor
    static func runNativeIslandLayoutAcceptance() async {
        var lines = ["Notch Harbor native-island SwiftUI layout acceptance"]
        var failures = 0

        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            let passed = condition()
            lines.append("\(passed ? "PASS" : "FAIL") \(name)")
            if !passed { failures += 1 }
        }

        func switcher(
            _ id: String,
            _ brand: NativeIslandAgentBrand,
            _ index: Int,
            focused: Bool = false,
            urgency: NativeIslandUrgency = .thinking
        ) -> NativeIslandAgentSwitcherItem {
            NativeIslandAgentSwitcherItem(
                id: id,
                brand: brand,
                sessionIndex: index,
                urgency: urgency,
                quotaPrimaryRemaining: focused ? 0.72 : nil,
                quotaSecondaryRemaining: nil,
                isFocused: focused
            )
        }

        func agentState(
            urgency: NativeIslandUrgency = .runningTool,
            activeCount: Int = 1,
            attentionCount: Int = 0,
            stepCount: Int = 12,
            tool: String = "Read",
            quota: String = "82%",
            switchers: [NativeIslandAgentSwitcherItem]? = nil,
            approval: Bool = false
        ) -> NotchHarborIslandContentState {
            var state = NotchHarborIslandContentState.idleDefault
            state.kind = .agent
            state.brand = .claude
            state.urgency = urgency
            state.title = "重构统一悬浮窗与原生灵动岛交互状态并验证超长任务标题安全截断"
            state.subtitle = "正在校验真实面板与多显示器边界，等待最后一次布局测量完成"
            state.currentToolName = tool
            state.statusSummaryLabel = urgency.fullLabel
            state.quotaBadgeText = quota
            state.activeCount = activeCount
            state.attentionCount = attentionCount
            state.stepCount = stepCount
            state.quotaPrimaryRemaining = quota.isEmpty ? nil : 0.82
            state.approvalRequestID = approval ? "request-1" : nil
            state.approvalSessionID = approval ? "session-1" : nil
            state.agentSwitchers = switchers ?? [switcher("one", .claude, 1, focused: true, urgency: urgency)]
            return state
        }

        let single = agentState()
        let multiple = agentState(
            activeCount: 3,
            attentionCount: 1,
            stepCount: 18,
            tool: "Bash",
            quota: "64%",
            switchers: [
                switcher("one", .claude, 1, focused: true, urgency: .runningTool),
                switcher("two", .codex, 2),
                switcher("three", .gemini, 3),
            ]
        )
        let noQuota = agentState(stepCount: 7, tool: "", quota: "")
        let done = agentState(urgency: .done, stepCount: 9, tool: "", quota: "")
        let approval = agentState(
            urgency: .approval,
            activeCount: 2,
            attentionCount: 1,
            stepCount: 4,
            tool: "Bash",
            quota: "51%",
            approval: true
        )
        let cases = [
            ("single-long-title", single),
            ("multiple-agents", multiple),
            ("no-quota", noQuota),
            ("done", done),
            ("approval", approval),
        ]
        let widget = Self()

        var retainedWindows: [NSWindow] = []
        var retainedControllers: [NSHostingController<AnyView>] = []

        func measure<V: View>(_ content: V, width: CGFloat) async -> (CGSize, [String: CGRect]) {
            let box = HarborIslandLayoutMeasurementBox()
            let root = content
                .frame(width: width)
                .coordinateSpace(name: "harborIslandLayoutAcceptance")
                .onPreferenceChange(HarborIslandLayoutProbeKey.self) { box.frames = $0 }
            let controller = NSHostingController(rootView: AnyView(root))
            let fitting = controller.sizeThatFits(in: CGSize(width: width, height: 1000))
            let size = CGSize(width: width, height: fitting.height)
            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentViewController = controller
            window.setContentSize(size)
            retainedWindows.append(window)
            retainedControllers.append(controller)
            controller.view.layoutSubtreeIfNeeded()
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(60))
            controller.view.layoutSubtreeIfNeeded()
            CATransaction.flush()
            let measured = controller.view.frame.size
            let frames = box.frames
            window.orderOut(nil)
            return (measured, frames)
        }

        var baselineHeights: [Int: CGFloat] = [:]
        for (name, state) in cases {
            for width in [CGFloat(388), CGFloat(420)] {
                let (size, frames) = await measure(widget.expandedBottomContent(state), width: width)
                let title = frames["title"] ?? .zero
                let context = frames["context"] ?? .zero
                let summary = frames["summary"] ?? .zero
                let footer = frames["footer"] ?? .zero
                let bottom = frames["bottom"] ?? .zero
                check(bottom.width >= 360 && bottom.width <= width + 0.5, "\(name) \(Int(width))pt keeps compact content width")
                check(title.height > 0 && title.height <= 22, "\(name) \(Int(width))pt title remains one line")
                check(summary.height > 0 && summary.height <= 34.5, "\(name) \(Int(width))pt summary stays within two lines")
                check(footer.height <= 26.5, "\(name) \(Int(width))pt footer does not exceed the shared row")
                check(size.height <= 120, "\(name) \(Int(width))pt expanded bottom remains compact")
                if context.width > 1 {
                    check(title.maxX + 8 <= context.minX + 0.5, "\(name) \(Int(width))pt long title and context pill do not overlap")
                } else {
                    check(title.maxX <= bottom.maxX - 14, "\(name) \(Int(width))pt title stays inside when context is absent")
                }
                if name == "single-long-title" {
                    baselineHeights[Int(width)] = size.height
                } else if let baseline = baselineHeights[Int(width)] {
                    check(abs(size.height - baseline) <= 0.5, "\(name) \(Int(width))pt shares the regular state height")
                }
                lines.append("MEASURE \(name) width=\(Int(width)) height=\(size.height) title=\(NSStringFromRect(title)) summary=\(NSStringFromRect(summary)) footer=\(NSStringFromRect(footer))")
            }

            if name == "single-long-title" || name == "multiple-agents" {
                let header = HStack(spacing: 8) {
                    widget.leadSwitcherHeader(state)
                        .harborIslandLayoutProbe("header")
                    Spacer(minLength: 8)
                    widget.trailingStatusPill(state)
                        .harborIslandLayoutProbe("status")
                }
                .padding(.horizontal, 8)
                let (_, frames) = await measure(header, width: 360)
                let leading = frames["header"] ?? .zero
                let trailing = frames["status"] ?? .zero
                check(leading.maxX + 8 <= trailing.minX + 0.5, "\(name) header and status do not overlap at 360pt")
                check(trailing.maxX <= 360, "\(name) header remains inside the compact island")
            }
        }

        lines.append("RESULT \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        let report = lines.joined(separator: "\n") + "\n"
        try? report.write(toFile: "/tmp/notchharbor-island-layout-acceptance.log", atomically: true, encoding: .utf8)
        print(report)
        exit(failures == 0 ? 0 : 1)
    }
}
#endif

struct NotchHarborIslandWidgetBundle: WidgetBundle {
    var body: some Widget {
        NotchHarborLiveActivityWidget()
    }
}
