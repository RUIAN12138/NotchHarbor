import AppKit
import Foundation
import SwiftUI

public enum HarborColorInputMode: String, CaseIterable, Equatable, Sendable {
    case hex
    case rgb

    public var title: String {
        switch self {
        case .hex: return "HEX"
        case .rgb: return "RGB"
        }
    }
}

public enum HarborColorDisplayFormatter {
    public static func sRGBColor(for rgba: HarborRGBA) -> Color {
        Color(
            .sRGB,
            red: Double(rgba.red) / 255.0,
            green: Double(rgba.green) / 255.0,
            blue: Double(rgba.blue) / 255.0,
            opacity: Double(rgba.alpha ?? 255) / 255.0
        )
    }

    public static func channelsText(for rgba: HarborRGBA) -> String {
        if let alpha = rgba.alpha {
            return "R \(rgba.red) · G \(rgba.green) · B \(rgba.blue) · A \(alpha)"
        }
        return "R \(rgba.red) · G \(rgba.green) · B \(rgba.blue) · A 未指定"
    }

    public static func alphaStatusText(for rgba: HarborRGBA) -> String {
        guard let alpha = rgba.alpha else {
            return "未指定 Alpha（按不透明显示）"
        }
        if alpha == 0 {
            return "显式 Alpha 0/255（完全透明）"
        }
        if alpha == 255 {
            return "显式 Alpha 255/255（完全不透明）"
        }
        return "显式 Alpha \(alpha)/255（半透明）"
    }

    public static func swatchAccessibilityDescription(for rgba: HarborRGBA) -> String {
        "色值 \(rgba.hex)，红 \(rgba.red)，绿 \(rgba.green)，蓝 \(rgba.blue)，\(alphaStatusText(for: rgba))"
    }

    public static func errorMessage(for error: HarborColorError) -> String {
        switch error {
        case .invalidHex:
            return "HEX 格式无效：请输入 3、4、6 或 8 位十六进制字符（可选前导 #，仅支持 0–9 与 A–F/a–f，不接受不可见格式字符）。"
        case .invalidComponent:
            return "RGB/Alpha 通道格式无效：每个已启用通道须为非空无符号十进制整数（仅限 ASCII 数字 0–9）。"
        case .componentOutOfRange:
            return "通道数值超出范围：R、G、B 与可选 Alpha 均须在 0 至 255 之间。"
        }
    }
}

@MainActor
public extension HarborModuleCatalogStore {
    var colorConverter: HarborColorConverter? {
        registry.service(HarborColorConverter.id) as? HarborColorConverter
    }

    var isColorConverterEnabled: Bool {
        colorConverter != nil
    }

    var colorConverterRequest: HarborColorInput? {
        colorConverter?.request
    }

    var colorConverterResult: HarborColorResult? {
        colorConverter?.result
    }

    func updateColorConversion(_ input: HarborColorInput) {
        guard !isTerminated, let converter = colorConverter else { return }
        converter.update(input)
    }

    func clearColorConversion() {
        guard !isTerminated, let converter = colorConverter else { return }
        converter.clear()
    }
}

@MainActor
public struct HarborColorUIState {
    public var mode: HarborColorInputMode = .hex
    public var hexText: String = ""
    public var redText: String = ""
    public var greenText: String = ""
    public var blueText: String = ""
    public var includeAlpha: Bool = false
    public var alphaText: String = ""
    public private(set) var lastSyncedRequest: HarborColorInput?

    private weak var observedService: HarborColorConverter?
    private var hasObservedService = false

    public init() {}

    public init(store: HarborModuleCatalogStore) {
        syncFromStore(store)
    }

    public func isBound(to service: HarborColorConverter?) -> Bool {
        matchesObservedService(service)
    }

    public mutating func syncFromStore(_ store: HarborModuleCatalogStore) {
        guard !store.isTerminated, let current = store.colorConverter else {
            if hasObservedService || lastSyncedRequest != nil || !hasDefaultFields {
                resetForDisabled()
            }
            return
        }

        if !matchesObservedService(current) {
            observedService = current
            hasObservedService = true
            lastSyncedRequest = nil
            if let synced = current.request {
                applySyncedRequest(synced)
            } else {
                resetFieldsToDefault()
            }
            return
        }

        let synced = current.request
        if synced != lastSyncedRequest {
            if let synced {
                applySyncedRequest(synced)
            } else {
                lastSyncedRequest = nil
                clearDraftFieldsKeepingMode()
            }
        }
    }

    public mutating func selectMode(
        _ newMode: HarborColorInputMode,
        store: HarborModuleCatalogStore
    ) {
        guard let current = guardCurrentService(store) else { return }
        guard mode != newMode else { return }

        mode = newMode
        switch newMode {
        case .hex:
            if case .value(let rgba) = current.result {
                hexText = rgba.hex
                redText = ""
                greenText = ""
                blueText = ""
                includeAlpha = false
                alphaText = ""
                store.updateColorConversion(.hex(hexText))
                lastSyncedRequest = current.request
            } else {
                clearDraftFieldsKeepingMode()
                if current.request != nil {
                    store.clearColorConversion()
                }
                lastSyncedRequest = current.request
            }
        case .rgb:
            if case .value(let rgba) = current.result {
                hexText = ""
                redText = String(rgba.red)
                greenText = String(rgba.green)
                blueText = String(rgba.blue)
                includeAlpha = (rgba.alpha != nil)
                alphaText = rgba.alpha.map(String.init) ?? ""
                let input = HarborColorInput.rgb(
                    red: redText,
                    green: greenText,
                    blue: blueText,
                    alpha: includeAlpha ? alphaText : nil
                )
                store.updateColorConversion(input)
                lastSyncedRequest = current.request
            } else {
                clearDraftFieldsKeepingMode()
                if current.request != nil {
                    store.clearColorConversion()
                }
                lastSyncedRequest = current.request
            }
        }
    }

    public mutating func applyHex(_ text: String, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        mode = .hex
        hexText = text
        redText = ""
        greenText = ""
        blueText = ""
        includeAlpha = false
        alphaText = ""
        if text.isEmpty {
            store.clearColorConversion()
        } else {
            store.updateColorConversion(.hex(text))
        }
        lastSyncedRequest = current.request
    }

    public mutating func applyRed(_ text: String, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        mode = .rgb
        hexText = ""
        redText = text
        commitRGBFields(current: current, store: store)
    }

    public mutating func applyGreen(_ text: String, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        mode = .rgb
        hexText = ""
        greenText = text
        commitRGBFields(current: current, store: store)
    }

    public mutating func applyBlue(_ text: String, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        mode = .rgb
        hexText = ""
        blueText = text
        commitRGBFields(current: current, store: store)
    }

    public mutating func applyAlpha(_ text: String, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        mode = .rgb
        hexText = ""
        includeAlpha = true
        alphaText = text
        commitRGBFields(current: current, store: store)
    }

    public mutating func setIncludeAlpha(_ enabled: Bool, store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        if mode == .hex {
            if case .value(let rgba) = current.result {
                let updatedRGBA = HarborRGBA(
                    red: rgba.red,
                    green: rgba.green,
                    blue: rgba.blue,
                    alpha: enabled ? (rgba.alpha ?? 255) : nil
                )
                hexText = updatedRGBA.hex
                store.updateColorConversion(.hex(hexText))
                lastSyncedRequest = current.request
            }
            return
        }

        includeAlpha = enabled
        if enabled {
            if alphaText.isEmpty {
                alphaText = "255"
            }
        } else {
            alphaText = ""
        }
        commitRGBFields(current: current, store: store)
    }

    public mutating func clear(store: HarborModuleCatalogStore) {
        guard let current = guardCurrentService(store) else { return }
        clearDraftFieldsKeepingMode()
        store.clearColorConversion()
        lastSyncedRequest = current.request
    }

    private mutating func guardCurrentService(
        _ store: HarborModuleCatalogStore
    ) -> HarborColorConverter? {
        guard !store.isTerminated, let current = store.colorConverter else {
            resetForDisabled()
            return nil
        }
        guard matchesObservedService(current),
              current.request == lastSyncedRequest
        else {
            syncFromStore(store)
            return nil
        }
        return current
    }

    private func matchesObservedService(_ current: HarborColorConverter?) -> Bool {
        switch current {
        case nil:
            return !hasObservedService
        case let live?:
            return hasObservedService && (observedService === live)
        }
    }

    private mutating func commitRGBFields(
        current: HarborColorConverter,
        store: HarborModuleCatalogStore
    ) {
        if redText.isEmpty && greenText.isEmpty && blueText.isEmpty && !includeAlpha {
            store.clearColorConversion()
        } else {
            let input = HarborColorInput.rgb(
                red: redText,
                green: greenText,
                blue: blueText,
                alpha: includeAlpha ? alphaText : nil
            )
            store.updateColorConversion(input)
        }
        lastSyncedRequest = current.request
    }

    private mutating func applySyncedRequest(_ request: HarborColorInput) {
        lastSyncedRequest = request
        switch request {
        case .hex(let text):
            mode = .hex
            hexText = text
            redText = ""
            greenText = ""
            blueText = ""
            includeAlpha = false
            alphaText = ""
        case let .rgb(red, green, blue, alpha):
            mode = .rgb
            hexText = ""
            redText = red
            greenText = green
            blueText = blue
            includeAlpha = (alpha != nil)
            alphaText = alpha ?? ""
        }
    }

    private var hasDefaultFields: Bool {
        mode == .hex
            && hexText.isEmpty
            && redText.isEmpty
            && greenText.isEmpty
            && blueText.isEmpty
            && !includeAlpha
            && alphaText.isEmpty
    }

    private mutating func clearDraftFieldsKeepingMode() {
        hexText = ""
        redText = ""
        greenText = ""
        blueText = ""
        includeAlpha = false
        alphaText = ""
    }

    private mutating func resetFieldsToDefault() {
        mode = .hex
        clearDraftFieldsKeepingMode()
    }

    private mutating func resetForDisabled() {
        observedService = nil
        hasObservedService = false
        lastSyncedRequest = nil
        resetFieldsToDefault()
    }
}

private struct HarborCheckerboardShape: Shape {
    let cellSize: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard cellSize > 0, rect.width > 0, rect.height > 0 else { return path }
        let columns = Int(ceil(rect.width / cellSize))
        let rows = Int(ceil(rect.height / cellSize))
        for row in 0..<rows {
            for col in 0..<columns where (row + col).isMultiple(of: 2) {
                let x = rect.minX + CGFloat(col) * cellSize
                let y = rect.minY + CGFloat(row) * cellSize
                let width = min(cellSize, rect.maxX - x)
                let height = min(cellSize, rect.maxY - y)
                path.addRect(CGRect(x: x, y: y, width: width, height: height))
            }
        }
        return path
    }
}

@MainActor
private struct HarborColorRevisionSyncModifier: ViewModifier {
    let revision: UInt64
    let action: @MainActor () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.onChange(of: revision, initial: true) { _, _ in
                action()
            }
        } else {
            content
                .onAppear { action() }
                .onChange(of: revision) { _ in action() }
        }
    }
}

@MainActor
public struct HarborColorCatalogView: View {
    @ObservedObject private var store: HarborModuleCatalogStore
    @State private var uiState: HarborColorUIState

    @MainActor
    public init(store: HarborModuleCatalogStore) {
        self.store = store
        _uiState = State(initialValue: HarborColorUIState(store: store))
    }

    @MainActor
    public init() {
        self.init(store: HarborModuleCatalogStore.shared)
    }

    public var body: some View {
        Section("色值换算") {
            converterCard
        }
        .modifier(HarborColorRevisionSyncModifier(revision: store.revision) {
            uiState.syncFromStore(store)
        })
    }

    private var converterCard: some View {
        let enabled = store.isColorConverterEnabled
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("本地色值换算", systemImage: "paintpalette")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Label(enabled ? "已启用" : "未启用", systemImage: enabled ? "checkmark.circle" : "power")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(enabled ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.06))
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("色值换算状态")
                    .accessibilityValue(enabled ? "已启用" : "未启用")
            }

            Divider()

            if enabled {
                enabledContent
            } else {
                Label("在上方启用“色值换算”组件后即可在此进行离线 sRGB 字面量换算。", systemImage: "paintpalette")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.color.disabled")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    enabled ? Color(nsColor: .separatorColor) : Color(nsColor: .separatorColor).opacity(0.6),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        )
    }

    private var enabledContent: some View {
        let hasAnyInput = store.colorConverterRequest != nil
            || !uiState.hexText.isEmpty
            || !uiState.redText.isEmpty
            || !uiState.greenText.isEmpty
            || !uiState.blueText.isEmpty
            || uiState.includeAlpha
            || !uiState.alphaText.isEmpty

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Picker("输入模式", selection: Binding(
                    get: { uiState.mode },
                    set: { uiState.selectMode($0, store: store) }
                )) {
                    ForEach(HarborColorInputMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(store.isTerminated)
                .accessibilityLabel("色值输入模式")
                .accessibilityIdentifier("harbor.catalog.color.mode")

                Button {
                    uiState.clear(store: store)
                } label: {
                    Label("清空", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .disabled(store.isTerminated || !hasAnyInput)
                .accessibilityLabel("清空色值输入与结果")
                .accessibilityIdentifier("harbor.catalog.color.clear")
            }

            if uiState.mode == .hex {
                hexInputSection
            } else {
                rgbInputSection
            }

            synchronizedResultPanel

            Label("仅作离线 sRGB 字面量字节换算，不进行色域转换、屏幕取色或剪贴板访问。", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("harbor.catalog.color.disclaimer")
        }
    }

    private var hexInputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("HEX 输入（#RGB / #RGBA / #RRGGBB / #RRGGBBAA）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                "例如 #1A2B3C 或 #1A2B3C80",
                text: Binding(
                    get: { uiState.hexText },
                    set: { uiState.applyHex($0, store: store) }
                )
            )
            .textFieldStyle(.roundedBorder)
            .disabled(store.isTerminated)
            .accessibilityLabel("十六进制色值输入")
            .accessibilityIdentifier("harbor.catalog.color.hex")
        }
    }

    private var rgbInputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                channelField(
                    title: "R (0–255)",
                    placeholder: "0–255",
                    text: Binding(
                        get: { uiState.redText },
                        set: { uiState.applyRed($0, store: store) }
                    ),
                    accessibilityLabel: "红色通道 R",
                    identifier: "harbor.catalog.color.red"
                )
                channelField(
                    title: "G (0–255)",
                    placeholder: "0–255",
                    text: Binding(
                        get: { uiState.greenText },
                        set: { uiState.applyGreen($0, store: store) }
                    ),
                    accessibilityLabel: "绿色通道 G",
                    identifier: "harbor.catalog.color.green"
                )
                channelField(
                    title: "B (0–255)",
                    placeholder: "0–255",
                    text: Binding(
                        get: { uiState.blueText },
                        set: { uiState.applyBlue($0, store: store) }
                    ),
                    accessibilityLabel: "蓝色通道 B",
                    identifier: "harbor.catalog.color.blue"
                )
            }

            Toggle(isOn: Binding(
                get: { uiState.includeAlpha },
                set: { uiState.setIncludeAlpha($0, store: store) }
            )) {
                Text("包含显式 Alpha 通道（关闭为未指定，区别于 255）")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(store.isTerminated)
            .accessibilityLabel("包含显式 Alpha 通道")
            .accessibilityIdentifier("harbor.catalog.color.alpha-toggle")

            if uiState.includeAlpha {
                channelField(
                    title: "A (0–255)",
                    placeholder: "0–255",
                    text: Binding(
                        get: { uiState.alphaText },
                        set: { uiState.applyAlpha($0, store: store) }
                    ),
                    accessibilityLabel: "透明度通道 Alpha",
                    identifier: "harbor.catalog.color.alpha"
                )
            }
        }
    }

    private func channelField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        accessibilityLabel: String,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .disabled(store.isTerminated)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityIdentifier(identifier)
        }
    }

    private var synchronizedResultPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已同步换算结果")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if let result = store.colorConverterResult {
                switch result {
                case .value(let rgba):
                    HStack(alignment: .center, spacing: 12) {
                        swatchView(for: rgba)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rgba.hex)
                                .font(.system(.title3, design: .monospaced).weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("大写 HEX 色值")
                                .accessibilityValue(rgba.hex)
                                .accessibilityIdentifier("harbor.catalog.color.result-hex")

                            Text(HarborColorDisplayFormatter.channelsText(for: rgba))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("RGB 通道数值")
                                .accessibilityValue(HarborColorDisplayFormatter.channelsText(for: rgba))
                                .accessibilityIdentifier("harbor.catalog.color.result-channels")

                            Text(HarborColorDisplayFormatter.alphaStatusText(for: rgba))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("harbor.catalog.color.result-alpha")
                        }
                    }
                case .failure(let error):
                    Label(HarborColorDisplayFormatter.errorMessage(for: error), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("harbor.catalog.color.error")
                }
            } else {
                Text("输入 HEX 或 RGB 字节后将在此显示跨窗口同步的 sRGB 换算结果与色块预览。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.color.empty")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func swatchView(for rgba: HarborRGBA) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack {
            shape
                .fill(Color(.sRGB, white: 0.92, opacity: 1.0))
            HarborCheckerboardShape(cellSize: 6)
                .fill(Color(.sRGB, white: 0.72, opacity: 1.0))
                .clipShape(shape)
            shape
                .fill(HarborColorDisplayFormatter.sRGBColor(for: rgba))
        }
        .overlay(
            shape
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .frame(minWidth: 44, maxWidth: 56, minHeight: 44, maxHeight: 56)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("sRGB 色块预览")
        .accessibilityValue(HarborColorDisplayFormatter.swatchAccessibilityDescription(for: rgba))
        .accessibilityIdentifier("harbor.catalog.color.swatch")
    }
}
