import AppKit
import Foundation
import SwiftUI

public enum HarborTimestampDisplayFormatter {
    public static let rangeAndFormatHint =
        "仅作离线外推公历（0001–9999）POSIX UTC 毫秒换算：不支持时区偏移、闰秒、系统当前时间、剪贴板或网络访问。"

    public static func pickerLabel(for format: HarborTimestampFormat) -> String {
        switch format {
        case .seconds: return "秒 (s)"
        case .milliseconds: return "毫秒 (ms)"
        case .utc: return "UTC"
        }
    }

    public static func formatTitle(for format: HarborTimestampFormat) -> String {
        switch format {
        case .seconds: return "Unix 秒"
        case .milliseconds: return "Unix 毫秒"
        case .utc: return "UTC (ISO-8601)"
        }
    }

    public static func formatRuleHint(for format: HarborTimestampFormat) -> String {
        switch format {
        case .seconds: return "整数或 1–3 位小数"
        case .milliseconds: return "仅限十进制整数"
        case .utc: return "YYYY-MM-DDTHH:mm:ss[.SSS]Z"
        }
    }

    public static func placeholder(for format: HarborTimestampFormat) -> String {
        switch format {
        case .seconds: return "例如 1704067200 或 1704067200.5"
        case .milliseconds: return "例如 1704067200000（整数）"
        case .utc: return "例如 2024-01-01T00:00:00.000Z"
        }
    }

    public static func errorMessage(
        for error: HarborTimestampError,
        format: HarborTimestampFormat,
        rawText: String
    ) -> String {
        switch error {
        case .empty:
            if rawText.isEmpty {
                return "当前输入为空（已保留\(formatTitle(for: format))），请输入有效时间戳。"
            }
            return "输入仅包含空白字符，请输入有效的\(formatTitle(for: format))。"
        case .invalidFormat:
            switch format {
            case .seconds:
                return "格式无效：Unix 秒仅接受十进制整数或带 1–3 位小数的秒值（可选正负号，不含分隔符）。"
            case .milliseconds:
                return "格式无效：Unix 毫秒仅接受十进制整数（可选正负号，不支持小数或分隔符）。"
            case .utc:
                return "格式无效：UTC 须为 YYYY-MM-DDTHH:mm:ssZ 或 YYYY-MM-DDTHH:mm:ss.SSSZ（小数须恰为 3 位，不支持时区偏移与闰秒）。"
            }
        case .invalidDate:
            return "日期或时间无效：请确认公历年月日（含闰年 2 月 29 日）及 00:00:00–23:59:59 均合法，不支持闰秒。"
        case .outOfRange:
            return "超出允许范围：仅支持外推公历 0001-01-01T00:00:00.000Z 至 9999-12-31T23:59:59.999Z（毫秒范围 \(HarborTimestampConverter.minimumMilliseconds) 至 \(HarborTimestampConverter.maximumMilliseconds)）。"
        }
    }
}

@MainActor
public extension HarborModuleCatalogStore {
    var timestampConverter: HarborTimestampConverter? {
        registry.service(HarborTimestampConverter.id) as? HarborTimestampConverter
    }

    var isTimestampConverterEnabled: Bool {
        timestampConverter != nil
    }

    var timestampConverterRequest: HarborTimestampInput? {
        timestampConverter?.request
    }

    var timestampConverterResult: HarborTimestampResult? {
        timestampConverter?.result
    }

    var timestampConverterFormat: HarborTimestampFormat {
        timestampConverter?.request?.format ?? .seconds
    }

    var timestampConverterText: String {
        timestampConverter?.request?.text ?? ""
    }

    @discardableResult
    func setTimestampText(
        _ text: String,
        originating: HarborTimestampConverter?,
        expectedToken: HarborTimestampConverter.RequestRevisionToken?
    ) -> HarborTimestampConverter.RequestRevisionToken? {
        guard let current = guardedTimestampService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        let liveFormat = current.request?.format ?? .seconds
        if text.isEmpty && liveFormat == .seconds && current.request == nil {
            return current.requestRevisionToken
        }
        return current.update(HarborTimestampInput(text: text, format: liveFormat))
    }

    @discardableResult
    func setTimestampFormat(
        _ format: HarborTimestampFormat,
        originating: HarborTimestampConverter?,
        expectedToken: HarborTimestampConverter.RequestRevisionToken?
    ) -> HarborTimestampConverter.RequestRevisionToken? {
        guard let current = guardedTimestampService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        let liveText = current.request?.text ?? ""
        return current.update(HarborTimestampInput(text: liveText, format: format))
    }

    @discardableResult
    func clearTimestampConversion(
        originating: HarborTimestampConverter?,
        expectedToken: HarborTimestampConverter.RequestRevisionToken?
    ) -> HarborTimestampConverter.RequestRevisionToken? {
        guard let current = guardedTimestampService(originating: originating, expectedToken: expectedToken) else {
            return nil
        }
        return current.clear()
    }

    private func guardedTimestampService(
        originating: HarborTimestampConverter?,
        expectedToken: HarborTimestampConverter.RequestRevisionToken?
    ) -> HarborTimestampConverter? {
        guard !isTerminated,
              let originating,
              let expectedToken,
              let current = timestampConverter,
              current === originating,
              current.requestRevisionToken === expectedToken
        else { return nil }
        return current
    }
}

@MainActor
private final class HarborTimestampEditSnapshot {
    weak var expectedToken: HarborTimestampConverter.RequestRevisionToken?

    init(_ token: HarborTimestampConverter.RequestRevisionToken) {
        self.expectedToken = token
    }
}

@MainActor
public struct HarborTimestampCatalogView: View {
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
        Section("时间戳换算") {
            converterCard
        }
    }

    private var converterCard: some View {
        let service = store.timestampConverter
        let enabled = (service != nil)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("本地时间戳换算", systemImage: "clock.arrow.2.circlepath")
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
                    .accessibilityLabel("时间戳换算状态")
                    .accessibilityValue(enabled ? "已启用" : "未启用")
            }

            Divider()

            if let service {
                enabledContent(for: service)
            } else {
                Label("在上方启用“时间戳换算”组件后即可在此进行离线 Unix 秒、毫秒与 UTC 互转。", systemImage: "clock.arrow.2.circlepath")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.timestamp.disabled")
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

    private func enabledContent(for service: HarborTimestampConverter) -> some View {
        let currentFormat = service.request?.format ?? .seconds
        let currentText = service.request?.text ?? ""
        let performClear = clearAction(for: service)
        return VStack(alignment: .leading, spacing: 12) {
            Picker("输入格式", selection: formatBinding(for: service)) {
                ForEach(HarborTimestampFormat.allCases, id: \.self) { format in
                    Text(HarborTimestampDisplayFormatter.pickerLabel(for: format)).tag(format)
                }
            }
            .pickerStyle(.segmented)
            .disabled(store.isTerminated)
            .accessibilityIdentifier("harbor.catalog.timestamp.format")

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("时间戳输入（\(HarborTimestampDisplayFormatter.formatTitle(for: currentFormat))）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(HarborTimestampDisplayFormatter.formatRuleHint(for: currentFormat))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    TextField(
                        HarborTimestampDisplayFormatter.placeholder(for: currentFormat),
                        text: textBinding(for: service)
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .disabled(store.isTerminated)
                    .accessibilityIdentifier("harbor.catalog.timestamp.input")

                    Button {
                        performClear()
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isTerminated || service.request == nil)
                    .accessibilityIdentifier("harbor.catalog.timestamp.clear")
                }
            }

            resultPanel(for: service, currentFormat: currentFormat, currentText: currentText)

            Label(HarborTimestampDisplayFormatter.rangeAndFormatHint, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("harbor.catalog.timestamp.hint")
        }
    }

    private func resultPanel(
        for service: HarborTimestampConverter,
        currentFormat: HarborTimestampFormat,
        currentText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已同步换算结果（只读，毫秒精度 POSIX UTC）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if let result = service.result {
                switch result {
                case .value(let output):
                    VStack(alignment: .leading, spacing: 6) {
                        outputRow(
                            title: "Unix 秒",
                            value: output.seconds,
                            identifier: "harbor.catalog.timestamp.output.seconds"
                        )
                        outputRow(
                            title: "Unix 毫秒",
                            value: output.milliseconds,
                            identifier: "harbor.catalog.timestamp.output.milliseconds"
                        )
                        outputRow(
                            title: "UTC (.SSSZ)",
                            value: output.utc,
                            identifier: "harbor.catalog.timestamp.output.utc"
                        )
                    }
                case .failure(let error):
                    let message = HarborTimestampDisplayFormatter.errorMessage(
                        for: error,
                        format: currentFormat,
                        rawText: currentText
                    )
                    switch error {
                    case .empty:
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.timestamp.empty")
                    case .invalidFormat:
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.timestamp.error.invalid-format")
                    case .invalidDate:
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.timestamp.error.invalid-date")
                    case .outOfRange:
                        Label(message, systemImage: "exclamationmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("harbor.catalog.timestamp.error.out-of-range")
                    }
                }
            } else {
                Text("输入 Unix 秒、整数毫秒或 UTC 时间后，将在此同步显示三种只读格式结果。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.timestamp.empty")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func outputRow(title: String, value: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospaced())
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func textBinding(for service: HarborTimestampConverter) -> Binding<String> {
        let snapshot = HarborTimestampEditSnapshot(service.requestRevisionToken)
        return Binding(
            get: { [weak store, weak service] in
                guard let store, let service, store.timestampConverter === service else { return "" }
                return service.request?.text ?? ""
            },
            set: { [weak store, weak service] newText in
                guard let store, let service else { return }
                if let token = store.setTimestampText(newText, originating: service, expectedToken: snapshot.expectedToken) {
                    snapshot.expectedToken = token
                }
            }
        )
    }

    func formatBinding(for service: HarborTimestampConverter) -> Binding<HarborTimestampFormat> {
        let snapshot = HarborTimestampEditSnapshot(service.requestRevisionToken)
        return Binding(
            get: { [weak store, weak service] in
                guard let store, let service, store.timestampConverter === service else { return .seconds }
                return service.request?.format ?? .seconds
            },
            set: { [weak store, weak service] newFormat in
                guard let store, let service else { return }
                if let token = store.setTimestampFormat(newFormat, originating: service, expectedToken: snapshot.expectedToken) {
                    snapshot.expectedToken = token
                }
            }
        )
    }

    func clearAction(for service: HarborTimestampConverter) -> @MainActor () -> Void {
        let snapshot = HarborTimestampEditSnapshot(service.requestRevisionToken)
        return { [weak store, weak service] in
            guard let store, let service else { return }
            if let token = store.clearTimestampConversion(originating: service, expectedToken: snapshot.expectedToken) {
                snapshot.expectedToken = token
            }
        }
    }
}
