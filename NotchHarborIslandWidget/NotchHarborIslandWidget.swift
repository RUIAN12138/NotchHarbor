import ActivityKit
import AppIntents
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
                .stroke(Color.white.opacity(0.45), lineWidth: ringLineWidth * 0.85)
        }
    }

    private func ringColor(for remaining: Double, isSecondary: Bool = false) -> Color {
        if remaining <= 0.15 { return Color.white.opacity(0.45) }
        return isSecondary ? Color.white.opacity(0.55) : Color.white.opacity(0.88)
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
            } else if state.kind == .music {
                NativeIslandRotatingAlbumDisc(
                    jpegData: state.albumArtJPEGData,
                    isPlaying: state.urgency == .playing,
                    animPhase: state.animPhase,
                    size: size
                )
            } else if state.kind == .weather {
                let visual = WeatherAlertVisual.resolve(title: state.title, detail: state.subtitle)
                Circle()
                    .fill(visual.accent.opacity(0.24))
                    .frame(width: size, height: size)
                    .overlay(
                        Circle().stroke(visual.accent.opacity(0.55), lineWidth: 0.85)
                    )
                    .overlay(
                        Image(systemName: visual.symbol)
                            .font(.system(size: size * 0.52, weight: .semibold))
                            .foregroundStyle(visual.accent)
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
        case .faceUnlock: return "faceid"
        case .weather: return WeatherAlertVisual.resolve(title: state.title, detail: state.subtitle).symbol
        case .hud: return state.symbolName.isEmpty ? "speaker.wave.2.fill" : state.symbolName
        case .music: return "music.note"
        case .idle: return "dock.rectangle"
        case .agent: return state.brand.taskSymbolName
        }
    }
}

private struct WeatherAlertVisual {
    let symbol: String
    let shortType: String
    let levelLabel: String
    let accent: Color

    static func resolve(title: String, detail: String) -> WeatherAlertVisual {
        let text = title + " " + detail
        let (symbol, shortType): (String, String) = {
            if text.contains("寒潮") { return ("snowflake", "寒潮") }
            if text.contains("暴雪") || text.contains("大雪") { return ("cloud.snow.fill", "暴雪") }
            if text.contains("道路结冰") || text.contains("冰冻") { return ("snowflake.circle.fill", "结冰") }
            if text.contains("霜冻") || text.contains("低温") { return ("thermometer.snowflake", "低温") }
            if text.contains("台风") { return ("hurricane", "台风") }
            if text.contains("暴雨") || text.contains("大暴雨") || text.contains("雨") { return ("cloud.heavyrain.fill", "暴雨") }
            if text.contains("雷电") || text.contains("雷雨") || text.contains("强对流") { return ("cloud.bolt.rain.fill", "雷电") }
            if text.contains("冰雹") { return ("cloud.hail.fill", "冰雹") }
            if text.contains("大风") || text.contains("阵风") { return ("wind", "大风") }
            if text.contains("高温") { return ("thermometer.sun.fill", "高温") }
            if text.contains("大雾") || text.contains("浓雾") { return ("cloud.fog.fill", "大雾") }
            if text.contains("沙尘") { return ("sun.dust.fill", "沙尘") }
            if text.contains("霾") { return ("aqi.medium", "霾") }
            if text.contains("火险") || text.contains("火灾") { return ("flame.fill", "火险") }
            if text.contains("干旱") { return ("drop.triangle.fill", "干旱") }
            if text.contains("地质") || text.contains("山洪") { return ("mountain.2.fill", "地质") }
            return ("exclamationmark.triangle.fill", "预警")
        }()
        let (levelLabel, accent): (String, Color) = {
            if text.contains("红色") { return ("红色预警", Color(red: 0.96, green: 0.28, blue: 0.28)) }
            if text.contains("橙色") { return ("橙色预警", Color(red: 0.98, green: 0.56, blue: 0.14)) }
            if text.contains("黄色") { return ("黄色预警", Color(red: 0.98, green: 0.80, blue: 0.16)) }
            if text.contains("蓝色") { return ("蓝色预警", Color(red: 0.28, green: 0.68, blue: 1.0)) }
            return ("气象预警", Color(red: 0.98, green: 0.66, blue: 0.18))
        }()
        return WeatherAlertVisual(symbol: symbol, shortType: shortType, levelLabel: levelLabel, accent: accent)
    }

    static func cleanTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "预警信号", with: "预警")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanIssuer(title: String, detail: String) -> String {
        var cleaned = detail
            .replacingOccurrences(of: title, with: "")
            .replacingOccurrences(of: cleanTitle(title), with: "")
            .replacingOccurrences(of: "预警信号", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ·，。:：\n\t"))
        if cleaned.hasSuffix("发布") {
            cleaned = String(cleaned.dropLast(2)) + " · 已发布"
        }
        return cleaned.isEmpty ? detail : cleaned
    }
}

// MARK: - 统一 ThinkingOrbs 思考动画封装（全部 9 种设计）

private struct NativeIslandRotatingAlbumDisc: View {
    let jpegData: Data?
    let isPlaying: Bool
    let animPhase: Int
    var size: CGFloat = 19

    var body: some View {
        let angle = isPlaying ? Double(animPhase) * 15.0 : 0.0
        ZStack {
            if let jpegData, let nsImage = NSImage(data: jpegData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .rotationEffect(.degrees(angle))
                    .animation(.linear(duration: 0.55), value: animPhase)
            } else {
                Circle()
                    .fill(Color.white.opacity(0.16))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: size * 0.48, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                    .rotationEffect(.degrees(angle))
                    .animation(.linear(duration: 0.55), value: animPhase)
            }

            Circle()
                .stroke(Color.white.opacity(0.32), lineWidth: 0.75)
                .frame(width: size, height: size)

            if size >= 28 {
                let hole = max(5, size * 0.16)
                Circle()
                    .fill(Color.black.opacity(0.70))
                    .frame(width: hole, height: hole)
                    .overlay(
                        Circle().stroke(Color.white.opacity(0.36), lineWidth: 0.6)
                    )
            }
        }
        .frame(width: size, height: size)
    }
}

private struct HarborOrbIndicator: View {
    let state: NotchHarborIslandContentState
    var size: CGFloat = 20

    var body: some View {
        ThinkingOrbStaticView(
            design: state.orbDesign,
            size: size >= 40 ? .regular : .small,
            time: Double(state.animPhase) * 0.55 + 0.6,
            tint: Color.white,
            darkBackground: true,
            diameter: size
        )
    }
}

// MARK: - NotchHarbor 原生灵动岛 Widget（去重高可读 · 无时间 · 图标切换 Agent · 紧凑多 Agent 叠加/下标 · 非 Agent 全黑白）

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
                        .padding(.leading, 8)
                        .padding(.top, 6)
                }

                // 顶部右侧：唯一状态标识胶囊（思考动画/对勾 + 一眼看懂的清晰状态词）
                DynamicIslandExpandedRegion(.trailing) {
                    trailingStatusPill(s)
                        .padding(.trailing, 8)
                        .padding(.top, 6)
                }

                // 下半区：统一极简 3 层视觉层级（主标题 + 实时状态/操作 + 紧凑进度条）
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        switch s.kind {
                        case .agent:
                            agentExpandedBody(s)
                        case .idle:
                            idleExpandedBody(s)
                        case .music:
                            musicExpandedBody(s)
                        case .headphones:
                            headphoneExpandedBody(s)
                        case .faceUnlock:
                            faceUnlockExpandedBody(s)
                        case .weather:
                            weatherExpandedBody(s)
                        case .calendar:
                            calendarExpandedBody(s)
                        default:
                            genericExpandedBody(s)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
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
            if s.urgency == .approval || s.urgency == .attention {
                ZStack {
                    Circle()
                        .fill(s.urgency.tintColor.opacity(0.20))
                        .overlay(Circle().stroke(s.urgency.tintColor.opacity(0.60), lineWidth: 1.0))
                    Image(systemName: s.urgency == .approval ? "hand.raised.fill" : "exclamationmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(s.urgency.tintColor)
                }
                .frame(width: 19, height: 19)
            } else if s.urgency.isBusy {
                let frac = max(0.14, min(0.95, s.progressFraction ?? (s.urgency == .runningTool ? 0.56 : 0.28)))
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1.8)
                    Circle()
                        .trim(from: 0, to: frac)
                        .stroke(s.urgency.tintColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    HarborOrbIndicator(state: s, size: 11)
                }
                .frame(width: 19, height: 19)
            } else if s.urgency == .done {
                ZStack {
                    Circle()
                        .fill(s.urgency.tintColor.opacity(0.18))
                        .overlay(Circle().stroke(s.urgency.tintColor.opacity(0.65), lineWidth: 1.1))
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(s.urgency.tintColor)
                }
                .frame(width: 19, height: 19)
            } else {
                Circle()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 7, height: 7)
            }
        case .faceUnlock:
            if s.urgency.isBusy {
                HarborOrbIndicator(state: s, size: 18)
            } else if s.urgency == .done {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
            }
        case .clipboard:
            Image(systemName: "checkmark")
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(.white)
        case .battery, .hud, .headphones, .shelf, .calendar:
            Text(s.badgeValueText)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
        case .music:
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<4, id: \.self) { idx in
                    let wave = 0.5 + 0.5 * sin(Double(s.animPhase) * 1.15 + Double(idx) * 1.35)
                    let barH: CGFloat = s.urgency == .playing ? (4.0 + CGFloat(wave) * 9.0) : 3.5
                    Capsule()
                        .fill(Color.white.opacity(0.88))
                        .frame(width: 2.2, height: barH)
                }
            }
            .frame(height: 14)
            .animation(.easeInOut(duration: 0.48), value: s.animPhase)
        case .weather:
            let visual = WeatherAlertVisual.resolve(title: s.title, detail: s.subtitle)
            Text(visual.shortType)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(visual.accent)
        case .idle:
            Text("待机")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
        default:
            Circle()
                .fill(Color.white.opacity(0.35))
                .frame(width: 7, height: 7)
        }
    }

    // MARK: - 展开态顶部左侧：单 Agent 品牌胶囊 / 多 Agent 图标直接切换

    @ViewBuilder
    private func leadSwitcherHeader(_ s: NotchHarborIslandContentState) -> some View {
        if s.kind == .agent {
            let switchers = s.agentSwitchers
            if switchers.count > 1 {
                let focusedIndex = (switchers.firstIndex(where: { $0.isFocused }) ?? 0) + 1
                HStack(spacing: 6) {
                    ForEach(switchers) { item in
                        Button(intent: FocusIslandAgentIntent(agentID: item.id)) {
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
                                    Text("\(focusedIndex)/\(switchers.count)")
                                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.50))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.12), in: Capsule(style: .continuous))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(Color.white.opacity(0.28), lineWidth: 0.75)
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
                                .opacity(item.urgency.requiresIntervention ? 1.0 : 0.76)
                                .overlay(alignment: .topTrailing) {
                                    if item.urgency.requiresIntervention {
                                        Circle()
                                            .fill(Color.white)
                                            .frame(width: 6.5, height: 6.5)
                                            .overlay(Circle().stroke(Color.black, lineWidth: 1.2))
                                            .offset(x: 2, y: -2)
                                    } else if item.urgency.isBusy {
                                        Circle()
                                            .fill(Color.white.opacity(0.80))
                                            .frame(width: 5, height: 5)
                                            .overlay(Circle().stroke(Color.black, lineWidth: 1))
                                            .offset(x: 1.5, y: -1.5)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    AgentHUDIconBadge(state: s, size: 16)
                    Text(s.brand.shortBrandTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                )
            }
        } else if s.kind == .weather {
            let visual = WeatherAlertVisual.resolve(title: s.title, detail: s.subtitle)
            HStack(spacing: 5.5) {
                Image(systemName: visual.symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(visual.accent)
                Text("气象预警")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
            )
        } else if s.kind == .headphones {
            HStack(spacing: 5.5) {
                Image(systemName: "wave.3.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.84))
                Text("音频设备")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
            )
        } else {
            HStack(spacing: 6) {
                AgentHUDIconBadge(state: s, size: 16)
                Text(kindHeader(s.kind))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
            )
        }
    }

    // MARK: - 展开态顶部右侧：唯一高可读状态胶囊（无多余重复数字）

    @ViewBuilder
    private func trailingStatusPill(_ s: NotchHarborIslandContentState) -> some View {
        let weatherVisual = s.kind == .weather ? WeatherAlertVisual.resolve(title: s.title, detail: s.subtitle) : nil
        let fillColor: Color = {
            if s.kind == .agent && s.urgency.requiresIntervention {
                return s.urgency.tintColor.opacity(0.14)
            }
            return Color.white.opacity(0.085)
        }()
        let borderColor: Color = {
            if let weatherVisual { return weatherVisual.accent.opacity(0.38) }
            if s.kind == .agent && s.urgency != .idle {
                return s.urgency.tintColor.opacity(s.urgency.requiresIntervention ? 0.45 : 0.24)
            }
            return Color.white.opacity(0.15)
        }()

        HStack(spacing: 5.5) {
            if let weatherVisual {
                Circle()
                    .fill(weatherVisual.accent)
                    .frame(width: 6, height: 6)
                Text(weatherVisual.levelLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            } else if s.kind == .agent {
                if s.urgency == .done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(s.urgency.tintColor)
                } else if s.urgency.requiresIntervention {
                    Circle()
                        .fill(s.urgency.tintColor)
                        .frame(width: 6.5, height: 6.5)
                } else if s.urgency.isBusy {
                    HarborOrbIndicator(state: s, size: 14)
                } else {
                    Circle()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 6, height: 6)
                }
                Text(s.statusSummaryLabel.isEmpty ? s.urgency.compactLabel : s.statusSummaryLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                if s.urgency.isBusy {
                    Text("·")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.32))
                    Text(s.startDate, style: .timer)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else if s.kind == .faceUnlock {
                if s.urgency == .done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(red: 0.22, green: 0.83, blue: 0.55))
                } else if s.urgency == .attention {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(red: 0.98, green: 0.36, blue: 0.36))
                } else {
                    HarborOrbIndicator(state: s, size: 14)
                }
                Text(s.statusSummaryLabel.isEmpty ? s.urgency.compactLabel : s.statusSummaryLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            } else if s.kind == .clipboard {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                Text("已复制")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
            } else {
                Text(s.badgeValueText)
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.95))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(fillColor, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(borderColor, lineWidth: 0.65)
        )
    }

    // MARK: - 统一操作胶囊样式

    private func islandActionPill(
        _ label: String,
        systemImage: String? = nil,
        trailingImage: String? = nil,
        prominent: Bool = false,
        accent: Color? = nil
    ) -> some View {
        let foregroundColor: Color = prominent ? Color.black : Color.white.opacity(0.92)
        let fillColor: Color = prominent ? Color.white.opacity(0.92) : Color.white.opacity(0.11)
        let borderColor: Color = {
            if prominent { return Color.clear }
            if let accent { return accent.opacity(0.45) }
            return Color.white.opacity(0.16)
        }()

        return HStack(spacing: 4) {
            islandActionPillLeadingIcon(systemImage)
            Text(label)
            islandActionPillTrailingIcon(trailingImage)
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(foregroundColor)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 10.5)
        .padding(.vertical, 5)
        .background(fillColor, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(borderColor, lineWidth: 0.65)
        )
    }

    @ViewBuilder
    private func islandActionPillLeadingIcon(_ name: String?) -> some View {
        if let name {
            Image(systemName: name)
                .font(.system(size: 10.5, weight: .semibold))
        }
    }

    @ViewBuilder
    private func islandActionPillTrailingIcon(_ name: String?) -> some View {
        if let name {
            Image(systemName: name)
                .font(.system(size: 9.5, weight: .bold))
        }
    }

    // MARK: - 各形态统一展开态主体

    @ViewBuilder
    private func agentExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        let displayTitle = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(alignment: .center, spacing: 10) {
            Text(displayTitle.isEmpty ? "\(s.brand.shortBrandTitle) 实时会话" : displayTitle)
                .font(.system(size: 15.5, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 6)

            if !s.quotaBadgeText.isEmpty {
                Text(s.quotaBadgeText)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                    )
            } else if s.stepCount > 0 {
                Text("\(s.stepCount) 步")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                    )
            }
        }

        if s.urgency == .approval,
           let reqID = s.approvalRequestID, let sesID = s.approvalSessionID {
            agentLiveActionRow(s)
            approvalActionRow(reqID: reqID, sesID: sesID, state: s)
        } else {
            agentLiveActionRow(s)
            if s.urgency != .idle {
                agentProgressStepper(s)
                    .padding(.top, 1)
            }
        }

        if !s.secondaryChips.isEmpty {
            concurrentAgentsStrip(s)
        }
    }

    @ViewBuilder
    private func idleExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(Color.white.opacity(0.32))
                .frame(width: 6, height: 6)
            Text("暂无运行中任务")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.80))
                .lineLimit(1)
            Spacer(minLength: 6)
            if !s.subtitle.isEmpty {
                Text(s.subtitle)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
            }
            if let settingsURL = URL(string: "notchharbor://settings") {
                Link(destination: settingsURL) {
                    islandActionPill("设置", systemImage: "gearshape.fill")
                }
            }
        }
    }

    @ViewBuilder
    private func genericExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(s.title)
                .font(.system(size: 15.5, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 8)

            middleRightContextPill(s)
        }

        if (s.kind == .battery || s.kind == .hud), let frac = s.progressFraction {
            let barTint: Color = {
                guard s.kind == .battery else { return Color.white.opacity(0.92) }
                if s.urgency == .attention { return Color(red: 1.00, green: 0.72, blue: 0.22) }
                if s.urgency == .playing { return Color(red: 0.22, green: 0.83, blue: 0.55) }
                return Color.white.opacity(0.92)
            }()
            progressBarRow(fraction: frac, tint: barTint)
        }

        if !s.subtitle.isEmpty {
            Text(s.subtitle)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    // MARK: - 中行右侧上下文胶囊

    @ViewBuilder
    private func middleRightContextPill(_ s: NotchHarborIslandContentState) -> some View {
        if let actionURLString = s.actionURL, let url = URL(string: actionURLString), let label = s.actionLabel {
            Link(destination: url) {
                islandActionPill(label, trailingImage: "arrow.up.right")
            }
        }
    }

    // MARK: - Agent 实时动作行（去重简洁，展示当前工具/动作）

    @ViewBuilder
    private func agentLiveActionRow(_ s: NotchHarborIslandContentState) -> some View {
        let trimmedSub = s.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineText: String = {
            if !trimmedSub.isEmpty && trimmedSub != trimmedTitle {
                return trimmedSub
            }
            if !s.currentToolName.isEmpty {
                return "正在调用工具"
            }
            if s.urgency.isBusy {
                return "正在思考并生成回复…"
            }
            return s.statusSummaryLabel.isEmpty ? s.urgency.fullLabel : s.statusSummaryLabel
        }()
        let leadingSymbol: String = {
            switch s.urgency {
            case .runningTool: return "wrench.and.screwdriver.fill"
            case .thinking: return "sparkles"
            case .done: return "checkmark.circle.fill"
            case .attention: return "exclamationmark.circle.fill"
            case .approval: return "hand.raised.fill"
            default: return "sparkles"
            }
        }()

        HStack(alignment: .center, spacing: 7) {
            Image(systemName: leadingSymbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(s.urgency.tintColor.opacity(s.urgency == .idle ? 0.55 : 0.92))
            Text(lineText)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            if !s.currentToolName.isEmpty {
                Text(s.currentToolName)
                    .font(.system(size: 10.5, weight: .medium).monospaced())
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.6)
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func concurrentAgentsStrip(_ s: NotchHarborIslandContentState) -> some View {
        VStack(spacing: 6) {
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 0.6)
            HStack(spacing: 6) {
                ForEach(s.secondaryChips.prefix(3)) { chip in
                    Button(intent: FocusIslandAgentIntent(agentID: chip.id)) {
                        HStack(spacing: 5) {
                            AgentHUDQuotaAvatar(
                                brand: chip.brand,
                                quotaPrimary: chip.quotaPrimaryRemaining,
                                quotaSecondary: chip.quotaSecondaryRemaining,
                                urgency: chip.urgency,
                                size: 14
                            )
                            Text(chip.brand.shortBrandTitle)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                            if chip.isAlert {
                                Image(systemName: "hand.raised.fill")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(chip.urgency.tintColor)
                            } else if chip.urgency.isBusy {
                                ThinkingOrbStaticView(
                                    design: chip.orbDesign,
                                    size: .small,
                                    time: Double(s.animPhase) * 0.55 + 0.9,
                                    tint: .white,
                                    darkBackground: true,
                                    diameter: 11
                                )
                            } else if chip.urgency == .done {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(chip.urgency.tintColor)
                            }
                            Text(s.secondaryChips.count <= 2 && !chip.subtitle.isEmpty ? chip.subtitle : chip.shortBadge)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(chip.isAlert ? 0.95 : 0.62))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 4)
                        .background(
                            Color.white.opacity(chip.isAlert ? 0.16 : 0.085),
                            in: Capsule(style: .continuous)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(Color.white.opacity(chip.isAlert ? 0.36 : 0.15), lineWidth: 0.65)
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Agent 实时进度条 + 阶段标签（思考 · 执行 · 完成）

    @ViewBuilder
    private func agentProgressStepper(_ s: NotchHarborIslandContentState) -> some View {
        let activeStage: Int = {
            switch s.urgency {
            case .idle: return 0
            case .thinking: return 1
            case .runningTool, .playing, .approval, .attention: return 2
            case .done: return 3
            }
        }()
        let labels: [String] = [
            "思考",
            s.urgency == .approval ? "待审批" : (s.urgency == .attention ? "待确认" : "执行"),
            "完成",
        ]
        let defaultFraction: Double = {
            switch s.urgency {
            case .idle: return 0.0
            case .thinking: return 0.25
            case .runningTool, .playing: return 0.58
            case .approval, .attention: return 0.68
            case .done: return 1.0
            }
        }()
        let fraction = max(0.06, min(1.0, s.progressFraction ?? defaultFraction))
        let pctText = "\(Int((fraction * 100).rounded()))%"
        let rightMetricText = s.stepCount > 0 ? "\(pctText) · \(s.stepCount) 步" : pctText

        VStack(alignment: .leading, spacing: 5.5) {
            GeometryReader { geo in
                let barW = max(8, geo.size.width * fraction)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.11))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [s.urgency.tintColor.opacity(0.72), s.urgency.tintColor],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: barW)
                }
            }
            .frame(height: 3.5)

            HStack(spacing: 6) {
                ForEach(Array(labels.enumerated()), id: \.offset) { idx, label in
                    let step = idx + 1
                    let isCurrent = step == activeStage
                    let isCompleted = step < activeStage
                    if idx > 0 {
                        Text("·")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.22))
                    }
                    HStack(spacing: 3.5) {
                        Circle()
                            .fill(isCurrent ? s.urgency.tintColor : Color.white.opacity(isCompleted ? 0.52 : 0.18))
                            .frame(width: isCurrent ? 4.5 : 3.5, height: isCurrent ? 4.5 : 3.5)
                        Text(label)
                            .font(.system(size: 10, weight: isCurrent ? .semibold : .medium))
                            .foregroundStyle(
                                isCurrent ? .white.opacity(0.92) : .white.opacity(isCompleted ? 0.56 : 0.30)
                            )
                    }
                }
                Spacer(minLength: 6)
                Text(rightMetricText)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
        }
    }

    // MARK: - 简约进度条

    @ViewBuilder
    private func progressBarRow(fraction: Double, tint: Color = Color.white.opacity(0.92)) -> some View {
        let clamped = max(0.02, min(1.0, fraction))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.13))
                Capsule()
                    .fill(tint)
                    .frame(width: max(8, geo.size.width * clamped))
            }
        }
        .frame(height: 3.5)
    }

    // MARK: - 审批快捷按钮行

    @ViewBuilder
    private func approvalActionRow(reqID: String, sesID: String, state: NotchHarborIslandContentState) -> some View {
        let encodedID = state.activityID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        HStack(spacing: 8) {
            if let allowURL = URL(string: "notchharbor://approve?req=\(reqID)&session=\(sesID)&choice=allow") {
                Link(destination: allowURL) {
                    islandActionPill("允许执行", systemImage: "checkmark", prominent: true)
                }
            }
            if let denyURL = URL(string: "notchharbor://approve?req=\(reqID)&session=\(sesID)&choice=deny") {
                Link(destination: denyURL) {
                    islandActionPill("拒绝", systemImage: "xmark")
                }
            }
            Spacer(minLength: 0)
            if let detailURL = URL(string: "notchharbor://workspace?tab=agent&id=\(encodedID)") {
                Link(destination: detailURL) {
                    islandActionPill("详情", trailingImage: "arrow.up.right")
                }
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func weatherExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        let visual = WeatherAlertVisual.resolve(title: s.title, detail: s.subtitle)
        let cleanTitle = WeatherAlertVisual.cleanTitle(s.title)
        let issuer = WeatherAlertVisual.cleanIssuer(title: s.title, detail: s.subtitle)

        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                Capsule(style: .continuous)
                    .fill(visual.accent)
                    .frame(width: 3.5, height: 34)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(cleanTitle)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(issuer)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.64))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 7) {
                Text("注意防范 · 预警生效中")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.46))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let dismissURL = URL(string: "notchharbor://island?action=dismiss") {
                    Link(destination: dismissURL) {
                        islandActionPill("知道了")
                    }
                }
                if let actionURLString = s.actionURL, let url = URL(string: actionURLString) {
                    Link(destination: url) {
                        islandActionPill("查看详情", trailingImage: "arrow.up.right", accent: visual.accent)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func calendarExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        let cal = Calendar.current
        let month = cal.component(.month, from: s.startDate)
        let day = cal.component(.day, from: s.startDate)

        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 11) {
                VStack(spacing: 0) {
                    Text("\(month)月")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                    Text("\(day)")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                }
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                )

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(s.title)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !s.subtitle.isEmpty {
                        Text(s.subtitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.64))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 7) {
                Text(s.statusSummaryLabel.isEmpty ? "日程提醒" : s.statusSummaryLabel)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let dismissURL = URL(string: "notchharbor://island?action=dismiss") {
                    Link(destination: dismissURL) {
                        islandActionPill("知道了")
                    }
                }
                if let actionURLString = s.actionURL, let url = URL(string: actionURLString), let label = s.actionLabel {
                    Link(destination: url) {
                        islandActionPill(label, trailingImage: "arrow.up.right")
                    }
                }
            }
        }
    }

    // MARK: - 原生灵动岛原版耳机弹窗（双耳/充电盒环形电量 + 充电标识）

    @ViewBuilder
    private func headphoneExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        let hp = s.headphonePayload
        let hasSeparateBuds = hp?.leftBattery != nil && hp?.rightBattery != nil
        let hasCase = hp?.caseBattery != nil || hp?.isAirPods == true
        let phaseRad = Double(s.animPhase) * 0.72
        let spinYaw = sin(phaseRad) * 32.0
        let floatY = cos(phaseRad) * -2.2
        let haloOpacity = 0.14 + 0.10 * (0.5 + 0.5 * sin(phaseRad))

        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.white.opacity(haloOpacity), Color.clear],
                            center: .center,
                            startRadius: 2,
                            endRadius: 24
                        )
                    )
                    .frame(width: 44, height: 44)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.085))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                    )
                    .frame(width: 40, height: 40)
                Image(systemName: hp?.symbol ?? (s.symbolName.isEmpty ? "airpodspro" : s.symbolName))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
                    .rotation3DEffect(.degrees(spinYaw), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
                    .offset(y: floatY)
                    .animation(.easeInOut(duration: 0.52), value: s.animPhase)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(s.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(hp?.status ?? s.statusSummaryLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .layoutPriority(1)

            Spacer(minLength: 6)

            HStack(spacing: 10) {
                if hasSeparateBuds, let hp {
                    islandBatteryRing(level: hp.leftBattery, label: "L", charging: hp.leftCharging, animPhase: s.animPhase)
                    islandBatteryRing(level: hp.rightBattery, label: "R", charging: hp.rightCharging, animPhase: s.animPhase)
                } else {
                    islandBatteryRing(
                        level: hp?.battery,
                        label: "耳机",
                        charging: (hp?.leftCharging == true) || (hp?.rightCharging == true),
                        animPhase: s.animPhase
                    )
                }
                if hasCase {
                    islandBatteryRing(level: hp?.caseBattery, label: "充电盒", charging: hp?.caseCharging == true, animPhase: s.animPhase)
                }
            }
        }
    }

    private func islandBatteryRing(level: Int?, label: String, charging: Bool, animPhase: Int) -> some View {
        let pct = level.map { min(100, max(0, $0)) }
        let boltPulse = 0.72 + 0.28 * (0.5 + 0.5 * sin(Double(animPhase) * 1.1))
        let ringTint: Color = {
            if charging { return Color(red: 0.22, green: 0.83, blue: 0.55) }
            if let pct, pct <= 20 { return Color(red: 1.00, green: 0.68, blue: 0.20) }
            return Color.white.opacity(0.90)
        }()
        return VStack(spacing: 3) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 2.4)
                if let pct {
                    Circle()
                        .trim(from: 0, to: CGFloat(pct) / 100.0)
                        .stroke(ringTint, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(pct.map { "\($0)" } ?? "—")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.94))
            }
            .frame(width: 28, height: 28)
            .overlay(alignment: .topTrailing) {
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7.5, weight: .black))
                        .foregroundStyle(.black)
                        .padding(2)
                        .background(Color(red: 0.22, green: 0.83, blue: 0.55).opacity(boltPulse), in: Circle())
                        .offset(x: 3, y: -3)
                }
            }
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.60))
        }
    }

    // MARK: - 原生灵动岛面容解锁视图

    @ViewBuilder
    private func faceUnlockExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(0.085))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.65)
                    )
                Image(systemName: "faceid")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(s.title)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(s.subtitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if s.urgency.isBusy {
                HarborOrbIndicator(state: s, size: 22)
            } else if s.urgency == .done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(red: 0.22, green: 0.83, blue: 0.55))
            } else {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(red: 0.98, green: 0.36, blue: 0.36))
            }
        }
    }

    private func keylineAccent(for s: NotchHarborIslandContentState) -> Color {
        switch s.kind {
        case .weather:
            return WeatherAlertVisual.resolve(title: s.title, detail: s.subtitle).accent
        case .agent:
            return s.urgency == .idle ? Color.white.opacity(0.24) : s.urgency.tintColor.opacity(0.62)
        case .faceUnlock:
            if s.urgency == .done { return Color(red: 0.22, green: 0.83, blue: 0.55).opacity(0.55) }
            if s.urgency == .attention { return Color(red: 0.98, green: 0.36, blue: 0.36).opacity(0.55) }
            return Color.white.opacity(0.32)
        default:
            return Color.white.opacity(0.28)
        }
    }

    @ViewBuilder
    private func musicExpandedBody(_ s: NotchHarborIslandContentState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 12) {
                NativeIslandRotatingAlbumDisc(
                    jpegData: s.albumArtJPEGData,
                    isPlaying: s.urgency == .playing,
                    animPhase: s.animPhase,
                    size: 44
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(s.title)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(s.subtitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let actionURLString = s.actionURL, let url = URL(string: actionURLString) {
                    Link(destination: url) {
                        islandActionPill("播放器", trailingImage: "arrow.up.right")
                    }
                }
            }

            if let frac = s.progressFraction {
                progressBarRow(fraction: frac)
            }
        }
    }

    private func kindHeader(_ kind: NativeIslandKind) -> String {
        switch kind {
        case .shelf: return "文件架"
        case .clipboard: return "剪贴板"
        case .calendar: return "日历"
        case .battery: return "电池"
        case .headphones: return "耳机"
        case .faceUnlock: return "面容解锁"
        case .weather: return "气象预警"
        case .hud: return "系统控制"
        case .music: return "正在播放"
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
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                AgentHUDIconBadge(state: state, size: 34)
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(state.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.70))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if state.kind == .agent {
                    HStack(spacing: 5) {
                        if state.urgency == .done {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(state.urgency.tintColor)
                        } else if state.urgency.isBusy {
                            HarborOrbIndicator(state: state, size: 13)
                        } else {
                            Circle()
                                .fill(state.urgency.tintColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(state.statusSummaryLabel.isEmpty ? state.urgency.compactLabel : state.statusSummaryLabel)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(state.urgency.tintColor.opacity(0.28), lineWidth: 0.65)
                    )
                } else if state.kind == .clipboard {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                }
            }

            if state.kind == .agent, let frac = state.progressFraction, state.urgency != .idle {
                let clamped = max(0.06, min(1.0, frac))
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.11))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [state.urgency.tintColor.opacity(0.72), state.urgency.tintColor],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * clamped))
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .activityBackgroundTint(Color.black.opacity(0.92))
        .activitySystemActionForegroundColor(.white)
    }
}

struct NotchHarborIslandWidgetBundle: WidgetBundle {
    var body: some Widget {
        NotchHarborLiveActivityWidget()
    }
}
