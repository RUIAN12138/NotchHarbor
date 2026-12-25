//
//  ClipboardHistoryView.swift
//  boringNotch
//
//  Clipboard history page inside the existing notch shell.
//

import AppKit
import Defaults
import ImageIO
import NaturalLanguage
import Pow
import SwiftUI

private enum ClipboardSemanticKind: Equatable {
    case text
    case link
    case code
    case image
    case color(Color, hexLabel: String)
    case files(count: Int)

    var badgeTitle: String {
        switch self {
        case .text: return "文本"
        case .link: return "链接"
        case .code: return "代码"
        case .image: return "图片"
        case .color: return "颜色"
        case .files(let count): return count > 1 ? "\(count) 文件" : "文件"
        }
    }

    var systemImage: String {
        switch self {
        case .text: return "text.alignleft"
        case .link: return "link"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .color: return "paintpalette.fill"
        case .files(let count): return count > 1 ? "doc.on.doc" : "doc"
        }
    }

    var searchKeywords: String {
        switch self {
        case .text: return "文本 文字 text plain"
        case .link: return "链接 网址 url link http https"
        case .code: return "代码 源码 命令 code snippet json"
        case .image: return "图片 图像 截图 image photo"
        case .color(_, let label): return "颜色 色值 color hex rgb \(label.lowercased())"
        case .files: return "文件 文件夹 file folder"
        }
    }

    func tint(for scheme: ColorScheme) -> Color {
        let palette = HarborPalette(scheme: scheme)
        switch self {
        case .text:
            return scheme == .dark ? Color.white.opacity(0.84) : Color(red: 0.18, green: 0.21, blue: 0.27)
        case .link:
            return palette.blue
        case .code:
            return scheme == .dark
                ? Color(red: 0.75, green: 0.60, blue: 1.00)
                : Color(red: 0.44, green: 0.24, blue: 0.84)
        case .image:
            return palette.emerald
        case .color:
            return scheme == .dark
                ? Color(red: 0.96, green: 0.72, blue: 0.34)
                : Color(red: 0.76, green: 0.42, blue: 0.06)
        case .files:
            return palette.amber
        }
    }
}

@MainActor
private enum ClipboardSemanticClassifier {
    private static var cache: [String: ClipboardSemanticKind] = [:]

    static func classify(_ entry: ClipboardHistoryEntry) -> ClipboardSemanticKind {
        if let cached = cache[entry.fingerprint] {
            if case .files(let urls) = entry.kind {
                let count = max(1, max(entry.fileDisplayNames.count, urls.count))
                return .files(count: count)
            }
            return cached
        }
        let result = compute(for: entry)
        if cache.count >= 256 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[entry.fingerprint] = result
        return result
    }

    private static func compute(for entry: ClipboardHistoryEntry) -> ClipboardSemanticKind {
        switch entry.kind {
        case .image:
            return .image
        case .files(let urls):
            return .files(count: max(1, max(entry.fileDisplayNames.count, urls.count)))
        case .text(let content):
            let sample = String(content.text.prefix(1800))
            let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsedColor = parseColor(trimmed) {
                return .color(parsedColor.color, hexLabel: parsedColor.label)
            }
            if isStandaloneLink(trimmed, explicitURL: content.url) {
                return .link
            }
            if looksLikeCode(sample, trimmed: trimmed) {
                return .code
            }
            return .text
        }
    }

    private static func parseColor(_ trimmed: String) -> (color: Color, label: String)? {
        guard trimmed.count >= 3, trimmed.count <= 48, !trimmed.contains("\n") else { return nil }
        let clean = trimmed.hasSuffix(";") ? String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces) : trimmed

        if clean.hasPrefix("#") {
            let hex = String(clean.dropFirst())
            let count = hex.count
            guard (count == 3 || count == 4 || count == 6 || count == 8),
                  hex.unicodeScalars.allSatisfy({
                      ($0.value >= 48 && $0.value <= 57)
                      || ($0.value >= 65 && $0.value <= 70)
                      || ($0.value >= 97 && $0.value <= 102)
                  }) else { return nil }

            let expanded: String
            if count == 3 || count == 4 {
                expanded = hex.map { "\($0)\($0)" }.joined()
            } else {
                expanded = hex
            }
            guard let value = UInt64(expanded, radix: 16) else { return nil }
            let r, g, b, a: Double
            if expanded.count == 8 {
                r = Double((value >> 24) & 0xFF) / 255.0
                g = Double((value >> 16) & 0xFF) / 255.0
                b = Double((value >> 8) & 0xFF) / 255.0
                a = Double(value & 0xFF) / 255.0
            } else {
                r = Double((value >> 16) & 0xFF) / 255.0
                g = Double((value >> 8) & 0xFF) / 255.0
                b = Double(value & 0xFF) / 255.0
                a = 1.0
            }
            return (Color(.sRGB, red: r, green: g, blue: b, opacity: a), "#" + hex.uppercased())
        }

        let lower = clean.lowercased()
        if (lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(")), lower.hasSuffix(")") {
            guard let open = clean.firstIndex(of: "("), let close = clean.lastIndex(of: ")"), open < close else { return nil }
            let inner = clean[clean.index(after: open)..<close]
            let parts = inner
                .replacingOccurrences(of: "/", with: ",")
                .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .map(String.init)
            guard parts.count == 3 || parts.count == 4 else { return nil }
            func parseChannel(_ raw: String) -> Double? {
                if raw.hasSuffix("%"), let pct = Double(raw.dropLast()) {
                    return min(1, max(0, pct / 100.0))
                }
                guard let num = Double(raw), (0...255).contains(num) else { return nil }
                return num / 255.0
            }
            guard let r = parseChannel(parts[0]),
                  let g = parseChannel(parts[1]),
                  let b = parseChannel(parts[2]) else { return nil }
            let a: Double
            if parts.count == 4 {
                let rawA = parts[3]
                if rawA.hasSuffix("%"), let pct = Double(rawA.dropLast()) {
                    a = min(1, max(0, pct / 100.0))
                } else if let val = Double(rawA), (0...1).contains(val) {
                    a = val
                } else {
                    return nil
                }
            } else {
                a = 1.0
            }
            let hexLabel = String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
            return (Color(.sRGB, red: r, green: g, blue: b, opacity: a), hexLabel)
        }

        if (lower.hasPrefix("hsl(") || lower.hasPrefix("hsla(")), lower.hasSuffix(")") {
            guard let open = clean.firstIndex(of: "("), let close = clean.lastIndex(of: ")"), open < close else { return nil }
            let inner = clean[clean.index(after: open)..<close]
            let parts = inner
                .replacingOccurrences(of: "/", with: ",")
                .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .map(String.init)
            guard parts.count == 3 || parts.count == 4 else { return nil }
            let hRaw = parts[0].replacingOccurrences(of: "deg", with: "", options: .caseInsensitive)
            guard let deg = Double(hRaw),
                  parts[1].hasSuffix("%"), let sPct = Double(parts[1].dropLast()),
                  parts[2].hasSuffix("%"), let lPct = Double(parts[2].dropLast()) else { return nil }
            let h = ((deg.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) / 360.0
            let s = min(1, max(0, sPct / 100.0))
            let l = min(1, max(0, lPct / 100.0))
            let a: Double
            if parts.count == 4 {
                if parts[3].hasSuffix("%"), let pct = Double(parts[3].dropLast()) {
                    a = min(1, max(0, pct / 100.0))
                } else if let val = Double(parts[3]), (0...1).contains(val) {
                    a = val
                } else {
                    return nil
                }
            } else {
                a = 1.0
            }
            // Convert HSL to HSB for SwiftUI Color
            let brightness = l + s * min(l, 1 - l)
            let saturation = brightness == 0 ? 0 : 2 * (1 - l / brightness)
            return (Color(hue: h, saturation: saturation, brightness: brightness, opacity: a), clean)
        }

        return nil
    }

    private static func isStandaloneLink(_ trimmed: String, explicitURL: URL?) -> Bool {
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return false }
        if explicitURL != nil, !trimmed.contains(where: \.isNewline), !trimmed.contains(" ") {
            return true
        }
        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ftp://") || lower.hasPrefix("ssh://") {
            if let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty {
                return true
            }
        }
        if lower.hasPrefix("mailto:"), trimmed.contains("@") {
            return true
        }
        if lower.hasPrefix("www."), trimmed.dropFirst(4).contains(".") {
            return true
        }
        return false
    }

    private static func looksLikeCode(_ sample: String, trimmed: String) -> Bool {
        guard trimmed.count >= 4 else { return false }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && sample.contains("\":"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && sample.contains("\":")) {
            return true
        }
        if trimmed.hasPrefix("#!/") || trimmed.hasPrefix("#include ") || trimmed.hasPrefix("#import ") || trimmed.hasPrefix("<?") {
            return true
        }
        if sample.contains("</") && sample.contains("<") && sample.contains(">") {
            return true
        }

        var score = 0
        let lines = sample.split(separator: "\n", omittingEmptySubsequences: false)
        let codeLinePrefixes = [
            "func ", "private func ", "public func ", "@MainActor", "let ", "var ", "const ",
            "import ", "export ", "class ", "struct ", "enum ", "protocol ", "extension ",
            "interface ", "typealias ", "def ", "async def ", "pub fn ", "fn ", "impl ",
            "package ", "return ", "guard ", "if let ", "SELECT ", "INSERT INTO ", "CREATE TABLE ",
        ]
        for rawLine in lines.prefix(18) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if codeLinePrefixes.contains(where: { line.hasPrefix($0) }) {
                score += 2
                break
            }
        }
        let cliPrefixes = [
            "git ", "npm ", "pnpm ", "yarn ", "brew ", "cargo ", "swift ", "xcodebuild ",
            "docker ", "kubectl ", "curl ", "python ", "python3 ", "pip ", "cd ", "export ",
        ]
        if let first = lines.first?.trimmingCharacters(in: .whitespaces),
           cliPrefixes.contains(where: { first.hasPrefix($0) }),
           (first.contains(" -") || first.contains(" && ") || first.contains(" | ") || first.contains("/")) {
            score += 2
        }

        if sample.contains("=>") || sample.contains("->") || sample.contains("===") || sample.contains("!==") || sample.contains("::") {
            score += 2
        }
        if sample.contains("{") && sample.contains("}") {
            score += 1
        }
        if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasSuffix(";") }) {
            score += 1
        }
        let indentedCount = lines.prefix(24).filter { $0.hasPrefix("  ") || $0.hasPrefix("\t") }.count
        if indentedCount >= 2 {
            score += 1
        }
        if sample.contains(" = ") && sample.contains("(") && sample.contains(")") {
            score += 1
        }
        return score >= 2
    }
}

private struct ClipboardTypeBadge: View {
    let kind: ClipboardSemanticKind
    var compact: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = kind.tint(for: colorScheme)
        HStack(spacing: compact ? 3 : 3.5) {
            if case .color(let swatch, _) = kind {
                Circle()
                    .fill(swatch)
                    .frame(width: compact ? 7 : 8, height: compact ? 7 : 8)
                    .overlay {
                        Circle().strokeBorder(Color.primary.opacity(isDark ? 0.42 : 0.24), lineWidth: 0.6)
                    }
            } else {
                HarborIcon(systemName: kind.systemImage)
                    .harborFont(compact ? 8.2 : 8.8, weight: .semibold)
            }
            Text(kind.badgeTitle)
                .harborFont(compact ? 9.2 : 9.8, weight: .semibold, design: .rounded)
                .lineLimit(1)
        }
        .foregroundStyle(accent)
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, compact ? 1.5 : 2)
        .background(
            Capsule(style: .continuous)
                .fill(accent.opacity(isDark ? 0.15 : 0.11))
        )
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(accent.opacity(isDark ? 0.28 : 0.22), lineWidth: 0.6)
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

private enum ClipboardFilter: String, CaseIterable, Identifiable {
    case all
    case pinned
    case text
    case link
    case code
    case image
    case color
    case files

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .pinned: return "已固定"
        case .text: return "文本"
        case .link: return "链接"
        case .code: return "代码"
        case .image: return "图片"
        case .color: return "颜色"
        case .files: return "文件"
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .pinned: return "pin"
        case .text: return "text.alignleft"
        case .link: return "link"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .color: return "paintpalette"
        case .files: return "doc"
        }
    }

    @MainActor
    func matches(_ entry: ClipboardHistoryEntry) -> Bool {
        switch self {
        case .all:
            return true
        case .pinned:
            return entry.isPinned
        case .text:
            return ClipboardSemanticClassifier.classify(entry) == .text
        case .link:
            return ClipboardSemanticClassifier.classify(entry) == .link
        case .code:
            return ClipboardSemanticClassifier.classify(entry) == .code
        case .image:
            if case .image = entry.kind { return true }
            return false
        case .color:
            if case .color = ClipboardSemanticClassifier.classify(entry) { return true }
            return false
        case .files:
            if case .files = entry.kind { return true }
            return false
        }
    }
}

private final class ClipboardCardHover {
    var id: UUID?
    var scrolling = false
}

@MainActor
struct ClipboardHistoryView: View {
    @ObservedObject private var store: ClipboardHistoryStore
    private let viewportHeight: CGFloat?
    private let previewColorScheme: ColorScheme?
    private let showsTitle: Bool
    private let onCopied: () -> Void
    @Default(.boringShelf) private var boringShelf
    @EnvironmentObject private var vm: BoringViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @Namespace private var filterPillNS
    @State private var filter: ClipboardFilter
    private let cardWidth: CGFloat = 168
    private let cardSpacing: CGFloat = 8
    @State private var copiedEntryID: UUID?
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var shelfBusyEntryID: UUID?
    @State private var cardHover = ClipboardCardHover()
    @State private var hoveredPreviewID: UUID?
    @State private var previewID: UUID?
    @State private var showPreviewTask: Task<Void, Never>?
    @State private var hidePreviewTask: Task<Void, Never>?
    @State private var expandedSearchText = ""

    @MainActor
    init(store: ClipboardHistoryStore? = nil, viewportHeight: CGFloat? = nil, previewColorScheme: ColorScheme? = nil,
         showsTitle: Bool = true,
         onCopied: @escaping () -> Void = {}) {
        let history = store ?? .shared
        self.store = history
        self._filter = State(initialValue: ClipboardFilter(rawValue: history.carouselFilter) ?? .all)
        self.viewportHeight = viewportHeight
        self.previewColorScheme = previewColorScheme
        self.showsTitle = showsTitle
        self.onCopied = onCopied
    }

    private var visibleItems: [ClipboardHistoryEntry] {
        store.items.filter { filter.matches($0) }
    }

    private var canClearHistory: Bool {
        if !store.items.isEmpty { return true }
        if case .degraded = store.persistenceStatus { return true }
        return false
    }

    private var statusText: String? {
        if let notice = store.notice, notice.style == .error { return notice.text }
        if !store.isRecordingEnabled { return "设置中已关闭记录" }
        switch store.persistenceStatus {
        case .unavailable: return "本机保存不可用"
        case .degraded(let message): return message
        case .ready: return nil
        }
    }

    var body: some View {
        let items = visibleItems
        VStack(spacing: vm.isClipboardExpanded ? 8 : 4) {
            header
            if vm.isClipboardExpanded {
                inPlaceExpandedBrowser
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            } else {
                content(items)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: vm.isClipboardExpanded ? viewportHeight : nil, alignment: .top)
        .padding(.horizontal, 2)
        .frame(minHeight: viewportHeight, alignment: .top)
        .animation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false), value: vm.isClipboardExpanded)
        .background { clearSelectionSurface }
        .task(id: store.notice?.id) {
            await store.dismissInfoNotice(after: 2.5)
        }
        .onDisappear {
            commitPendingSelectionIfNeeded()
            copyFeedbackTask?.cancel()
            vm.clipboardPendingSelectionID = nil
            vm.isClipboardExpanded = false
            store.carouselPositions.removeAll()
            cancelHoverPreview()
        }
        .onChange(of: filter) { _, current in
            store.carouselFilter = current.rawValue
            cancelHoverPreview()
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if let previewID, !ids.contains(previewID) { cancelHoverPreview() }
        }
        .onChange(of: vm.notchState) { _, state in
            if state == .closed {
                store.carouselPositions.removeAll()
                cancelHoverPreview()
            }
        }
        .onChange(of: vm.systemIslandPresentationActive) { _, active in
            if active {
                vm.clipboardPendingSelectionID = nil
                cancelHoverPreview()
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Text(showsTitle ? "剪贴板" : "最近记录")
                .harborFont(showsTitle ? 13 : 11.5, weight: .semibold, design: .rounded)
                .foregroundStyle(showsTitle ? .primary : .secondary)
                .sharedGlassForeground()

            Text("\(store.items.count)")
                .harborFont(10, weight: .semibold, design: .rounded)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : HarborMotion.quick, value: store.items.count)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.07)))

            if store.isPaused {
                HarborIcon(systemName: "pause.circle.fill")
                    .harborFont(10)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("记录已暂停")
            }

            Spacer(minLength: 6)

            Button {
                cancelHoverPreview()
                withAnimation(reduceMotion ? nil : NotchPanelMotion.spring(reduceMotion: false)) {
                    vm.isClipboardExpanded.toggle()
                }
            } label: {
                menuCapsule(vm.isClipboardExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(NotchControlStyle())
            .help(vm.isClipboardExpanded ? "收起剪贴板" : "展开大屏剪贴板查找")
            .accessibilityLabel(vm.isClipboardExpanded ? "收起剪贴板" : "展开大屏剪贴板查找")

            clipboardMenu
        }
        .frame(height: 21)
    }

    private var expandedFilteredItems: [ClipboardHistoryEntry] {
        let query = expandedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.items.filter { entry in
            guard filter.matches(entry) else { return false }
            guard !query.isEmpty else { return true }
            return entry.title.lowercased().contains(query)
                || (entry.selectableText ?? "").lowercased().contains(query)
                || entry.kindLabel.lowercased().contains(query)
        }
    }

    private var inPlaceExpandedBrowser: some View {
        let items = expandedFilteredItems
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                HarborIcon(systemName: "magnifyingglass")
                    .harborFont(11.5, weight: .medium)
                    .foregroundStyle(.secondary)
                TextField("搜索剪贴板历史、文本或文件名…", text: $expandedSearchText)
                    .textFieldStyle(.plain)
                    .harborFont(12)
                if !expandedSearchText.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : HarborMotion.snappy) {
                            expandedSearchText = ""
                        }
                    } label: {
                        HarborIcon(systemName: "xmark.circle.fill")
                            .harborFont(11)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清除搜索")
                    .accessibilityLabel("清除搜索")
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
                }
                Text("\(items.count) 条")
                    .harborFont(10, weight: .medium)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : HarborMotion.quick, value: items.count)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.6)
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(ClipboardFilter.allCases) { option in
                        let selected = filter == option
                        Button {
                            withAnimation(reduceMotion ? nil : HarborMotion.glide) {
                                filter = option
                            }
                        } label: {
                            HStack(spacing: 4) {
                                HarborIcon(systemName: option.systemImage)
                                    .harborFont(9.5, weight: .semibold)
                                Text(option.title)
                                    .harborFont(10.5, weight: selected ? .semibold : .medium)
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 8.5)
                            .frame(height: 24)
                            .background {
                                if selected {
                                    Capsule(style: .continuous)
                                        .fill(Color.primary.opacity(0.16))
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.65)
                                        )
                                        .matchedGeometryEffect(id: "clipboardFilterPill", in: filterPillNS)
                                } else {
                                    Capsule(style: .continuous)
                                        .fill(Color.primary.opacity(0.055))
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
                                        )
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 1)
                .padding(.vertical, 1)
                .background(HarborHideNativeScrollbars())
            }
            .background(ShelfHorizontalWheelBridge())
            .scrollIndicators(.never)
            .frame(height: 26)

            if items.isEmpty {
                let hasActiveFilter = !expandedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all
                VStack(spacing: 7) {
                    HarborIcon(systemName: hasActiveFilter ? "magnifyingglass" : "doc.on.clipboard")
                        .harborFont(22, weight: .light)
                        .foregroundStyle(.secondary)
                    Text(!expandedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "未找到匹配的剪贴板条目"
                         : (filter != .all ? "当前分类暂无记录" : "暂无剪贴板记录"))
                        .harborFont(12, weight: .medium)
                        .foregroundStyle(.secondary)
                    if hasActiveFilter {
                        Button("重置筛选") {
                            withAnimation(reduceMotion ? nil : HarborMotion.glide) {
                                expandedSearchText = ""
                                filter = .all
                            }
                        }
                        .buttonStyle(.plain)
                        .harborFont(11, weight: .semibold)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.09), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 6) {
                        ForEach(items) { entry in
                            ExpandedClipboardHistoryRow(
                                entry: entry,
                                isCopied: copiedEntryID == entry.id,
                                onCopy: { _ = copy(entry) }
                            )
                            .contextMenu {
                                Button { store.togglePin(entry) } label: {
                                    Label(entry.isPinned ? "取消固定" : "固定此条", systemImage: entry.isPinned ? "pin.slash" : "pin")
                                }
                                .disabled(!store.canManagePins)
                                Button(role: .destructive) { store.remove(entry) } label: {
                                    Label("删除此条", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                    .padding(.horizontal, 1)
                    .background(HarborHideNativeScrollbars())
                }
                .scrollIndicators(.never)
                .modifier(HarborTransientScrollbarModifier(axis: .vertical))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var clipboardMenu: some View {
        Menu {
            ForEach(ClipboardFilter.allCases) { option in
                Button {
                    filter = option
                } label: {
                    Label(
                        option.title,
                        systemImage: filter == option ? "checkmark" : option.systemImage
                    )
                }
                .help("只看\(option.title)")
                .accessibilityLabel("只看\(option.title)")
            }
            Divider()
            if let statusText { Text(statusText) }
            Button {
                if store.isPaused {
                    store.resume()
                } else {
                    store.pause()
                }
            } label: {
                Label(
                    store.isPaused ? "恢复记录" : "暂停记录",
                    systemImage: store.isPaused ? "play.circle" : "pause.circle"
                )
            }
            .disabled(!store.isRecordingEnabled)
            .help(store.isPaused ? "恢复记录剪贴板" : "暂停记录剪贴板")
            .accessibilityLabel(store.isPaused ? "恢复记录" : "暂停记录")

            Divider()

            if store.items.contains(where: \.isPinned) {
                Button(role: .destructive) {
                    store.clearUnpinned()
                } label: {
                    Label("清理未固定项", systemImage: "trash")
                }
                .disabled(!store.canManagePins || store.items.allSatisfy(\.isPinned))
            }

            Button(role: .destructive) {
                store.clear()
            } label: {
                Label("清空全部历史", systemImage: "trash")
            }
            .disabled(!canClearHistory)
            .help("清空剪贴板历史，不影响系统剪贴板")
            .accessibilityLabel("清空全部历史")
        } label: {
            menuCapsule("ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("剪贴板筛选与管理")
        .accessibilityLabel("剪贴板筛选与管理")
        .accessibilityValue(filter.title)
    }

    private func menuCapsule(_ systemName: String) -> some View {
        ZStack {
            NotchControlSurface(shape: Capsule())
                .frame(width: 32, height: 26)
            HarborIcon(systemName: systemName)
                .harborFont(11, weight: .semibold)
        }
        .frame(width: 32, height: 26)
        .contentShape(Rectangle())
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ items: [ClipboardHistoryEntry]) -> some View {
        Group {
        if items.isEmpty {
            emptyState
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: cardSpacing) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                            card(for: entry)
                                .id(entry.id)
                                // Only the newest card gets the lift-and-fade.
                                // Running it on every row made the whole strip
                                // twitch on each copy, which read as a broken
                                // refresh rather than an arrival.
                                .transition(index == 0 ? AnyTransition.harborListRow(index: 0) : .opacity)
                        }
                    }
                    // Keyed on the count: adding or removing a card animates,
                    // while an in-place change (pin, OCR filling in, shelf
                    // state) repaints instantly instead of replaying entrances.
                    .harborAnimation(HarborMotion.snappy, value: items.count)
                    .padding(.horizontal, 1)
                    .background(ClipboardWheelScrollBridge(
                        savedOffset: { [category = filter.rawValue] in savedOffset(for: items, category: category) },
                        onOffsetChanged: { [category = filter.rawValue] offset in
                            rememberOffset(offset, in: items, category: category)
                        },
                        onScrollingChanged: cardScrollingChanged
                    ))
                    .background { clearSelectionSurface }
                }
                .scrollIndicators(.never)
                .modifier(HarborTransientScrollbarModifier(axis: .horizontal))
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .frame(height: resolvedCardHeight)
                .reservesHorizontalNotchScrolling()
            }
            .id(filter)
            // Switching filters rebuilds the strip; without a fade the old
            // cards vanish and the new ones appear in the same frame.
            .transition(.opacity)
        }
        }
        .animation(reduceMotion ? nil : HarborMotion.snappy, value: filter)
        .animation(reduceMotion ? nil : HarborMotion.settle, value: items.isEmpty)
    }

    private var resolvedCardHeight: CGFloat {
        guard let vh = viewportHeight else { return 56 }
        return max(56, min(94, vh - 30))
    }
    private var cardStride: CGFloat { cardWidth + cardSpacing }

    private func savedOffset(for items: [ClipboardHistoryEntry], category: String) -> CGFloat {
        guard let saved = store.carouselPositions[category] else { return 0 }
        guard let index = items.firstIndex(where: { $0.id == saved.entryID }) else { return saved.offset }
        return CGFloat(index) * cardStride + saved.inset
    }

    private func rememberOffset(_ offset: CGFloat, in items: [ClipboardHistoryEntry], category: String) {
        guard offset.isFinite, offset >= 0, !items.isEmpty else { return }
        let index = Int(min(offset / cardStride, CGFloat(items.count - 1)))
        store.carouselPositions[category] = (items[index].id, offset - CGFloat(index) * cardStride, offset)
    }

    private var emptyMessage: String {
        if filter == .pinned { return "右键点击条目即可固定" }
        if store.isPaused { return "记录已暂停" }
        if !store.items.isEmpty { return "此分类暂无内容" }
        return "复制文字、图片或文件后会出现在这里"
    }

    private var emptyState: some View {
        HarborEmptyState(symbol: store.isPaused ? "pause.circle" : "doc.on.clipboard",
                         title: emptyMessage)
            .frame(height: 74)
    }

    private func card(for entry: ClipboardHistoryEntry) -> some View {
        let cardH = resolvedCardHeight
        let previewH = max(31, cardH - 25)
        return Button {
            copyCard(entry, whole: NSEvent.modifierFlags.contains(.option))
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                preview(for: entry, textLineLimit: previewH >= 52 ? 3 : 2)
                    .frame(width: 154, height: previewH, alignment: .topLeading)
                    .clipped()

                HStack(spacing: 4) {
                    Text(entry.kindLabel)
                        .harborFont(10, weight: .semibold, design: .rounded)
                        .foregroundStyle(.primary.opacity(0.85))
                        .sharedGlassForeground()
                    if entry.isPinned {
                        HarborIcon(systemName: "pin.fill")
                            .harborFont(9, weight: .medium)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 2)
                    if copiedEntryID == entry.id {
                        Label("已复制", systemImage: "checkmark")
                            .harborFont(9, weight: .semibold)
                            .foregroundStyle(.primary)
                            .transition(.opacity)
                    } else if store.hasSelectedText(entry) {
                        Label("已选", systemImage: "checkmark")
                            .harborFont(9, weight: .semibold)
                            .foregroundStyle(.secondary)
                    }
                    if shelfBusyEntryID == entry.id {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.6)
                            .frame(width: 10, height: 10)
                    }
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(width: cardWidth, height: cardH, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(previewID == entry.id ? 0.11 : 0.052))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(previewID == entry.id ? 0.24 : 0.10), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: previewID == entry.id)
            .animation(reduceMotion ? nil : HarborMotion.snappy, value: copiedEntryID == entry.id)
            .harborShine(shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                         active: copiedEntryID == entry.id, intensity: 0.22, duration: 0.38)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(NotchControlStyle())
        .overlay {
            let layout = previewID == entry.id ? ClipboardPreviewLayout(entry: entry) : nil
            ClipboardCardDragSource(
                onClick: { copyCard(entry, whole: $0) },
                prepareDrag: { whole in
                    guard let payload = store.dragPayload(for: entry, whole: whole) else {
                        store.report("无法拖出此条剪贴板内容", isError: true)
                        return nil
                    }
                    vm.clipboardPendingSelectionID = nil
                    cancelHoverPreview()
                    let renderer = ImageRenderer(content: ClipboardDragGhost(entry: entry, item: payload.items[0]))
                    renderer.scale = 2
                    return ClipboardCardDragSource.Payload(items: payload.items, lease: payload.lease,
                                                           preview: renderer.nsImage)
                },
                onDrop: { store.markUsed(entry) },
                preview: layout.map { hoverPreview(for: entry, layout: $0) },
                previewSize: layout?.size,
                animatesPreview: !reduceMotion,
                onPreviewClosed: { closePreview(entry.id) }
            )
            .accessibilityHidden(true)
        }
        .onHover { inside in hoverCard(entry.id, inside: inside) }
        .onDisappear {
            if cardHover.id == entry.id { hoverCard(entry.id, inside: false) }
            if previewID == entry.id { closePreview(entry.id) }
        }
        .contextMenu {
            Button {
                store.togglePin(entry)
            } label: {
                Label(entry.isPinned ? "取消固定" : "固定此条",
                      systemImage: entry.isPinned ? "pin.slash" : "pin")
            }
            .disabled(!store.canManagePins)

            if boringShelf {
                Button {
                    addToShelf(entry)
                } label: {
                    Label("加入文件架", systemImage: "tray.and.arrow.down")
                }
                .disabled(shelfBusyEntryID != nil)
                .help("把此条加入文件架")
                .accessibilityLabel("加入文件架")
            }
            Button(role: .destructive) {
                store.remove(entry)
            } label: {
                Label("删除此条", systemImage: "trash")
            }
            .help("从历史中删除此条")
            .accessibilityLabel("删除此条")
        }
        .help(store.hasSelectedText(entry) ? "点击复制选中文字；按住 ⌥ 可复制或拖出整段" : "点击复制，按住拖到其他应用")
        .accessibilityLabel("\(entry.kindLabel)：\(entry.title)")
        .accessibilityValue(entry.isPinned ? "已固定" : "")
        .accessibilityHint(store.hasSelectedText(entry) ? "点击复制选中文字" : "点击复制整条")
    }

    private func hoverPreview(for entry: ClipboardHistoryEntry, layout: ClipboardPreviewLayout) -> some View {
        ClipboardExpandedPreview(entry: entry, layout: layout, selection: store.textSelection(for: entry),
                                 onCopy: { copy(entry) },
                                 onCopySelection: { copySelectedTextNow(entry) },
                                 onSelect: { range, toggles in
            if let pending = vm.clipboardPendingSelectionID, pending != entry.id {
                store.clearTextSelection(id: pending)
            }
            store.selectText(from: entry, range: range, toggles: toggles)
            vm.clipboardPendingSelectionID = store.hasSelectedText(entry) ? entry.id : nil
        }, onClearSelection: clearSelection, onRecognizeImage: { store.recognizeImageText(for: entry.id) })
            .environment(\.colorScheme, previewColorScheme ?? colorScheme)
            .preferredColorScheme(previewColorScheme)
            .onHover { inside in
                guard previewID == entry.id else { return }
                hoveredPreviewID = inside ? entry.id : nil
                if inside { hidePreviewTask?.cancel() }
                else { schedulePreviewClose(entry.id) }
            }
    }

    private var clearSelectionSurface: some View {
        Rectangle().fill(.clear).contentShape(Rectangle())
            .onTapGesture { clearSelection() }
            .accessibilityHidden(true)
    }

    private func clearSelection() {
        vm.clipboardPendingSelectionID = nil
        store.clearTextSelections()
    }

    private func hoverCard(_ id: UUID, inside: Bool) {
        if inside { cardHover.id = id }
        else if cardHover.id == id { cardHover.id = nil }
        guard !cardHover.scrolling else { return }
        if inside {
            hidePreviewTask?.cancel()
            showPreviewTask?.cancel()
            if let previewID, previewID != id { closePreview(previewID) }
            guard previewID != id else { return }
            store.recognizeImageText(for: id)
            showPreviewTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(170))
                guard !Task.isCancelled, cardHover.id == id, !cardHover.scrolling,
                      vm.notchState == .open, !vm.systemIslandPresentationActive,
                      NSEvent.pressedMouseButtons == 0 else { return }
                vm.isClipboardPreviewActive = true
                previewID = id
            }
        } else {
            if cardHover.id == nil { showPreviewTask?.cancel() }
            if previewID == id { schedulePreviewClose(id) }
        }
    }

    private func cardScrollingChanged(_ scrolling: Bool) {
        cardHover.scrolling = scrolling
        if scrolling {
            showPreviewTask?.cancel()
            hidePreviewTask?.cancel()
            if let previewID { closePreview(previewID) }
        } else if let id = cardHover.id {
            hoverCard(id, inside: true)
        }
    }

    private func schedulePreviewClose(_ id: UUID) {
        hidePreviewTask?.cancel()
        hidePreviewTask = Task { @MainActor in
            // Leave enough time to move from the card across the popover tip.
            try? await Task.sleep(for: .milliseconds(250))
            while !Task.isCancelled, NSEvent.pressedMouseButtons != 0 {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled, cardHover.id != id, hoveredPreviewID != id else { return }
            closePreview(id)
        }
    }

    private func closePreview(_ id: UUID) {
        guard previewID == id else { return }
        commitPendingSelectionIfNeeded(for: id)
        previewID = nil
        hoveredPreviewID = nil
        vm.isClipboardPreviewActive = false
    }

    private func commitPendingSelectionIfNeeded(for id: UUID? = nil) {
        guard let pending = vm.clipboardPendingSelectionID else { return }
        if let id, pending != id { return }
        vm.clipboardPendingSelectionID = nil
        if store.copySelectedText(id: pending) {
            store.clearTextSelection(id: pending)
            showCopyFeedback(pending)
        }
    }

    @discardableResult
    private func copySelectedTextNow(_ entry: ClipboardHistoryEntry) -> Bool {
        guard store.copyFromCard(entry, whole: false) else { return false }
        vm.clipboardPendingSelectionID = nil
        store.clearTextSelection(id: entry.id)
        showCopyFeedback(entry.id)
        if previewID == entry.id { closePreview(entry.id) }
        return true
    }

    private func cancelHoverPreview() {
        showPreviewTask?.cancel()
        hidePreviewTask?.cancel()
        cardHover.id = nil
        if let previewID { closePreview(previewID) }
    }

    @ViewBuilder
    private func preview(for entry: ClipboardHistoryEntry, textLineLimit: Int = 2) -> some View {
        switch entry.kind {
        case .text:
            Text(entry.previewText).notchReadableText()
                .harborFont(11, weight: .regular, design: .rounded)
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(textLineLimit)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .image:
            if let thumbnail = entry.thumbnailData, let image = NSImage(data: thumbnail) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                HarborIcon(systemName: "photo")
                    .harborFont(18, weight: .light)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        case .files:
            let names = entry.fileDisplayNames
            HStack(alignment: .center, spacing: 4) {
                HarborIcon(systemName: names.count > 1 ? "doc.on.doc" : "doc")
                    .harborFont(15, weight: .light)
                    .foregroundStyle(.secondary)
                ForEach(Array(names.prefix(1).enumerated()), id: \.offset) { _, name in
                    Text(name).notchReadableText()
                        .harborFont(11, weight: .medium, design: .rounded)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if names.count > 1 {
                    Text("等 \(names.count) 个文件")
                        .harborFont(10, weight: .regular, design: .rounded)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Actions

    private func copyCard(_ entry: ClipboardHistoryEntry, whole: Bool) {
        guard store.copyFromCard(entry, whole: whole) else { return }
        vm.clipboardPendingSelectionID = nil
        if previewID == entry.id { closePreview(entry.id) }
        showCopyFeedback(entry.id)
    }

    @discardableResult
    private func copy(_ entry: ClipboardHistoryEntry) -> Bool {
        guard store.copy(entry) else { return false }
        vm.clipboardPendingSelectionID = nil
        if previewID == entry.id { closePreview(entry.id) }
        showCopyFeedback(entry.id)
        return true
    }

    private func showCopyFeedback(_ id: UUID) {
        onCopied()
        copyFeedbackTask?.cancel()
        copiedEntryID = id
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, copiedEntryID == id else { return }
            copiedEntryID = nil
        }
    }

    private func addToShelf(_ entry: ClipboardHistoryEntry) {
        guard boringShelf, shelfBusyEntryID == nil else { return }

        let providers = store.itemProviders(for: entry)
        guard !providers.isEmpty else {
            store.report("加入文件架失败", isError: true)
            return
        }

        shelfBusyEntryID = entry.id
        ShelfStateViewModel.shared.beginLoading()

        // Restored file entries carry sandbox bookmarks; keep the scope alive
        // until the async shelf copy has actually finished reading.
        let lease = store.fileAccessLease(for: entry)

        Task { @MainActor in
            defer {
                lease?.release()
                ShelfStateViewModel.shared.endLoading()
                shelfBusyEntryID = nil
            }

            let shelfItems = await ShelfDropService.items(from: providers)
            guard !shelfItems.isEmpty else {
                store.report("加入文件架失败", isError: true)
                return
            }

            ShelfStateViewModel.shared.add(shelfItems)
            if shelfItems.count < providers.count {
                store.report("已加入 \(shelfItems.count)/\(providers.count) 项到文件架")
            } else {
                store.report("已加入文件架")
            }
        }
    }
}

private struct ClipboardDragGhost: View {
    let entry: ClipboardHistoryEntry
    let item: NSPasteboardItem

    var body: some View {
        switch entry.kind {
        case .text:
            Text(verbatim: String((item.string(forType: .string) ?? "").prefix(240)))
                .harborFont(15, weight: .semibold)
                .lineLimit(3)
                .frame(maxWidth: 228, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.white.opacity(0.9))
                .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                .padding(5)
        case .image(let content):
            if let image = NSImage(data: content.thumbnailData ?? content.pngData) {
                let scale = min(112 / image.size.width, 80 / image.size.height, 1)
                Image(nsImage: image)
                    .resizable()
                    .frame(width: image.size.width * scale, height: image.size.height * scale)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .opacity(0.88)
                    .shadow(color: .black.opacity(0.32), radius: 4, y: 2)
                    .padding(5)
            }
        case .files:
            DragPreviewView(thumbnail: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil),
                            displayName: entry.title)
        }
    }
}

/// Like the Shelf's AppKit drag source, this supports multiple drag items and
/// holds file scopes through the drop. Only left presses inside the card are
/// claimed, leaving scrolling, hover and the SwiftUI context menu alone.
private struct ClipboardCardDragSource<Preview: View>: NSViewRepresentable {
    struct Payload {
        let items: [NSPasteboardItem]
        let lease: ClipboardFileAccessLease?
        let preview: NSImage?
    }

    let onClick: (Bool) -> Void
    let prepareDrag: (Bool) -> Payload?
    let onDrop: () -> Void
    let preview: Preview?
    let previewSize: CGSize?
    let animatesPreview: Bool
    let onPreviewClosed: () -> Void

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) {
        view.onClick = onClick
        view.prepareDrag = prepareDrag
        view.onDrop = onDrop
        view.onPreviewClosed = onPreviewClosed
        view.updatePreview(preview, size: previewSize, animates: animatesPreview)
    }

    static func dismantleNSView(_ view: DragView, coordinator: ()) {
        view.updatePreview(nil, size: nil, animates: false)
    }

    final class DragView: NSView, NSDraggingSource, NSPopoverDelegate {
        var onClick: ((Bool) -> Void)?
        var prepareDrag: ((Bool) -> Payload?)?
        var onDrop: (() -> Void)?
        var onPreviewClosed: (() -> Void)?
        private var hoverPopover: NSPopover?
        private var pressPoint: NSPoint?
        private var lease: ClipboardFileAccessLease?
        private var completeDrop: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            if let event = NSApp.currentEvent,
               event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                return nil // Let the card's SwiftUI context menu handle this press.
            }
            return super.hitTest(point)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        func updatePreview(_ preview: Preview?, size: CGSize?, animates: Bool) {
            guard let preview, let size else {
                let previous = hoverPopover
                hoverPopover = nil
                previous?.animates = animates
                previous?.close()
                return
            }
            if let host = hoverPopover?.contentViewController as? NSHostingController<Preview> {
                host.rootView = preview
                if let popover = hoverPopover, popover.contentSize != size { popover.contentSize = size }
                return
            }

            let host = NSHostingController(rootView: preview)
            host.sizingOptions = []
            let popover = NSPopover()
            // SwiftUI's automatically dismissed popover can consume the
            // initial press on the card. The hover timer already owns dismissal.
            popover.behavior = .applicationDefined
            popover.animates = animates
            popover.contentViewController = host
            popover.contentSize = size
            popover.delegate = self
            hoverPopover = popover
            DispatchQueue.main.async { [weak self, weak popover] in
                guard let self, let popover, self.hoverPopover === popover, self.window != nil else { return }
                popover.show(relativeTo: self.bounds, of: self, preferredEdge: .minY)
            }
        }

        func popoverDidClose(_ notification: Notification) {
            guard let closed = notification.object as? NSPopover, hoverPopover === closed else { return }
            hoverPopover = nil
            onPreviewClosed?()
        }

        override func mouseDown(with event: NSEvent) {
            pressPoint = event.locationInWindow
        }

        override func mouseUp(with event: NSEvent) {
            let wasPressed = pressPoint != nil
            pressPoint = nil
            if wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) {
                onClick?(event.modifierFlags.contains(.option))
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pressPoint else { return }
            let location = event.locationInWindow
            guard hypot(location.x - pressPoint.x, location.y - pressPoint.y) >= 5 else { return }
            self.pressPoint = nil
            guard let payload = prepareDrag?(event.modifierFlags.contains(.option)) else { return }
            lease = payload.lease
            completeDrop = onDrop
            let pointer = convert(location, from: nil)
            let itemSize = payload.preview?.size ?? NSSize(width: 60, height: 40)
            let frame = NSRect(x: pointer.x + 8, y: pointer.y - itemSize.height - 6,
                               width: itemSize.width, height: itemSize.height)
            let dragItems = payload.items.enumerated().map { index, writer in
                let item = NSDraggingItem(pasteboardWriter: writer)
                item.setDraggingFrame(frame.offsetBy(dx: CGFloat(min(index, 3)) * 4, dy: 0),
                                      contents: payload.preview)
                return item
            }
            ShelfSelectionModel.shared.beginDrag()
            beginDraggingSession(with: dragItems, event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            lease?.release()
            lease = nil
            ShelfSelectionModel.shared.endDrag()
            (window as? BoringNotchSkyLightWindow)?.refreshMouseRouting()
            if operation.contains(.copy) { completeDrop?() }
            completeDrop = nil
        }
    }
}

enum NotchPreviewPaper {
    static func color(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.087, green: 0.102, blue: 0.132)
            : Color(red: 0.973, green: 0.978, blue: 0.988)
    }
}

// === CLIPBOARD_PREVIEW_LAYOUT_BEGIN ===
/// Typesets recognised image text: paragraph reflow from the OCR pass, then
/// block styles (short headings, bullet/numbered items, body copy) without
/// changing a single character, so selection ranges still copy verbatim.
private enum ClipboardOCRDisplay {
    static let bodyFont = NSFont.systemFont(ofSize: 13)
    static let headingFont = NSFont.systemFont(ofSize: 14.5, weight: .semibold)

    static func attributed(_ text: String, dark: Bool) -> NSAttributedString {
        let ink = dark
            ? NSColor(srgbRed: 0.91, green: 0.93, blue: 0.97, alpha: 1)
            : NSColor(srgbRed: 0.12, green: 0.16, blue: 0.22, alpha: 1)
        let secondary = ink.withAlphaComponent(dark ? 0.72 : 0.66)
        // Every character of the recognised text survives typesetting, blank
        // lines included, so UTF-16 ranges measured on the plain string stay
        // valid here and selection still copies verbatim.
        let styled = NSMutableAttributedString(string: text, attributes: [.font: bodyFont, .foregroundColor: ink])
        guard !text.isEmpty else { return styled }
        let source = text as NSString

        let filled = blocks(in: source).compactMap { block -> (block: NSRange, trimmed: NSRange)? in
            guard let trimmed = trimmedRange(in: block, source: source) else { return nil }
            return (block, trimmed)
        }

        for (index, chunk) in filled.enumerated() {
            let blockText = source.substring(with: chunk.trimmed)
            let isHeading = heading(blockText, index: index, total: filled.count)
            let isItem = item(blockText)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = isHeading ? 4.5 : 4
            paragraph.minimumLineHeight = isHeading ? 21 : 19
            paragraph.paragraphSpacing = isHeading ? 5 : 8
            if isItem {
                paragraph.headIndent = 15
                paragraph.firstLineHeadIndent = 0
                paragraph.paragraphSpacing = 3
            }
            if index == filled.count - 1 { paragraph.paragraphSpacing = 0 }
            styled.addAttribute(.paragraphStyle, value: paragraph, range: chunk.block)
            styled.addAttributes([
                .font: isHeading ? headingFont : bodyFont,
                .foregroundColor: isHeading ? ink : (isItem ? secondary : ink),
            ], range: chunk.trimmed)
        }
        return styled
    }

    /// Blocks end at a blank line; the separator keeps its characters so the
    /// styled string mirrors the source one for one.
    private static func blocks(in source: NSString) -> [NSRange] {
        var blocks: [NSRange] = []
        var cursor = 0
        while cursor < source.length {
            let separator = source.range(of: "\n\n", options: [],
                                         range: NSRange(location: cursor, length: source.length - cursor))
            let end = separator.location == NSNotFound ? source.length : separator.location
            if end > cursor { blocks.append(NSRange(location: cursor, length: end - cursor)) }
            cursor = separator.location == NSNotFound ? source.length : NSMaxRange(separator)
        }
        return blocks
    }

    private static func trimmedRange(in range: NSRange, source: NSString) -> NSRange? {
        let whitespace = CharacterSet.whitespacesAndNewlines
        let first = source.rangeOfCharacter(from: whitespace.inverted, range: range)
        let last = source.rangeOfCharacter(from: whitespace.inverted, options: .backwards, range: range)
        guard first.location != NSNotFound, last.location != NSNotFound else { return nil }
        let start = first.location
        let end = NSMaxRange(last)
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    static func height(_ text: String, width: CGFloat, limit: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 26 }
        let sample = String(text.prefix(700))
        guard sample.endIndex == text.endIndex else { return limit }
        let rect = attributed(sample, dark: true).boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return min(limit, max(26, ceil(rect.height) + 6))
    }

    private static func heading(_ block: String, index: Int, total: Int) -> Bool {
        guard block.count <= 26, !block.contains("\n") else { return false }
        guard !block.hasPrefix("http"), !item(block) else { return false }
        // A heading does not end a sentence.
        let terminators: Set<Character> = ["。", "．", ".", "！", "!", "？", "?", "，", ",", "、", "；", ";", "：", ":"]
        if let last = block.last, terminators.contains(last) { return false }
        if total == 1 { return false }
        return index == 0 || index < total - 1
    }

    private static func item(_ block: String) -> Bool {
        guard let first = block.first else { return false }
        if "•·▪◦–—*".contains(first) { return true }
        let scalars = Array("①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳")
        if scalars.contains(first) { return true }
        return block.range(of: #"^([0-9]{1,2}[.、)）]|[（(][0-9]{1,2}[）)])"#, options: .regularExpression) != nil
    }
}

struct ClipboardPreviewLayout {
    static let widths: ClosedRange<CGFloat> = 176...352
    static let heights: ClosedRange<CGFloat> = 66...344
    /// The picture's opening height inside an image preview; the wheel can
    /// trade this against the OCR text afterwards.
    static let imageCap: CGFloat = 168
    static let padding: CGFloat = 10
    static let chromeHeight: CGFloat = 50
    static let spacing: CGFloat = 6
    static let font = NSFont.systemFont(ofSize: 13)

    let size: CGSize
    let bodyHeight: CGFloat
    let imageHeight: CGFloat
    let textHeight: CGFloat

    var contentWidth: CGFloat { size.width - 2 * Self.padding }

    init(text: String? = nil, imageSize: CGSize? = nil, fileNames: [String] = [], recognized: Bool = false) {
        let source = text ?? ""
        let limit = Self.widths.upperBound - 2 * Self.padding
        let width = Self.clamp(max(Self.naturalWidth(source, limit: limit),
                                   fileNames.prefix(8).map { Self.naturalWidth($0, limit: limit) + 21 }.max() ?? 0,
                                   imageSize.map { $0.width * min(1, Self.imageCap / max(1, $0.height)) } ?? 0)
                               + 2 * Self.padding, to: Self.widths)
        let contentWidth = width - 2 * Self.padding
        let bodyBudget = Self.heights.upperBound - Self.chromeHeight
        if let imageSize {
            imageHeight = max(1, min(Self.imageCap, imageSize.height,
                                     contentWidth * imageSize.height / max(1, imageSize.width)))
            textHeight = source.isEmpty ? 17 : Self.measuredTextHeight(source, width: contentWidth,
                limit: bodyBudget - imageHeight - Self.spacing, recognized: recognized)
            bodyHeight = imageHeight + Self.spacing + textHeight
        } else if !fileNames.isEmpty {
            imageHeight = 0
            textHeight = 0
            bodyHeight = min(bodyBudget, fileNames.prefix(14).reduce(CGFloat(0)) { total, name in
                total + Self.measuredTextHeight(name, width: contentWidth - 21, limit: bodyBudget) + 4
            })
        } else {
            imageHeight = 0
            textHeight = Self.measuredTextHeight(source, width: contentWidth, limit: bodyBudget)
            bodyHeight = textHeight
        }
        size = CGSize(width: width, height: Self.clamp(Self.chromeHeight + bodyHeight, to: Self.heights))
    }

    private static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        min(range.upperBound, max(range.lowerBound, ceil(value)))
    }

    private static func naturalWidth(_ text: String, limit: CGFloat) -> CGFloat {
        let sample = text.prefix(320)
        if sample.endIndex != text.endIndex { return limit }
        return sample.split(whereSeparator: \.isNewline).reduce(0) { widest, line in
            let raw = (String(line) as NSString).size(withAttributes: [.font: font]).width
            return max(widest, min(limit, 12 + raw * 1.18))
        }
    }

    private static func measuredTextHeight(_ text: String, width: CGFloat, limit: CGFloat,
                                           recognized: Bool = false) -> CGFloat {
        if recognized {
            return ClipboardOCRDisplay.height(text, width: (width - 12) / 1.17, limit: max(26, limit))
        }
        let sample = text.prefix(700)
        guard sample.endIndex == text.endIndex else { return limit }
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 20
        paragraph.lineSpacing = 5
        let rect = (String(sample) as NSString).boundingRect(
            with: CGSize(width: max(1, (width - 12) / 1.17), height: limit),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: paragraph]
        )
        return clamp(rect.height + 8, to: 26...max(26, limit))
    }
}
// === CLIPBOARD_PREVIEW_LAYOUT_END ===

private extension ClipboardPreviewLayout {
    init(entry: ClipboardHistoryEntry) {
        switch entry.kind {
        case .text(let payload): self.init(text: payload.text)
        case .image(let payload):
            self.init(text: payload.recognizedText,
                      imageSize: CGSize(width: payload.pixelWidth, height: payload.pixelHeight),
                      recognized: true)
        case .files: self.init(fileNames: entry.fileDisplayNames)
        }
    }
}

/// Hover previews used to draw the list thumbnail, which is capped at 192 px,
/// so a 330 pt popover upscaled it into mush. Decode a preview-sized copy from
/// the full capture instead, cached per entry and pixel width.
private enum ClipboardPreviewImage {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    static func image(for content: ClipboardImageContent, id: UUID, width: CGFloat) -> NSImage? {
        let pixel = max(1, Int((width * 2).rounded(.up)))
        let key = "\(id.uuidString)#\(pixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        func fallback() -> NSImage? { content.thumbnailData.flatMap(NSImage.init(data:)) }
        guard let source = CGImageSourceCreateWithData(content.pngData as CFData, nil) else { return fallback() }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return fallback()
        }
        let image = NSImage(cgImage: decoded,
                            size: NSSize(width: CGFloat(decoded.width) / 2, height: CGFloat(decoded.height) / 2))
        cache.setObject(image, forKey: key, cost: decoded.bytesPerRow * decoded.height)
        return image
    }
}

private struct ClipboardExpandedPreview: View {
    let entry: ClipboardHistoryEntry
    let layout: ClipboardPreviewLayout
    let selection: [NSRange]
    let onCopy: () -> Bool
    let onCopySelection: () -> Bool
    let onSelect: (NSRange, Bool) -> Void
    let onClearSelection: () -> Void
    let onRecognizeImage: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var presented = false
    @State private var copyFailed = false
    /// Height share between the picture and its recognised text. Scrolling
    /// inside the preview trades space instead of resizing the panel.
    @State private var imageShare: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: ClipboardPreviewLayout.spacing) {
            HStack(spacing: 7) {
                HarborIcon(systemName: icon)
                    .harborFont(11, weight: .semibold)
                    .frame(width: 24, height: 24)
                    .background(.primary.opacity(0.07), in: .rect(cornerRadius: 7))
                    .accessibilityHidden(true)
                Text(entry.kindLabel).font(.caption.weight(.semibold))
                Spacer()
                if copyFailed {
                    Text("复制失败").font(.caption2).foregroundStyle(.red)
                } else if entry.selectableText?.isEmpty == false {
                    if selection.isEmpty {
                        Label("点选或拖选", systemImage: "cursorarrow")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(.primary.opacity(0.045), in: Capsule())
                    } else {
                        Button {
                            copyFailed = !onCopySelection()
                        } label: {
                            Label("点击或离开复制", systemImage: "checkmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.primary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("点击立即复制选中文字，或移开鼠标自动复制")
                    }
                }
            }
            .frame(height: 24)
            switch entry.kind {
            case .text(let data):
                ClipboardSelectableText(text: data.text, selection: selection,
                                        select: onSelect, clear: onClearSelection, height: layout.textHeight)
                    .accessibilityHint("点选词语或拖选一段；离开灵动岛后复制，点空白处清除")
            case .image(let data):
                if let image = ClipboardPreviewImage.image(for: data, id: entry.id, width: layout.contentWidth) {
                    copyTarget {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: layout.contentWidth, maxHeight: displayedImageHeight)
                            .clipShape(.rect(cornerRadius: 8))
                            .accessibilityLabel(entry.title)
                    }
                }
                if let text = data.recognizedText, !text.isEmpty {
                    ClipboardSelectableText(text: text, selection: selection, select: onSelect,
                                            clear: onClearSelection, height: displayedTextHeight,
                                            typeset: true)
                        .accessibilityHint("点选图片中的文字或链接，离开灵动岛后复制")
                } else {
                    Text(data.recognizedText == nil ? "正在识别图片文字…" : "未识别到文字或链接")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(height: displayedTextHeight, alignment: .topLeading)
                }
            case .files:
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(entry.fileDisplayNames.enumerated()), id: \.offset) { _, name in
                            copyTarget {
                                Label {
                                    Text(verbatim: name)
                                        .fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    HarborIcon(systemName: "doc").foregroundStyle(.secondary)
                                }
                                .harborFont(13)
                            }
                            .accessibilityHint("复制此条中的所有文件")
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(height: layout.bodyHeight, alignment: .topLeading)
            }
        }
        .frame(width: layout.contentWidth, alignment: .leading)
        .padding(ClipboardPreviewLayout.padding)
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .background {
            if entry.selectableText?.isEmpty == false {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onTapGesture { onClearSelection() }
                    .accessibilityHidden(true)
            }
        }
        .background(NotchPreviewPaper.color(for: colorScheme))
        .background {
            if canTuneSplit {
                ClipboardPreviewWheel { deltaY, precise in
                    tuneSplit(deltaY, precise: precise)
                }
            }
        }
        .help(canTuneSplit ? "滚轮调节图片与文字的高度比例" : "")
        .scaleEffect(reduceMotion || presented ? 1 : 0.95, anchor: .top)
        .offset(y: reduceMotion || presented ? 0 : -4)
        .onAppear {
            if case .image(let data) = entry.kind, data.recognizedText == nil { onRecognizeImage() }
            withAnimation(reduceMotion ? nil : HarborMotion.reversible) {
                presented = true
            }
        }
        .accessibilityLabel("剪贴板预览")
    }

    private func copy() { copyFailed = !onCopy() }

    private var canTuneSplit: Bool {
        guard case .image(let data) = entry.kind else { return false }
        return data.recognizedText?.isEmpty == false
    }

    /// The tallest the picture may grow: the body minus a readable text strip.
    private var splitCeiling: CGFloat {
        max(layout.imageHeight, layout.bodyHeight - 40 - ClipboardPreviewLayout.spacing)
    }

    private var displayedImageHeight: CGFloat {
        guard canTuneSplit else { return layout.imageHeight }
        return min(splitCeiling, max(20, layout.imageHeight * imageShare))
    }

    private var displayedTextHeight: CGFloat {
        guard canTuneSplit else { return layout.textHeight }
        return max(20, layout.bodyHeight - displayedImageHeight - ClipboardPreviewLayout.spacing)
    }

    /// Positive wheel deltas raise the picture. At either limit the event is
    /// handed back so the text view can scroll normally.
    private func tuneSplit(_ deltaY: CGFloat, precise: Bool) -> Bool {
        guard canTuneSplit, deltaY.isFinite, deltaY != 0 else { return false }
        let base = layout.imageHeight
        let ceiling = splitCeiling
        guard base.isFinite, base > 0, ceiling.isFinite, ceiling > 20, imageShare.isFinite, imageShare >= 0.24 else {
            return false
        }
        let minHeight = min(ceiling, max(20, base * 0.24))
        let maxHeight = ceiling
        guard minHeight.isFinite, maxHeight > minHeight else { return false }
        let minShare = max(0.24, minHeight / base)
        let maxShare = maxHeight / base
        guard minShare.isFinite, maxShare.isFinite, maxShare > minShare else { return false }

        let currentHeight = min(ceiling, max(20, base * imageShare))
        guard currentHeight.isFinite else { return false }
        let floorTolerance = max(currentHeight.ulp, minHeight.ulp) * 4
        guard currentHeight + floorTolerance >= minHeight else { return false }

        let startShare = min(maxShare, max(minShare, imageShare))
        let step = deltaY * (precise ? 0.0055 : 0.028)
        guard step.isFinite, step != 0 else { return false }
        let candidate = startShare + step
        guard candidate.isFinite else { return false }

        let nextShare = min(maxShare, max(minShare, candidate))
        let nextHeight = min(ceiling, max(20, base * nextShare))
        guard nextHeight.isFinite else { return false }

        let directionalChange = deltaY > 0 ? (nextHeight - currentHeight) : (currentHeight - nextHeight)
        let epsilon = max(currentHeight.ulp, nextHeight.ulp) * 4
        guard directionalChange > epsilon else { return false }

        imageShare = nextShare
        return true
    }

    private func copyTarget<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Button(action: copy) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(NotchControlStyle())
        .help("点击复制此条")
    }

    private var icon: String {
        switch entry.kind {
        case .text: "text.alignleft"
        case .image: "photo"
        case .files: "doc.on.doc"
        }
    }

}

/// Wheel inside the preview trades height between the picture and the text.
/// It only consumes the event when the split can still move, so the text view
/// keeps its own scrolling once either limit is reached.
private struct ClipboardPreviewWheel: NSViewRepresentable {
    let onScroll: (CGFloat, Bool) -> Bool

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.onScroll = onScroll }
    static func dismantleNSView(_ view: WheelView, coordinator: ()) { view.stop() }

    final class WheelView: NSView {
        var onScroll: ((CGFloat, Bool) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.width > 1, self.bounds.height > 1, self.bounds.contains(point) else { return event }
                return self.onScroll?(event.scrollingDeltaY, event.hasPreciseScrollingDeltas) == true ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

// === CLIPBOARD_SELECTION_BEGIN ===
/// Work in UTF-16 so ranges can be passed directly to AppKit.
struct ClipboardTextTokens {
    let text: String
    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let email = try? NSRegularExpression(
        pattern: #"(?i)[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)+"#
    )

    private static let compound = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9]+(?:[-_.][A-Za-z0-9]+)+"#
    )
    private static let terminalMarks = CharacterSet(charactersIn: ",:;!?，。；：！？、")

    func blocks(in visible: NSRange) -> [NSRange] {
        let string = text as NSString
        guard visible.length > 0, NSMaxRange(visible) <= string.length else { return [] }
        // Extremely long single-line clips must not force tokenization of the whole line.
        let line = string.lineRange(for: visible)
        let lower = max(line.location, visible.location - min(512, visible.location - line.location))
        let upper = min(NSMaxRange(line), NSMaxRange(visible) + 512)
        let scope = string.rangeOfComposedCharacterSequences(for: NSRange(location: lower, length: upper - lower))
        let atomicRanges = [Self.links as NSRegularExpression?, Self.email, Self.compound].compactMap { $0 }.reduce(into: [NSRange]()) { ranges, matcher in
            for match in matcher.matches(in: text, range: scope)
                where !ranges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                ranges.append(match.range)
            }
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        guard let range = Range(scope, in: text) else { return atomicRanges }
        let words = tokenizer.tokens(for: range).map { NSRange($0, in: text) }
            .filter { word in !atomicRanges.contains { NSIntersectionRange($0, word).length > 0 } }
            .map { word in
                let end = NSMaxRange(word)
                if end < NSMaxRange(scope) {
                    let next = string.rangeOfComposedCharacterSequence(at: end)
                    let mark = string.substring(with: next)
                    if mark.unicodeScalars.allSatisfy(Self.terminalMarks.contains) {
                        return NSUnionRange(word, next)
                    }
                }
                return word
            }
        return (atomicRanges + words).filter { NSIntersectionRange($0, visible).length > 0 }
            .sorted { $0.location < $1.location }
    }

    func token(at offset: Int) -> NSRange? {
        let string = text as NSString
        guard offset >= 0, offset < string.length else { return nil }
        let cluster = string.rangeOfComposedCharacterSequence(at: offset)
        guard !string.substring(with: cluster).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return blocks(in: string.lineRange(for: cluster)).first { NSLocationInRange(offset, $0) } ?? cluster
    }

    func expanding(_ range: NSRange) -> NSRange? {
        let count = (text as NSString).length
        guard range.location >= 0, range.location < count, range.length > 0,
              range.length <= count - range.location else { return nil }
        let first = token(at: range.location)
        let last = token(at: NSMaxRange(range) - 1)
        let start = min(range.location, first?.location ?? range.location)
        let end = max(NSMaxRange(range), last.map(NSMaxRange) ?? NSMaxRange(range))
        return NSRange(location: start, length: end - start)
    }
}
// === CLIPBOARD_SELECTION_END ===

/// TextKit provides native drag selection and keeps character hit testing
/// aligned with wrapping, bidirectional text and different display scales.
private struct ClipboardSelectableText: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let selection: [NSRange]
    let select: (NSRange, Bool) -> Void
    let clear: () -> Void
    var height: CGFloat = 240
    var typeset = false

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        let view = WordPicker(frame: .zero)
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .systemFont(ofSize: 13)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 6, height: 4)
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel("剪贴板可选文字")
        view.toolTip = "点选或拖选；离开灵动岛后复制"
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? WordPicker else { return }
        let dark = colorScheme == .dark
        if view.string != text || view.darkPalette != dark || view.isTypeset != typeset {
            view.installTokenText(text, dark: dark, typeset: typeset)
        }
        view.pending = selection
        view.selectRange = select
        view.clearSelection = clear
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    final class WordPicker: NSTextView {
        var selectRange: ((NSRange, Bool) -> Void)?
        var clearSelection: (() -> Void)?
        var pending: [NSRange] = [] {
            didSet { if oldValue != pending { needsDisplay = true } }
        }
        private var rollover: NSRange? {
            didSet { if oldValue != rollover { needsDisplay = true } }
        }
        private var pointerTracking: NSTrackingArea?
        private(set) var darkPalette = false
        fileprivate var isTypeset = false
        private var cachedScope: NSRange?
        private var cachedBlocks: [NSRange] = []

        override var string: String {
            didSet {
                cachedScope = nil
                rollover = nil
            }
        }

        fileprivate func installTokenText(_ original: String, dark: Bool, typeset: Bool = false) {
            darkPalette = dark
            isTypeset = typeset
            appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let styled: NSMutableAttributedString
            if typeset {
                styled = NSMutableAttributedString(attributedString: ClipboardOCRDisplay.attributed(original, dark: dark))
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 5
                paragraph.minimumLineHeight = 20
                styled = NSMutableAttributedString(string: original, attributes: [
                    .font: NSFont.systemFont(ofSize: 13),
                    .foregroundColor: dark
                        ? NSColor(srgbRed: 0.91, green: 0.93, blue: 0.97, alpha: 1)
                        : NSColor(srgbRed: 0.12, green: 0.16, blue: 0.22, alpha: 1),
                    .paragraphStyle: paragraph
                ])
            }
            let source = original as NSString
            // Typesetting must not shift characters; if it ever does, skip the
            // spacing pass rather than handing AppKit an out-of-bounds range.
            let styledSource = styled.string as NSString
            // Space neighboring tokens without inserting characters into
            // the string. Long previews still use the same block gutters;
            // avoid an eager full-text token pass for very large clips.
            if source.length <= 24_000, source.length > 0, styledSource.length == source.length {
                let tokens = ClipboardTextTokens(text: original)
                    .blocks(in: NSRange(location: 0, length: source.length))
                styled.beginEditing()
                for token in tokens where NSMaxRange(token) < styledSource.length {
                    let end = NSMaxRange(token)
                    guard end > 0 else { continue }
                    let next = styledSource.rangeOfComposedCharacterSequence(at: end)
                    if styledSource.substring(with: next).rangeOfCharacter(from: .newlines) != nil { continue }
                    styled.addAttribute(.kern, value: 6.5,
                                        range: styledSource.rangeOfComposedCharacterSequence(at: end - 1))
                }
                styled.endEditing()
            }
            cachedScope = nil
            rollover = nil
            textStorage?.setAttributedString(styled)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            pointerTracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseExited(with event: NSEvent) { rollover = nil }
        override func mouseMoved(with event: NSEvent) {
            let index = character(at: convert(event.locationInWindow, from: nil))
            rollover = index.flatMap { offset in cachedBlocks.first { NSLocationInRange(offset, $0) } }
        }

        override func mouseDown(with event: NSEvent) {
            let tokens = ClipboardTextTokens(text: string)
            let clicked = character(at: convert(event.locationInWindow, from: nil))
            setSelectedRange(NSRange(location: clicked ?? 0, length: 0))
            super.mouseDown(with: event) // TextKit tracks the drag and wraps lines.
            let native = selectedRange()
            if native.length > 0, event.clickCount == 1, let range = tokens.expanding(native) {
                selectRange?(range, false)
            } else if let clicked, let range = tokens.token(at: clicked) {
                selectRange?(range, true)
            } else {
                clearSelection?()
            }
            setSelectedRange(NSRange(location: native.location, length: 0))
        }

        override func copy(_ sender: Any?) {
            if let range = ClipboardTextTokens(text: string).expanding(selectedRange()) {
                selectRange?(range, false)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            // The view has no opaque background, so TextKit draws glyphs and
            // its native drag highlight over these per-token blocks.
            defer { super.draw(dirtyRect) }
            guard let layoutManager, let textContainer, !string.isEmpty else { return }
            let origin = textContainerOrigin
            let visible = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
            let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: textContainer)
            guard glyphs.length > 0 else { return }
            let scope = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if cachedScope != scope {
                cachedBlocks = ClipboardTextTokens(text: string).blocks(in: scope)
                cachedScope = scope
            }
            let resting: NSColor = darkPalette ? .white.withAlphaComponent(0.08) : .black.withAlphaComponent(0.058)
            let hover = NSColor.systemBlue.withAlphaComponent(darkPalette ? 0.25 : 0.12)
            let selectedFill = NSColor.systemBlue.withAlphaComponent(darkPalette ? 0.38 : 0.23)
            let selectedOutline = NSColor.systemBlue.withAlphaComponent(darkPalette ? 0.65 : 0.43)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            for token in cachedBlocks {
                let selected = pending.contains { NSIntersectionRange($0, token).length > 0 }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: token, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
                let finalLine = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphRange) - 1, effectiveRange: nil)
                let hasGutter = textStorage?.attribute(.kern, at: NSMaxRange(token) - 1, effectiveRange: nil) != nil
                let usePadding = (string as NSString).length <= 24_000
                layoutManager.enumerateEnclosingRects(forGlyphRange: glyphRange,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { rect, _ in
                    let height = min(19, max(0, rect.height))
                    let leading = usePadding ? -2.0 : 0.75
                    // TextKit includes the trailing kern in its selection rect.
                    let trailing = usePadding ? (hasGutter && finalLine.intersects(rect) ? -4.25 : 2.0) : -0.75
                    let block = CGRect(x: rect.minX + origin.x + leading, y: rect.midY + origin.y - height * 0.5,
                                       width: rect.width + trailing - leading, height: height)
                    guard block.width > 0, block.height > 0 else { return }
                    let chip = NSBezierPath(roundedRect: block, xRadius: 5, yRadius: 5)
                    (selected ? selectedFill : token == self.rollover ? hover : resting).setFill()
                    chip.fill()
                    if selected {
                        selectedOutline.setStroke()
                        chip.lineWidth = 0.7
                        chip.stroke()
                    }
                }
            }
        }

        private func character(at point: NSPoint) -> Int? {
            guard let layoutManager, let textContainer, !string.isEmpty else { return nil }
            let pointInText = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = layoutManager.glyphIndex(for: pointInText, in: textContainer)
            guard glyph < layoutManager.numberOfGlyphs,
                  layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
                                             in: textContainer).contains(pointInText) else { return nil }
            return layoutManager.characterIndexForGlyph(at: glyph)
        }
    }
}

#Preview {
    ClipboardHistoryView()
        .environmentObject(BoringViewModel())
        .frame(width: 640, height: 150)
        .padding()
        .background(Color.black)
}


/// Wheel handling for the horizontal card strip.
///
/// A mouse wheel only produces vertical deltas, so it never moved a
/// `ScrollView(.horizontal)` — that was the "滚轮滑不动" bug. The strip now
/// owns the wheel: both axes are folded into one horizontal delta, and every
/// event inside the strip is claimed so nothing else (page swipe, panel) can
/// eat it first.
enum ClipboardWheelNavigation {
    /// Sign convention: positive delta moves the strip towards older cards,
    /// matching `clip.bounds.minX -= delta`.
    static func delta(x: CGFloat, y: CGFloat, precise: Bool) -> CGFloat? {
        // A trackpad can produce both axes; the dominant one wins so a
        // deliberate horizontal swipe is not diluted by a little vertical drift.
        let vector = precise ? (abs(x) >= abs(y) ? x : y) : y
        guard vector.isFinite, vector != 0 else { return nil }
        let scaled = precise ? vector * 1.6 : min(120, max(-120, vector * 14))
        return -scaled
    }

    static func clamp(_ target: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        guard minimum.isFinite, maximum.isFinite, maximum > minimum else { return minimum }
        return min(maximum, max(minimum, target))
    }
}

private struct ClipboardWheelScrollBridge: NSViewRepresentable {
    let savedOffset: () -> CGFloat
    let onOffsetChanged: (CGFloat) -> Void
    let onScrollingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ nsView: WheelView, context: Context) {
        nsView.savedOffset = savedOffset
        nsView.onOffsetChanged = onOffsetChanged
        nsView.onScrollingChanged = onScrollingChanged
        nsView.preparePositionTracking()
    }
    static func dismantleNSView(_ nsView: WheelView, coordinator: ()) { nsView.stop() }

    final class WheelView: NSView {
        var savedOffset: (() -> CGFloat)?
        var onOffsetChanged: ((CGFloat) -> Void)?
        var onScrollingChanged: ((Bool) -> Void)?
        private var monitor: Any?
        private var idleTimer: Timer?
        private var glideTimer: Timer?
        private var glideTarget: CGFloat?
        private weak var observedClip: NSClipView?
        private var positionTrackingQueued = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            preparePositionTracking()
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      NotchScrollHitRegion.contains(eventWindow: event.window, locationInWindow: event.locationInWindow, in: self),
                      let scroll = self.enclosingScrollView,
                      let document = scroll.documentView else { return event }
                let clip = scroll.contentView
                guard clip.bounds.width > 0,
                      clip.bounds.contains(clip.convert(event.locationInWindow, from: nil)) else { return event }
                let originX = document.bounds.minX
                let available = max(document.bounds.width, document.frame.width) - clip.bounds.width
                // Nothing to scroll: hand the event back instead of eating it.
                guard available > 0.5 else { return event }
                guard let delta = ClipboardWheelNavigation.delta(
                        x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                        precise: event.hasPreciseScrollingDeltas) else { return event }

                // Momentum keeps travelling, but at a lower gain: the glide
                // already carries the stroke, so full momentum would double it.
                let momentum = !event.momentumPhase.isEmpty
                let base = self.glideTarget ?? clip.bounds.minX
                self.glideTarget = ClipboardWheelNavigation.clamp(
                    base + (momentum ? delta * 0.55 : delta),
                    minimum: originX, maximum: originX + available)
                self.markScrolling()
                self.startGlide()
                return nil
            }
        }
        override func layout() {
            super.layout()
            suppressNativeScrollers()
            preparePositionTracking()
        }

        private func suppressNativeScrollers() {
            guard let scroll = enclosingScrollView else { return }
            if scroll.hasHorizontalScroller { scroll.hasHorizontalScroller = false }
            if scroll.hasVerticalScroller { scroll.hasVerticalScroller = false }
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
        }

        // MARK: - Glide

        private func startGlide() {
            guard glideTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 90.0, target: self, selector: #selector(glideStep),
                              userInfo: nil, repeats: true)
            timer.tolerance = 1.0 / 300.0
            glideTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            glideStep()
        }

        @objc private func glideStep() {
            guard let scroll = enclosingScrollView, let target = glideTarget else { finishGlide(); return }
            let clip = scroll.contentView
            let current = clip.bounds.minX
            let remaining = target - current
            guard abs(remaining) > 0.4 else {
                if remaining != 0 { scrollHorizontally(to: target, in: scroll) }
                finishGlide()
                return
            }
            // Critically-damped-ish easing: fast start, no overshoot, no snap.
            scrollHorizontally(to: current + remaining * 0.34, in: scroll)
        }

        private func scrollHorizontally(to x: CGFloat, in scroll: NSScrollView) {
            let clip = scroll.contentView
            guard abs(clip.bounds.minX - x) > 0.01 else { return }
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
        }

        private func finishGlide() {
            glideTimer?.invalidate()
            glideTimer = nil
            glideTarget = nil
        }

        // MARK: - Position tracking

        func preparePositionTracking() {
            guard window != nil, observedClip == nil, !positionTrackingQueued else { return }
            positionTrackingQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.positionTrackingQueued = false
                guard self.window != nil, self.observedClip == nil,
                      let scroll = self.enclosingScrollView, let document = scroll.documentView,
                      let savedOffset = self.savedOffset else { return }
                self.suppressNativeScrollers()
                let clip = scroll.contentView
                guard clip.bounds.width > 0, document.bounds.width > 0 else { return }
                let start = document.bounds.minX
                let available = max(0, document.bounds.width - clip.bounds.width)
                let restoredX = start + min(max(savedOffset(), 0), available)
                if restoredX != clip.bounds.minX {
                    self.finishGlide()
                    clip.scroll(to: NSPoint(x: restoredX, y: clip.bounds.minY))
                    scroll.reflectScrolledClipView(clip)
                }
                self.observedClip = clip
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(self.clipPositionChanged),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        @objc private func clipPositionChanged() {
            guard window != nil, let clip = observedClip, let document = enclosingScrollView?.documentView,
                  document.bounds.width > 0 else { return }
            let available = max(0, document.bounds.width - clip.bounds.width)
            let offset = min(available, max(0, clip.bounds.minX - document.bounds.minX))
            onOffsetChanged?(offset)
        }

        func stop() {
            finishGlide()
            if let clip = observedClip {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
            }
            observedClip = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            finishScrolling()
        }

        private func markScrolling() {
            if let idleTimer {
                idleTimer.fireDate = Date(timeIntervalSinceNow: 0.24)
                return
            }
            let timer = Timer(timeInterval: 0.24, target: self, selector: #selector(finishScrolling),
                              userInfo: nil, repeats: false)
            idleTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            onScrollingChanged?(true)
        }

        @objc private func finishScrolling() {
            guard let idleTimer else { return }
            idleTimer.invalidate()
            self.idleTimer = nil
            onScrollingChanged?(false)
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

/// 彻底隐藏宿主 NSScrollView 的原生滚动条（避免与自定义浮层细滚动条重复出现）。
struct HarborHideNativeScrollbars: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollerSuppressorView { ScrollerSuppressorView() }
    func updateNSView(_ nsView: ScrollerSuppressorView, context: Context) {
        nsView.suppress()
    }

    final class ScrollerSuppressorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            suppress()
            DispatchQueue.main.async { [weak self] in self?.suppress() }
        }
        override func layout() {
            super.layout()
            suppress()
        }
        func suppress() {
            guard let scroll = enclosingScrollView else { return }
            if scroll.hasVerticalScroller { scroll.hasVerticalScroller = false }
            if scroll.hasHorizontalScroller { scroll.hasHorizontalScroller = false }
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
        }
    }
}

/// 仅在滚动时短暂显现、停止滚动后缓缓隐去的浮层细滚动条，不占用内容排版空间。
struct HarborTransientScrollbarModifier: ViewModifier {
    enum Axis { case horizontal, vertical }

    private struct Metrics: Equatable {
        var offset: CGFloat
        var contentLength: CGFloat
        var viewportLength: CGFloat
    }

    let axis: Axis
    @State private var metrics = Metrics(offset: 0, contentLength: 0, viewportLength: 0)
    @State private var visible = false
    @State private var hasSeeded = false
    @State private var hideTask: Task<Void, Never>?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .onScrollGeometryChange(for: Metrics.self) { geo in
                    switch axis {
                    case .horizontal:
                        return Metrics(
                            offset: max(0, geo.contentOffset.x + geo.contentInsets.leading),
                            contentLength: geo.contentSize.width,
                            viewportLength: geo.containerSize.width
                        )
                    case .vertical:
                        return Metrics(
                            offset: max(0, geo.contentOffset.y + geo.contentInsets.top),
                            contentLength: geo.contentSize.height,
                            viewportLength: geo.containerSize.height
                        )
                    }
                } action: { oldValue, newValue in
                    metrics = newValue
                    guard newValue.contentLength > newValue.viewportLength + 4 else {
                        hideTask?.cancel()
                        visible = false
                        return
                    }
                    if !hasSeeded {
                        hasSeeded = true
                        return
                    }
                    guard abs(newValue.offset - oldValue.offset) > 0.5 else { return }
                    withAnimation(.easeOut(duration: 0.14)) {
                        visible = true
                    }
                    hideTask?.cancel()
                    hideTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(850))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.45)) {
                            visible = false
                        }
                    }
                }
                .overlay(alignment: axis == .horizontal ? .bottom : .trailing) {
                    indicatorTrack
                        .opacity(visible ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .onDisappear { hideTask?.cancel() }
        } else {
            content
        }
    }

    @ViewBuilder
    private var indicatorTrack: some View {
        let maxScroll = max(1, metrics.contentLength - metrics.viewportLength)
        let progress = min(1, max(0, metrics.offset / maxScroll))
        let visibleRatio = metrics.contentLength > 0 ? min(1, max(0.14, metrics.viewportLength / metrics.contentLength)) : 0

        if metrics.contentLength > metrics.viewportLength + 4 {
            GeometryReader { geo in
                if axis == .horizontal {
                    let trackW = max(1, geo.size.width - 12)
                    let thumbW = max(24, trackW * visibleRatio)
                    let travel = max(0, trackW - thumbW)
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.42))
                        .frame(width: thumbW, height: 3)
                        .offset(x: 6 + travel * progress)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(.bottom, 2)
                } else {
                    let trackH = max(1, geo.size.height - 8)
                    let thumbH = max(24, trackH * visibleRatio)
                    let travel = max(0, trackH - thumbH)
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.42))
                        .frame(width: 3, height: thumbH)
                        .offset(y: 4 + travel * progress)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.trailing, 2)
                }
            }
        }
    }
}

private struct ExpandedClipboardHistoryRow: View {
    let entry: ClipboardHistoryEntry
    let isCopied: Bool
    let onCopy: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let semantic = ClipboardSemanticClassifier.classify(entry)
        Button(action: onCopy) {
            HStack(alignment: .center, spacing: 10) {
                if case .image(let img) = entry.kind,
                   let thumb = img.thumbnailData, let nsImage = NSImage(data: thumb) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        )
                } else if case .color(let swatch, _) = semantic {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(swatch)
                        .frame(width: 28, height: 28)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.6)
                        )
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .harborFont(12, weight: .medium)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if entry.isPinned {
                            HarborIcon(systemName: "pin.fill")
                                .harborFont(8.5, weight: .semibold)
                                .foregroundStyle(Color.primary.opacity(0.76))
                        }
                        Text(semantic.badgeTitle)
                            .harborFont(10, weight: .medium)
                            .foregroundStyle(.secondary)
                        Text("·")
                            .harborFont(10)
                            .foregroundStyle(.quaternary)
                        Text(entry.capturedAt, style: .relative)
                            .harborFont(10)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 6)

                if isCopied {
                    HStack(spacing: 3.5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("已复制")
                            .harborFont(10, weight: .semibold)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(0.12)))
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    HarborIcon(systemName: "doc.on.doc")
                        .harborFont(10.5, weight: .medium)
                        .foregroundStyle(isHovering ? .primary : .secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(isHovering ? 0.08 : 0.0))
                        )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(isCopied ? 0.12 : (isHovering ? 0.085 : 0.05)),
                in: RoundedRectangle(cornerRadius: 9.5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(isCopied ? 0.24 : (isHovering ? 0.16 : 0.08)),
                        lineWidth: 0.6
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : HarborMotion.quick, value: isHovering)
        .animation(reduceMotion ? nil : HarborMotion.quick, value: isCopied)
    }
}
