import Foundation

/// Offline, on-demand mathematical conversions; no physical-domain restrictions
/// (e.g. negative lengths or temperatures below absolute zero can be converted).
public enum HarborUnit: String, CaseIterable, Sendable {
    public enum Family: String, CaseIterable, Sendable { case length, mass, temperature }
    case millimeter, centimeter, meter, kilometer, inch, foot, yard, mile
    case milligram, gram, kilogram, ounce, pound
    case celsius, fahrenheit, kelvin

    public var family: Family {
        switch self {
        case .millimeter, .centimeter, .meter, .kilometer, .inch, .foot, .yard, .mile: .length
        case .milligram, .gram, .kilogram, .ounce, .pound: .mass
        case .celsius, .fahrenheit, .kelvin: .temperature
        }
    }
    public var symbol: String {
        switch self {
        case .millimeter: "mm"; case .centimeter: "cm"; case .meter: "m"; case .kilometer: "km"
        case .inch: "in"; case .foot: "ft"; case .yard: "yd"; case .mile: "mi"
        case .milligram: "mg"; case .gram: "g"; case .kilogram: "kg"; case .ounce: "oz"; case .pound: "lb"
        case .celsius: "°C"; case .fahrenheit: "°F"; case .kelvin: "K"
        }
    }
    fileprivate var factor: Double? {
        switch self {
        case .millimeter: 0.001; case .centimeter: 0.01; case .meter: 1; case .kilometer: 1_000
        case .inch: 0.0254; case .foot: 0.3048; case .yard: 0.9144; case .mile: 1_609.344
        case .milligram: 0.000001; case .gram: 0.001; case .kilogram: 1; case .ounce: 0.028349523125; case .pound: 0.45359237
        case .celsius, .fahrenheit, .kelvin: nil
        }
    }
}

public struct HarborConversionRequest: Equatable, Sendable {
    public let value: Double
    public let from: HarborUnit
    public let to: HarborUnit
    public init(value: Double, from: HarborUnit, to: HarborUnit) {
        self.value = value; self.from = from; self.to = to
    }
}

public enum HarborConversionResult: Equatable, Sendable {
    case value(Double)
    case nonFiniteInput, incompatibleUnits, outOfRange, overflow, underflow
}

@MainActor public final class HarborUnitConverter: HarborModule {
    public static let id = "local.unit-converter"
    // Input domain is intentionally bounded far from floating-point extremes.
    // Zero (both signs) or magnitudes in [minimum, maximum] are supported.
    // Output may lie outside this domain; bounds constrain input only.
    nonisolated public static let minimumInputMagnitude: Double = 1e-100
    nonisolated public static let maximumInputMagnitude: Double = 1e100
    public static func descriptor() -> HarborModuleDescriptor {
        HarborModuleDescriptor(info: .init(id: id, title: "单位换算", capabilities: [])) { _, publish in
            HarborUnitConverter(publish: publish)
        }
    }
    private let publish: () -> Void
    private var active = false
    public private(set) var request: HarborConversionRequest?
    public private(set) var result: HarborConversionResult?
    public init(publish: @escaping () -> Void) { self.publish = publish }
    public func start() { active = true }
    public func stop() { active = false; request = nil; result = nil }
    public func setVisible(_ visible: Bool) {} // No visible or hidden recurring work.
    public func update(_ request: HarborConversionRequest) {
        guard active else { return }
        // Avoid duplicate publications even for repeated NaN input. Keep -0
        // distinct from +0 so the request faithfully represents the caller.
        if let old = self.request, old.from == request.from, old.to == request.to,
           old.value.bitPattern == request.value.bitPattern { return }
        self.request = request; result = Self.convert(request); publish()
    }
    public func clear() {
        guard active, request != nil else { return }
        request = nil; result = nil; publish()
    }
    nonisolated public static func convert(_ request: HarborConversionRequest) -> HarborConversionResult {
        let (v, a, b) = (request.value, request.from, request.to)
        guard v.isFinite else { return .nonFiniteInput }
        guard a.family == b.family else { return .incompatibleUnits }
        let magnitude = abs(v)
        guard v == 0 || (magnitude >= minimumInputMagnitude && magnitude <= maximumInputMagnitude) else { return .outOfRange }
        if a == b { return .value(v) }
        let output: Double
        if let source = a.factor, let target = b.factor {
            // Ratios are bounded by the supported unit table. The input
            // domain prevents overflow/underflow, including intermediate
            // rounding near Double.max and subnormal boundaries.
            output = v * (source / target)
            if v != 0 && output == 0 { return .underflow }
        } else {
            switch (a, b) {
            case (.celsius, .fahrenheit): output = 32.0.addingProduct(v, 1.8)
            case (.fahrenheit, .celsius): output = (v - 32) * (5.0 / 9)
            case (.celsius, .kelvin): output = v + 273.15
            case (.kelvin, .celsius): output = v - 273.15
            case (.kelvin, .fahrenheit): output = (-459.67).addingProduct(v, 1.8)
            case (.fahrenheit, .kelvin): output = (v + 459.67) * (5.0 / 9)
            default: return .incompatibleUnits
            }
        }
        return output.isFinite ? .value(output) : .overflow
    }
}
