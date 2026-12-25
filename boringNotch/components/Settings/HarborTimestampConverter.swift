import Foundation

public enum HarborTimestampFormat: String, CaseIterable, Sendable {
    case seconds, milliseconds, utc
}
public struct HarborTimestampInput: Equatable, Sendable {
    public let text: String
    public let format: HarborTimestampFormat
    public init(text: String, format: HarborTimestampFormat) { self.text = text; self.format = format }
}
public struct HarborTimestampOutput: Equatable, Sendable {
    public let epochMilliseconds: Int64
    public let seconds: String
    public let milliseconds: String
    public let utc: String
}
public enum HarborTimestampError: Equatable, Sendable { case empty, invalidFormat, invalidDate, outOfRange }
public enum HarborTimestampResult: Equatable, Sendable {
    case value(HarborTimestampOutput)
    case failure(HarborTimestampError)
}

/// Exact millisecond resolution, POSIX UTC (no leap-second notation),
/// proleptic Gregorian years 0001 through 9999. No clock/locale/timezone lookup.
@MainActor public final class HarborTimestampConverter: HarborModule {
    public static let id = "local.timestamp-converter"
    public static func descriptor() -> HarborModuleDescriptor {
        HarborModuleDescriptor(info: .init(id: id, title: "时间戳换算", capabilities: [])) { _, publish in
            HarborTimestampConverter(publish: publish)
        }
    }
    public final class RequestRevisionToken { fileprivate init() {} }
    public private(set) var requestRevisionToken = RequestRevisionToken()
    private let publish: () -> Void
    private var active = false
    public private(set) var request: HarborTimestampInput?
    public private(set) var result: HarborTimestampResult?
    public init(publish: @escaping () -> Void) { self.publish = publish }
    public func start() { active = true }
    public func stop() { active = false; request = nil; result = nil; requestRevisionToken = RequestRevisionToken() }
    public func setVisible(_ visible: Bool) {}
    @discardableResult public func update(_ input: HarborTimestampInput) -> RequestRevisionToken? {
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

    nonisolated public static var minimumMilliseconds: Int64 { -62_135_596_800_000 }
    nonisolated public static var maximumMilliseconds: Int64 { 253_402_300_799_999 }

    nonisolated public static func convert(_ input: HarborTimestampInput) -> HarborTimestampResult {
        let scalars = input.text.unicodeScalars
        var lo = scalars.startIndex, hi = scalars.endIndex
        while lo < hi, scalars[lo].properties.isWhitespace { lo = scalars.index(after: lo) }
        while lo < hi {
            let p = scalars.index(before: hi)
            guard scalars[p].properties.isWhitespace else { break }
            hi = p
        }
        guard lo < hi else { return .failure(.empty) }
        let text = scalars[lo..<hi]
        if input.format == .utc {
            // Read no more than maximum valid ISO length plus one scalar.
            let a = Array(text.prefix(25)).map(\.value)
            guard a.count == 20 || a.count == 24,
                  a[4] == 45, a[7] == 45, a[10] == 84,
                  a[13] == 58, a[16] == 58, a.last == 90,
                  a.count == 20 || a[19] == 46 else { return .failure(.invalidFormat) }
            func digits(_ range: Range<Int>) -> Int64? {
                var n: Int64 = 0
                for i in range {
                    guard (48...57).contains(a[i]) else { return nil }
                    n = n * 10 + Int64(a[i] - 48)
                }
                return n
            }
            guard let y = digits(0..<4), let m = digits(5..<7), let d = digits(8..<10),
                  let h = digits(11..<13), let min = digits(14..<16),
                  let sec = digits(17..<19),
                  let milli = a.count == 24 ? digits(20..<23) : 0 else { return .failure(.invalidFormat) }
            guard y >= 1, m >= 1, m <= 12, d >= 1, d <= daysInMonth(y, m),
                  h < 24, min < 60, sec < 60 else { return .failure(.invalidDate) }
            let days = absoluteDays(y, m, d) - absoluteDays(1970, 1, 1)
            return output(days * 86_400_000 + h * 3_600_000 + min * 60_000 + sec * 1_000 + milli)
        }
        // ASCII signed decimal, optional milliseconds fraction only in seconds mode.
        var position = text.startIndex
        var negative = false
        if text[position].value == 45 || text[position].value == 43 {
            negative = text[position].value == 45
            position = text.index(after: position)
        }
        var whole: Int64 = 0, fraction: Int64 = 0
        var hasWhole = false, decimal = false, fractionDigits = 0, overflow = false
        while position < text.endIndex {
            let v = text[position].value
            position = text.index(after: position)
            if v == 46, input.format == .seconds, !decimal, hasWhole { decimal = true; continue }
            guard (48...57).contains(v) else { return .failure(.invalidFormat) }
            let digit = Int64(v - 48)
            if decimal {
                guard fractionDigits < 3 else { return .failure(.invalidFormat) }
                fraction = fraction * 10 + digit; fractionDigits += 1
            } else {
                hasWhole = true
                if !overflow {
                    let (a, o1) = whole.multipliedReportingOverflow(by: 10)
                    let (b, o2) = a.addingReportingOverflow(digit)
                    overflow = o1 || o2; whole = b
                }
            }
        }
        guard hasWhole, !decimal || fractionDigits > 0 else { return .failure(.invalidFormat) }
        guard !overflow else { return .failure(.outOfRange) }
        if input.format == .seconds {
            while fractionDigits < 3 { fraction *= 10; fractionDigits += 1 }
            let (a, o1) = whole.multipliedReportingOverflow(by: 1000)
            let (b, o2) = a.addingReportingOverflow(fraction)
            guard !o1, !o2 else { return .failure(.outOfRange) }
            whole = b
        }
        return output(negative ? -whole : whole)
    }
    nonisolated private static func leap(_ y: Int64) -> Bool { y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) }
    nonisolated private static func daysInMonth(_ y: Int64, _ m: Int64) -> Int64 {
        switch m { case 2: return leap(y) ? 29 : 28; case 4,6,9,11: return 30; default: return 31 }
    }
    // Days from 0001-01-01, validated positive years only.
    nonisolated private static func absoluteDays(_ y: Int64, _ m: Int64, _ d: Int64) -> Int64 {
        let p = y - 1
        var n = p * 365 + p / 4 - p / 100 + p / 400 + d - 1
        for i in 1..<m { n += daysInMonth(y, i) }
        return n
    }
    nonisolated private static func output(_ ms: Int64) -> HarborTimestampResult {
        guard ms >= minimumMilliseconds, ms <= maximumMilliseconds else { return .failure(.outOfRange) }
        var days = ms / 86_400_000
        var rem = ms % 86_400_000
        if rem < 0 { days -= 1; rem += 86_400_000 }
        let absDays = days + absoluteDays(1970, 1, 1)
        // Binary search for year in a bounded, locale-independent domain.
        var lo: Int64 = 1, hi: Int64 = 10_000
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if absoluteDays(mid, 1, 1) <= absDays { lo = mid } else { hi = mid }
        }
        var day = absDays - absoluteDays(lo, 1, 1)
        var month: Int64 = 1
        while day >= daysInMonth(lo, month) { day -= daysInMonth(lo, month); month += 1 }
        func pad(_ n: Int64, _ width: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        let utc = "\(pad(lo,4))-\(pad(month,2))-\(pad(day+1,2))T\(pad(rem/3_600_000,2)):\(pad(rem/60_000%60,2)):\(pad(rem/1000%60,2)).\(pad(rem%1000,3))Z"
        let mag = abs(ms)
        let seconds = (ms < 0 ? "-" : "") + String(mag / 1000) + "." + pad(mag % 1000, 3)
        return .value(.init(epochMilliseconds: ms, seconds: seconds, milliseconds: String(ms), utc: utc))
    }
}
