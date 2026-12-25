import AppKit
import Foundation
import SwiftUI

public enum HarborNumericInputError: Equatable, Sendable {
    case syntax
    case nonFinite
    case outOfRange
    case underflow
}

public enum HarborNumericParseOutcome: Equatable, Sendable {
    case empty
    case valid(Double)
    case failure(HarborNumericInputError)
}

public struct HarborFormattedNumber: Equatable, Sendable {
    public let text: String
    public let isRounded: Bool

    public init(text: String, isRounded: Bool) {
        self.text = text
        self.isRounded = isRounded
    }
}

public enum HarborConverterNumberParser {
    public static func decimalSeparator(for locale: Locale) -> String {
        if let separator = locale.decimalSeparator, !separator.isEmpty {
            return separator
        }
        return "."
    }

    public static func parse(_ raw: String, locale: Locale = .current) -> HarborNumericParseOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        var index = trimmed.startIndex
        var isNegative = false
        if trimmed[index] == "+" || trimmed[index] == "-" {
            isNegative = (trimmed[index] == "-")
            index = trimmed.index(after: index)
            guard index < trimmed.endIndex else { return .failure(.syntax) }
        }

        let lowerBody = trimmed[index...].lowercased()
        if lowerBody == "nan" || lowerBody == "snan" || lowerBody == "qnan"
            || lowerBody == "inf" || lowerBody == "infinity" || lowerBody == "∞"
        {
            return .failure(.nonFinite)
        }

        let separator = decimalSeparator(for: locale)
        let intStart = index
        while index < trimmed.endIndex, isASCIIDigit(trimmed[index]) {
            index = trimmed.index(after: index)
        }
        let integerDigits = trimmed[intStart..<index]

        var fractionDigits: Substring = trimmed[index..<index]
        if trimmed[index...].hasPrefix(separator) {
            index = trimmed.index(index, offsetBy: separator.count)
            let fracStart = index
            while index < trimmed.endIndex, isASCIIDigit(trimmed[index]) {
                index = trimmed.index(after: index)
            }
            fractionDigits = trimmed[fracStart..<index]
        }

        guard !integerDigits.isEmpty || !fractionDigits.isEmpty else {
            return .failure(.syntax)
        }

        var exponentIsNegative = false
        var exponentDigits: Substring = trimmed[index..<index]
        if index < trimmed.endIndex, trimmed[index] == "e" || trimmed[index] == "E" {
            index = trimmed.index(after: index)
            guard index < trimmed.endIndex else { return .failure(.syntax) }
            if trimmed[index] == "+" || trimmed[index] == "-" {
                exponentIsNegative = (trimmed[index] == "-")
                index = trimmed.index(after: index)
            }
            let expStart = index
            while index < trimmed.endIndex, isASCIIDigit(trimmed[index]) {
                index = trimmed.index(after: index)
            }
            exponentDigits = trimmed[expStart..<index]
            guard !exponentDigits.isEmpty else { return .failure(.syntax) }
        }

        guard index == trimmed.endIndex else {
            return .failure(.syntax)
        }

        let firstNonZeroInt = integerDigits.firstIndex(where: { $0 != "0" })
        let firstNonZeroFrac = fractionDigits.firstIndex(where: { $0 != "0" })
        if firstNonZeroInt == nil && firstNonZeroFrac == nil {
            return .valid(isNegative ? -0.0 : 0.0)
        }

        let sigExp: Int64
        if let nz = firstNonZeroInt {
            sigExp = Int64(integerDigits.distance(from: nz, to: integerDigits.endIndex) - 1)
        } else if let nz = firstNonZeroFrac {
            sigExp = -Int64(fractionDigits.distance(from: fractionDigits.startIndex, to: nz) + 1)
        } else {
            return .valid(isNegative ? -0.0 : 0.0)
        }

        let expCap: Int64 = 1_000_000
        var expMagnitude: Int64 = 0
        for ch in exponentDigits {
            let digit = Int64((ch.asciiValue ?? 48) - 48)
            if expMagnitude < expCap {
                expMagnitude = min(expCap, expMagnitude * 10 + digit)
            }
        }
        let signedExp = exponentIsNegative ? -expMagnitude : expMagnitude
        let totalExp = sigExp + signedExp

        if totalExp < -324 {
            return .failure(.underflow)
        }
        if totalExp > 308 {
            return .failure(.outOfRange)
        }

        var canonical = isNegative ? "-" : ""
        canonical.append(contentsOf: integerDigits.isEmpty ? "0" : integerDigits)
        if !fractionDigits.isEmpty {
            canonical.append(".")
            canonical.append(contentsOf: fractionDigits)
        }
        if !exponentDigits.isEmpty {
            canonical.append("e")
            if exponentIsNegative {
                canonical.append("-")
            }
            canonical.append(contentsOf: exponentDigits)
        }

        guard let value = Double(canonical) else {
            return .failure(.syntax)
        }
        if !value.isFinite {
            return .failure(.outOfRange)
        }
        if value == 0 {
            return .failure(.underflow)
        }
        let magnitude = abs(value)
        if magnitude < HarborUnitConverter.minimumInputMagnitude
            || magnitude > HarborUnitConverter.maximumInputMagnitude
        {
            return .failure(.outOfRange)
        }
        return .valid(value)
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        return scalar.value >= 48 && scalar.value <= 57
    }
}

public enum HarborConverterNumberFormatter {
    public static func formatExactRoundtrip(_ value: Double, locale: Locale = .current) -> String {
        guard value.isFinite else { return "非有限值" }
        if value == 0 {
            return value.sign == .minus ? "-0" : "0"
        }
        var raw = String(value)
        if !raw.contains("e"), !raw.contains("E"), raw.hasSuffix(".0") {
            raw.removeLast(2)
        } else {
            raw = normalizeScientificExponent(raw)
        }
        let separator = HarborConverterNumberParser.decimalSeparator(for: locale)
        return separator == "." ? raw : raw.replacingOccurrences(of: ".", with: separator)
    }

    public static func formatDisplay(_ value: Double, locale: Locale = .current) -> HarborFormattedNumber {
        guard value.isFinite else {
            return HarborFormattedNumber(text: "非有限值", isRounded: false)
        }
        if value == 0 {
            return HarborFormattedNumber(text: value.sign == .minus ? "-0" : "0", isRounded: false)
        }
        let posix = Locale(identifier: "en_US_POSIX")
        let raw = String(format: "%.9g", locale: posix, value)
        let normalized = normalizeScientificExponent(raw)
        let isRounded = (Double(normalized) != value)
        let separator = HarborConverterNumberParser.decimalSeparator(for: locale)
        let localized = separator == "." ? normalized : normalized.replacingOccurrences(of: ".", with: separator)
        return HarborFormattedNumber(text: localized, isRounded: isRounded)
    }

    public static func format(_ value: Double, locale: Locale = .current) -> String {
        formatDisplay(value, locale: locale).text
    }

    private static func normalizeScientificExponent(_ text: String) -> String {
        guard let eIndex = text.firstIndex(where: { $0 == "e" || $0 == "E" }) else {
            return text
        }
        let mantissa = text[..<eIndex]
        var expPart = text[text.index(after: eIndex)...]
        var sign = ""
        if expPart.first == "-" {
            sign = "-"
            expPart = expPart.dropFirst()
        } else if expPart.first == "+" {
            expPart = expPart.dropFirst()
        }
        let stripped = expPart.drop(while: { $0 == "0" })
        let expDigits = stripped.isEmpty ? "0" : String(stripped)
        return "\(mantissa)e\(sign)\(expDigits)"
    }
}

public enum HarborConverterUnitCatalog {
    public static func units(in family: HarborUnit.Family) -> [HarborUnit] {
        HarborUnit.allCases.filter { $0.family == family }
    }

    public static func defaultUnits(for family: HarborUnit.Family) -> (from: HarborUnit, to: HarborUnit) {
        switch family {
        case .length: (.meter, .kilometer)
        case .mass: (.gram, .kilogram)
        case .temperature: (.celsius, .fahrenheit)
        }
    }

    public static func familyTitle(_ family: HarborUnit.Family) -> String {
        switch family {
        case .length: "长度"
        case .mass: "质量"
        case .temperature: "温度"
        }
    }

    public static func unitDisplayName(_ unit: HarborUnit) -> String {
        let name: String = switch unit {
        case .millimeter: "毫米"
        case .centimeter: "厘米"
        case .meter: "米"
        case .kilometer: "千米"
        case .inch: "英寸"
        case .foot: "英尺"
        case .yard: "码"
        case .mile: "英里"
        case .milligram: "毫克"
        case .gram: "克"
        case .kilogram: "千克"
        case .ounce: "盎司"
        case .pound: "磅"
        case .celsius: "摄氏度"
        case .fahrenheit: "华氏度"
        case .kelvin: "开尔文"
        }
        return "\(name) (\(unit.symbol))"
    }
}

@MainActor
public extension HarborModuleCatalogStore {
    var unitConverter: HarborUnitConverter? {
        registry.service(HarborUnitConverter.id) as? HarborUnitConverter
    }

    var isUnitConverterEnabled: Bool {
        unitConverter != nil
    }

    var unitConverterRequest: HarborConversionRequest? {
        unitConverter?.request
    }

    var unitConverterResult: HarborConversionResult? {
        unitConverter?.result
    }

    func updateUnitConversion(_ request: HarborConversionRequest) {
        guard !isTerminated, let converter = unitConverter else { return }
        converter.update(request)
    }

    func clearUnitConversion() {
        guard !isTerminated, let converter = unitConverter else { return }
        converter.clear()
    }
}

@MainActor
public struct HarborConverterUIState {
    public var family: HarborUnit.Family = .length
    public var fromUnit: HarborUnit = .meter
    public var toUnit: HarborUnit = .kilometer
    public var draftText: String = ""
    public var localError: HarborNumericInputError?
    public private(set) var lastSyncedRequest: HarborConversionRequest?

    private weak var observedService: HarborUnitConverter?
    private var hasObservedService = false

    public init() {}

    public init(store: HarborModuleCatalogStore, locale: Locale = .current) {
        syncFromStore(store, locale: locale)
    }

    public var availableUnits: [HarborUnit] {
        HarborConverterUnitCatalog.units(in: family)
    }

    public func isBound(to service: HarborUnitConverter?) -> Bool {
        matchesObservedService(service)
    }

    public mutating func syncFromStore(
        _ store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard !store.isTerminated, let current = store.unitConverter else {
            if hasObservedService || !draftText.isEmpty || localError != nil || lastSyncedRequest != nil {
                resetForDisabled()
            }
            return
        }

        if !matchesObservedService(current) {
            observedService = current
            hasObservedService = true
            draftText = ""
            localError = nil
            lastSyncedRequest = nil
            if let synced = current.request {
                applySyncedRequest(synced, locale: locale)
            } else {
                resetUnitsToDefault()
            }
            return
        }

        let synced = current.request
        if !Self.requestsBitwiseEqual(synced, lastSyncedRequest) {
            if let synced {
                applySyncedRequest(synced, locale: locale)
            } else {
                lastSyncedRequest = nil
                draftText = ""
                localError = nil
            }
        }
    }

    public mutating func applyDraft(
        _ text: String,
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        draftText = text
        switch HarborConverterNumberParser.parse(text, locale: locale) {
        case .empty:
            localError = nil
            store.clearUnitConversion()
            lastSyncedRequest = current.request
        case .valid(let value):
            localError = nil
            let request = HarborConversionRequest(value: value, from: fromUnit, to: toUnit)
            store.updateUnitConversion(request)
            lastSyncedRequest = current.request
        case .failure(let error):
            localError = error
        }
    }

    public mutating func selectFamily(
        _ newFamily: HarborUnit.Family,
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        guard family != newFamily else { return }
        family = newFamily
        let defaults = HarborConverterUnitCatalog.defaultUnits(for: newFamily)
        fromUnit = defaults.from
        toUnit = defaults.to
        recomputeAfterUnitChange(current: current, store: store, locale: locale)
    }

    public mutating func selectFromUnit(
        _ unit: HarborUnit,
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        guard unit.family == family, fromUnit != unit else { return }
        fromUnit = unit
        recomputeAfterUnitChange(current: current, store: store, locale: locale)
    }

    public mutating func selectToUnit(
        _ unit: HarborUnit,
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        guard unit.family == family, toUnit != unit else { return }
        toUnit = unit
        recomputeAfterUnitChange(current: current, store: store, locale: locale)
    }

    public mutating func swapUnits(
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        let previousFrom = fromUnit
        fromUnit = toUnit
        toUnit = previousFrom
        recomputeAfterUnitChange(current: current, store: store, locale: locale)
    }

    public mutating func clear(
        store: HarborModuleCatalogStore,
        locale: Locale = .current
    ) {
        guard let current = guardCurrentService(store, locale: locale) else { return }
        draftText = ""
        localError = nil
        store.clearUnitConversion()
        lastSyncedRequest = current.request
    }

    private mutating func guardCurrentService(
        _ store: HarborModuleCatalogStore,
        locale: Locale
    ) -> HarborUnitConverter? {
        guard !store.isTerminated, let current = store.unitConverter else {
            resetForDisabled()
            return nil
        }
        guard matchesObservedService(current),
              Self.requestsBitwiseEqual(current.request, lastSyncedRequest)
        else {
            syncFromStore(store, locale: locale)
            return nil
        }
        return current
    }

    private func matchesObservedService(_ current: HarborUnitConverter?) -> Bool {
        switch current {
        case nil:
            return !hasObservedService
        case let live?:
            return hasObservedService && (observedService === live)
        }
    }

    private mutating func recomputeAfterUnitChange(
        current: HarborUnitConverter,
        store: HarborModuleCatalogStore,
        locale: Locale
    ) {
        if let synced = current.request, Self.isValidInputValue(synced.value) {
            if case .valid(let parsed) = HarborConverterNumberParser.parse(draftText, locale: locale),
               parsed.bitPattern == synced.value.bitPattern
            {
                localError = nil
            } else {
                draftText = HarborConverterNumberFormatter.formatExactRoundtrip(synced.value, locale: locale)
                localError = nil
            }
            let request = HarborConversionRequest(value: synced.value, from: fromUnit, to: toUnit)
            store.updateUnitConversion(request)
            lastSyncedRequest = current.request
            return
        }

        switch HarborConverterNumberParser.parse(draftText, locale: locale) {
        case .valid(let value):
            localError = nil
            let request = HarborConversionRequest(value: value, from: fromUnit, to: toUnit)
            store.updateUnitConversion(request)
            lastSyncedRequest = current.request
        case .empty:
            localError = nil
        case .failure(let error):
            localError = error
        }
    }

    private mutating func applySyncedRequest(
        _ request: HarborConversionRequest,
        locale: Locale
    ) {
        lastSyncedRequest = request
        applySyncedUnits(from: request)
        localError = nil
        if Self.isValidInputValue(request.value) {
            draftText = HarborConverterNumberFormatter.formatExactRoundtrip(request.value, locale: locale)
        } else {
            draftText = ""
        }
    }

    private mutating func applySyncedUnits(from request: HarborConversionRequest) {
        guard request.from.family == request.to.family else { return }
        family = request.from.family
        fromUnit = request.from
        toUnit = request.to
    }

    private mutating func resetForDisabled() {
        observedService = nil
        hasObservedService = false
        lastSyncedRequest = nil
        draftText = ""
        localError = nil
        resetUnitsToDefault()
    }

    private mutating func resetUnitsToDefault() {
        family = .length
        let defaults = HarborConverterUnitCatalog.defaultUnits(for: .length)
        fromUnit = defaults.from
        toUnit = defaults.to
    }

    private static func isValidInputValue(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        if value == 0 { return true }
        let magnitude = abs(value)
        return magnitude >= HarborUnitConverter.minimumInputMagnitude
            && magnitude <= HarborUnitConverter.maximumInputMagnitude
    }

    private static func requestsBitwiseEqual(
        _ a: HarborConversionRequest?,
        _ b: HarborConversionRequest?
    ) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (lhs?, rhs?):
            lhs.from == rhs.from
                && lhs.to == rhs.to
                && lhs.value.bitPattern == rhs.value.bitPattern
        default: false
        }
    }
}

@MainActor
private struct HarborConverterRevisionSyncModifier: ViewModifier {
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
public struct HarborConverterCatalogView: View {
    @ObservedObject private var store: HarborModuleCatalogStore
    private let locale: Locale
    @State private var uiState: HarborConverterUIState

    public init(store: HarborModuleCatalogStore = .shared, locale: Locale = .current) {
        self.store = store
        self.locale = locale
        _uiState = State(initialValue: HarborConverterUIState(store: store, locale: locale))
    }

    public var body: some View {
        Section("单位换算") {
            converterCard
        }
        .modifier(HarborConverterRevisionSyncModifier(revision: store.revision) {
            uiState.syncFromStore(store, locale: locale)
        })
    }

    private var converterCard: some View {
        let enabled = store.isUnitConverterEnabled
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("本地单位换算", systemImage: "arrow.left.arrow.right")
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
                    .accessibilityLabel("单位换算状态")
                    .accessibilityValue(enabled ? "已启用" : "未启用")
            }

            Divider()

            if enabled {
                enabledContent
            } else {
                Label("在上方启用“单位换算”组件后即可在此进行离线换算。", systemImage: "arrow.left.arrow.right")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.converter.disabled")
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
        let separator = HarborConverterNumberParser.decimalSeparator(for: locale)
        let familyUnits = uiState.availableUnits
        let showsTemperatureDisclaimer =
            uiState.family == .temperature
            || store.unitConverterRequest?.from.family == .temperature

        return VStack(alignment: .leading, spacing: 12) {
            Picker("量纲分类", selection: Binding(
                get: { uiState.family },
                set: { uiState.selectFamily($0, store: store, locale: locale) }
            )) {
                ForEach(HarborUnit.Family.allCases, id: \.self) { family in
                    Text(HarborConverterUnitCatalog.familyTitle(family)).tag(family)
                }
            }
            .pickerStyle(.segmented)
            .disabled(store.isTerminated)
            .accessibilityLabel("单位量纲分类")
            .accessibilityIdentifier("harbor.catalog.converter.family")

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("同步数值输入")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("小数点：\(separator) · 支持科学计数法")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    TextField(
                        "例如 12\(separator)5 或 -0 或 1e-4",
                        text: Binding(
                            get: { uiState.draftText },
                            set: { uiState.applyDraft($0, store: store, locale: locale) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.isTerminated)
                    .accessibilityLabel("换算数值输入")
                    .accessibilityIdentifier("harbor.catalog.converter.input")

                    Button {
                        uiState.clear(store: store, locale: locale)
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isTerminated || (uiState.draftText.isEmpty && store.unitConverterRequest == nil))
                    .accessibilityLabel("清空换算输入与结果")
                    .accessibilityIdentifier("harbor.catalog.converter.clear")
                }

                if let error = uiState.localError {
                    Label(localErrorMessage(error, separator: separator), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("harbor.catalog.converter.local-error")
                }
            }

            HStack(alignment: .center, spacing: 8) {
                Picker("源单位", selection: Binding(
                    get: { uiState.fromUnit },
                    set: { uiState.selectFromUnit($0, store: store, locale: locale) }
                )) {
                    ForEach(familyUnits, id: \.self) { unit in
                        Text(HarborConverterUnitCatalog.unitDisplayName(unit)).tag(unit)
                    }
                }
                .labelsHidden()
                .disabled(store.isTerminated)
                .accessibilityLabel("源单位")
                .accessibilityIdentifier("harbor.catalog.converter.from")

                Button {
                    uiState.swapUnits(store: store, locale: locale)
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .disabled(store.isTerminated)
                .accessibilityLabel("交换源单位与目标单位")
                .accessibilityIdentifier("harbor.catalog.converter.swap")

                Picker("目标单位", selection: Binding(
                    get: { uiState.toUnit },
                    set: { uiState.selectToUnit($0, store: store, locale: locale) }
                )) {
                    ForEach(familyUnits, id: \.self) { unit in
                        Text(HarborConverterUnitCatalog.unitDisplayName(unit)).tag(unit)
                    }
                }
                .labelsHidden()
                .disabled(store.isTerminated)
                .accessibilityLabel("目标单位")
                .accessibilityIdentifier("harbor.catalog.converter.to")
            }

            synchronizedResultPanel

            if showsTemperatureDisclaimer {
                Label("温度换算仅按离线数学公式计算，不限制绝对零度以下的物理边界。", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.converter.temperature-disclaimer")
            }
        }
    }

    private var synchronizedResultPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("已同步换算")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            if let request = store.unitConverterRequest, let result = store.unitConverterResult {
                let sourceText = "\(HarborConverterNumberFormatter.formatExactRoundtrip(request.value, locale: locale)) \(request.from.symbol)"
                switch result {
                case .value(let converted):
                    let formatted = HarborConverterNumberFormatter.formatDisplay(converted, locale: locale)
                    let targetText = "\(formatted.text) \(request.to.symbol)"
                    let relationSymbol = formatted.isRounded ? "≈" : "="
                    let relationSpeech = formatted.isRounded ? "约等于" : "等于"
                    Text("\(sourceText) \(relationSymbol) \(targetText)")
                        .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("已同步换算结果")
                        .accessibilityValue("\(sourceText) \(relationSpeech) \(targetText)")
                        .accessibilityIdentifier("harbor.catalog.converter.result")
                case .nonFiniteInput, .incompatibleUnits, .outOfRange, .overflow, .underflow:
                    Label(backendErrorMessage(result), systemImage: "exclamationmark.octagon.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("harbor.catalog.converter.result")
                }
            } else {
                Text("输入有效数值后将在此显示跨窗口同步的换算结果。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harbor.catalog.converter.result")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func localErrorMessage(_ error: HarborNumericInputError, separator: String) -> String {
        switch error {
        case .syntax:
            "本地输入格式无效：请仅输入数字、可选正负号、区域小数点（“\(separator)”）与科学计数法，勿使用千位分隔符。"
        case .nonFinite:
            "本地输入为非有限值（如 NaN 或 Infinity），无法换算。"
        case .outOfRange:
            "本地输入超出允许范围：仅支持 ±0 或绝对值在 1e-100 至 1e100 之间的有限数值（即 ±[1e-100, 1e100]）。"
        case .underflow:
            "本地输入为非零极小值并下溢为 0（例如 1e-999），已被拒绝。"
        }
    }

    private func backendErrorMessage(_ result: HarborConversionResult) -> String {
        switch result {
        case .value:
            ""
        case .nonFiniteInput:
            "换算失败：输入为非有限数值。"
        case .incompatibleUnits:
            "换算失败：源单位与目标单位不属于同一量纲。"
        case .outOfRange:
            "换算失败：输入超出允许范围（仅支持 ±0 或 ±[1e-100, 1e100]）。"
        case .overflow:
            "换算失败：换算结果发生上溢。"
        case .underflow:
            "换算失败：非零换算结果下溢为 0。"
        }
    }
}
