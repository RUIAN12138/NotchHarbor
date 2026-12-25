import AppKit
import Foundation
import SwiftUI

public enum HarborRadixDisplayFormatter {
    public static let maxUInt64Decimal = "18446744073709551615"
    public static let maxUInt64Hex = "FFFFFFFFFFFFFFFF"

    public static let rangeAndFormatHint =
        "支持无符号 64 位整数（0 至 18446744073709551615）；按所选进制解析裸 ASCII 字符（HEX 同时接受 A–F/a–f），不自动识别进制前缀（如 HEX 下 0b1 为 177），不支持正负号、后缀或分隔符。"

    public static func pickerLabel(for base: HarborRadix) -> String {
        switch base {
        case .binary: return "BIN (2)"
        case .octal: return "OCT (8)"
        case .decimal: return "DEC (10)"
        case .hexadecimal: return "HEX (16)"
        }
    }

    public static func baseTitle(for base: HarborRadix) -> String {
        switch base {
        case .binary: return "二进制 (BIN)"
        case .octal: return "八进制 (OCT)"
        case .decimal: return "十进制 (DEC)"
        case .hexadecimal: return "十六进制 (HEX)"
        }
    }

    public static func allowedDigitsDescription(for base: HarborRadix) -> String {
        switch base {
        case .binary: return "0–1"
        case .octal: return "0–7"
        case .decimal: return "0–9"
        case .hexadecimal: return "0–9、A–F/a–f"
        }
    }

    public static func placeholder(for base: HarborRadix) -> String {
        switch base {
        case .binary: return "例如 11111111（纯 0–1）"
        case .octal: return "例如 377（纯 0–7）"
        case .decimal: return "例如 255（纯 0–9）"
        case .hexadecimal: return "例如 FF（直接输入，不加前缀）"
        }
    }

    public static func outputAccessibilityIdentifier(for base: HarborRadix) -> String {
        switch base {
        case .binary: return "harbor.catalog.radix.output.bin"
        case .octal: return "harbor.catalog.radix.output.oct"
        case .decimal: return "harbor.catalog.radix.output.dec"
        case .hexadecimal: return "harbor.catalog.radix.output.hex"
        }
    }

    public static func errorMessage(
        for error: HarborRadixError,
        radix: HarborRadix,
        rawText: String
    ) -> String {
        switch error {
        case .empty:
            if rawText.isEmpty {
                return "当前输入为空（已保留\(baseTitle(for: radix))），请输入 \(allowedDigitsDescription(for: radix))。"
            }
            return "输入仅包含空白字符，请输入有效的\(baseTitle(for: radix))字符（\(allowedDigitsDescription(for: radix))）。"
        case .invalidDigit:
            return "包含无效字符：\(baseTitle(for: radix))仅接受裸 ASCII 字符 \(allowedDigitsDescription(for: radix))；按所选进制直接解析，不自动识别进制前缀，不支持正负号、后缀或分隔符。"
        case .overflow:
            return "数值溢出：超出无符号 64 位整数范围（0 至 \(maxUInt64Decimal)，十六进制上限 \(maxUInt64Hex)）。"
        }
    }
}

@MainActor
public extension HarborModuleCatalogStore {
    var radixConverter: HarborRadixConverter? {
        registry.service(HarborRadixConverter.id) as? HarborRadixConverter
    }

    var isRadixConverterEnabled: Bool {
        radixConverter != nil
    }

    var radixConverterRequest: HarborRadixInput? {
        radixConverter?.request
    }

    var radixConverterResult: HarborRadixResult? {
        radixConverter?.result
    }

    var radixConverterBase: HarborRadix {
        radixConverter?.request?.radix ?? .decimal
    }

    var radixConverterText: String {
        radixConverter?.request?.text ?? ""
    }

    @discardableResult
    func setRadixText(
        _ text: String,
        originating: HarborRadixConverter?,
        expectedToken: HarborRadixConverter.RequestRevisionToken?
    ) -> HarborRadixConverter.RequestRevisionToken? {
        guard let current = guardedRadixService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        let liveBase = current.request?.radix ?? .decimal
        if text.isEmpty && liveBase == .decimal && current.request == nil {
            return current.requestRevisionToken
        }
        return current.update(HarborRadixInput(text: text, radix: liveBase))
    }

    @discardableResult
    func setRadixBase(
        _ radix: HarborRadix,
        originating: HarborRadixConverter?,
        expectedToken: HarborRadixConverter.RequestRevisionToken?
    ) -> HarborRadixConverter.RequestRevisionToken? {
        guard let current = guardedRadixService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        let liveText = current.request?.text ?? ""
        return current.update(HarborRadixInput(text: liveText, radix: radix))
    }

    @discardableResult
    func clearRadixConversion(
        originating: HarborRadixConverter?,
        expectedToken: HarborRadixConverter.RequestRevisionToken?
    ) -> HarborRadixConverter.RequestRevisionToken? {
        guard let current = guardedRadixService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        return current.clear()
    }

    private func guardedRadixService(
        originating: HarborRadixConverter?,
        expectedToken: HarborRadixConverter.RequestRevisionToken?
    ) -> HarborRadixConverter? {
        guard !isTerminated,
              let originating,
              let expectedToken,
              let current = radixConverter,
              current === originating,
              current.requestRevisionToken === expectedToken
        else { return nil }
        return current
    }
}

@MainActor
private final class HarborRadixEditSnapshot {
    weak var expectedToken: HarborRadixConverter.RequestRevisionToken?

    init(_ token: HarborRadixConverter.RequestRevisionToken) {
        self.expectedToken = token
    }
}

@MainActor
public struct HarborRadixCatalogView: View {
    @ObservedObject private var store: HarborModuleCatalogStore

    @MainActor
    public init(store: HarborModuleCatalogStore) {
        self.store = store
    }

    @MainActor
    public init() {
        self.init(store: HarborModuleCatalogStore.shared)
    }

    public var body: some View {
        let _ = store.revision
        Section("进制换算") {
            converterCard
        }
    }

    private var converterCard: some View {
        let service = store.radixConverter
        let enabled = (service != nil)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("本地进制换算", systemImage: "number.square")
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
                    .accessibilityLabel("进制换算状态")
                    .accessibilityValue(enabled ? "已启用" : "未启用")
            }

            Divider()

            if let service {
                enabledContent(for: service)
            } else {
                Label("在上方启用“进制换算”组件后即可在此进行无符号 64 位整数离线进制换算。", systemImage: "number.square")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.radix.disabled")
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

    private func enabledContent(for service: HarborRadixConverter) -> some View {
        let currentBase = service.request?.radix ?? .decimal
        let currentText = service.request?.text ?? ""
        let performClear = clearAction(for: service)
        return VStack(alignment: .leading, spacing: 12) {
            Picker("输入进制", selection: baseBinding(for: service)) {
                ForEach(HarborRadix.allCases, id: \.self) { base in
                    Text(HarborRadixDisplayFormatter.pickerLabel(for: base)).tag(base)
                }
            }
            .pickerStyle(.segmented)
            .disabled(store.isTerminated)
            .accessibilityIdentifier("harbor.catalog.radix.base")

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("无符号整数输入（\(HarborRadixDisplayFormatter.baseTitle(for: currentBase))）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("仅限 \(HarborRadixDisplayFormatter.allowedDigitsDescription(for: currentBase))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    TextField(
                        HarborRadixDisplayFormatter.placeholder(for: currentBase),
                        text: textBinding(for: service)
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .disabled(store.isTerminated)
                    .accessibilityIdentifier("harbor.catalog.radix.input")

                    Button {
                        performClear()
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isTerminated || service.request == nil)
                    .accessibilityIdentifier("harbor.catalog.radix.clear")
                }
            }

            resultPanel(for: service, currentBase: currentBase, currentText: currentText)

            Label(HarborRadixDisplayFormatter.rangeAndFormatHint, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("harbor.catalog.radix.hint")
        }
    }

    private func resultPanel(
        for service: HarborRadixConverter,
        currentBase: HarborRadix,
        currentText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已同步换算结果（只读，大写无前缀）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if let result = service.result {
                switch result {
                case .value(let output):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(HarborRadix.allCases, id: \.self) { base in
                            let formatted = output.text(in: base)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(HarborRadixDisplayFormatter.pickerLabel(for: base))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Text(formatted)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier(
                                        HarborRadixDisplayFormatter.outputAccessibilityIdentifier(for: base)
                                    )
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                case .failure(let error):
                    let message = HarborRadixDisplayFormatter.errorMessage(
                        for: error,
                        radix: currentBase,
                        rawText: currentText
                    )
                    switch error {
                    case .empty:
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.radix.empty")
                    case .invalidDigit:
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.radix.error.invalid-digit")
                    case .overflow:
                        Label(message, systemImage: "exclamationmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.radix.error.overflow")
                    }
                }
            } else {
                Text("输入无符号 64 位整数后，将在此同步显示二进制、八进制、十进制与十六进制结果。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.radix.empty")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    func textBinding(for service: HarborRadixConverter) -> Binding<String> {
        let snapshot = HarborRadixEditSnapshot(service.requestRevisionToken)
        return Binding(
            get: { [weak store, weak service] in
                guard let store, let service, store.radixConverter === service else { return "" }
                return service.request?.text ?? ""
            },
            set: { [weak store, weak service] newText in
                guard let store, let service else { return }
                if let token = store.setRadixText(newText, originating: service, expectedToken: snapshot.expectedToken) {
                    snapshot.expectedToken = token
                }
            }
        )
    }

    func baseBinding(for service: HarborRadixConverter) -> Binding<HarborRadix> {
        let snapshot = HarborRadixEditSnapshot(service.requestRevisionToken)
        return Binding(
            get: { [weak store, weak service] in
                guard let store, let service, store.radixConverter === service else { return .decimal }
                return service.request?.radix ?? .decimal
            },
            set: { [weak store, weak service] newBase in
                guard let store, let service else { return }
                if let token = store.setRadixBase(newBase, originating: service, expectedToken: snapshot.expectedToken) {
                    snapshot.expectedToken = token
                }
            }
        )
    }

    func clearAction(for service: HarborRadixConverter) -> @MainActor () -> Void {
        let snapshot = HarborRadixEditSnapshot(service.requestRevisionToken)
        return { [weak store, weak service] in
            guard let store, let service else { return }
            if let token = store.clearRadixConversion(originating: service, expectedToken: snapshot.expectedToken) {
                snapshot.expectedToken = token
            }
        }
    }
}
