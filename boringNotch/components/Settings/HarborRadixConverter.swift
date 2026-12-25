import Foundation

public enum HarborRadix: Int, CaseIterable, Sendable {
    case binary = 2, octal = 8, decimal = 10, hexadecimal = 16
}
public struct HarborRadixInput: Equatable, Sendable {
    public let text: String
    public let radix: HarborRadix
    public init(text: String, radix: HarborRadix) { self.text = text; self.radix = radix }
}
public struct HarborRadixOutput: Equatable, Sendable {
    public let value: UInt64
    public func text(in base: HarborRadix) -> String {
        String(value, radix: base.rawValue, uppercase: true)
    }
}
public enum HarborRadixError: Equatable, Sendable { case empty, invalidDigit, overflow }
public enum HarborRadixResult: Equatable, Sendable {
    case value(HarborRadixOutput)
    case failure(HarborRadixError)
}

/// Pure conversion of unsigned 64-bit integers. Selected base controls how
/// ASCII digits are interpreted; no sign, prefix, suffix or separators.
/// Output is exact, uppercase, unpadded and without prefix/suffix.
@MainActor public final class HarborRadixConverter: HarborModule {
    public static let id = "local.radix-converter"
    public static func descriptor() -> HarborModuleDescriptor {
        HarborModuleDescriptor(info: .init(id: id, title: "进制换算", capabilities: [])) { _, publish in
            HarborRadixConverter(publish: publish)
        }
    }
    /// Retained object identity avoids counter wrap and address reuse while
    /// an older editor still holds its snapshot. Only this module mutates it.
    public final class RequestRevisionToken {
        fileprivate init() {}
    }
    public private(set) var requestRevisionToken = RequestRevisionToken()
    private let publish: () -> Void
    private var active = false
    public private(set) var request: HarborRadixInput?
    public private(set) var result: HarborRadixResult?
    public init(publish: @escaping () -> Void) { self.publish = publish }
    public func start() { active = true }
    public func stop() { active = false; request = nil; result = nil; requestRevisionToken = RequestRevisionToken() }
    public func setVisible(_ visible: Bool) {}
    @discardableResult public func update(_ input: HarborRadixInput) -> RequestRevisionToken? {
        guard active else { return nil }
        guard request != input else { return requestRevisionToken }
        request = input; result = Self.convert(input)
        let revision = RequestRevisionToken()
        requestRevisionToken = revision
        publish()
        return revision
    }
    @discardableResult public func clear() -> RequestRevisionToken? {
        guard active else { return nil }
        guard request != nil else { return requestRevisionToken }
        request = nil; result = nil
        let revision = RequestRevisionToken()
        requestRevisionToken = revision
        publish()
        return revision
    }
    nonisolated public static func convert(_ request: HarborRadixInput) -> HarborRadixResult {
        let s = request.text.unicodeScalars
        var lo = s.startIndex, hi = s.endIndex
        while lo < hi, s[lo].properties.isWhitespace { lo = s.index(after: lo) }
        while lo < hi {
            let p = s.index(before: hi)
            guard s[p].properties.isWhitespace else { break }
            hi = p
        }
        guard lo < hi else { return .failure(.empty) }
        var value: UInt64 = 0
        var overflow = false
        let base = UInt64(request.radix.rawValue)
        // Validate all input even after overflow so malformed digits are
        // never misreported as a valid-but-too-large integer.
        for scalar in s[lo..<hi] {
            let d: UInt64
            switch scalar.value {
            case 48...57: d = UInt64(scalar.value - 48)
            case 65...70: d = UInt64(scalar.value - 55)
            case 97...102: d = UInt64(scalar.value - 87)
            default: return .failure(.invalidDigit)
            }
            guard d < base else { return .failure(.invalidDigit) }
            if !overflow {
                let (scaled, a) = value.multipliedReportingOverflow(by: base)
                let (sum, b) = scaled.addingReportingOverflow(d)
                overflow = a || b
                value = sum
            }
        }
        return overflow ? .failure(.overflow) : .value(.init(value: value))
    }
}
