import Foundation

/// Literal sRGB component bytes only. No gamut conversion, screen access,
/// clipboard, CSS names, percentages, CSS functions or color management.
public struct HarborRGBA: Equatable, Sendable {
    public let red, green, blue: UInt8
    /// nil means alpha omitted; explicit 255 remains explicit.
    public let alpha: UInt8?
    public init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8? = nil) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }
    public var hex: String {
        let digits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = [35]
        for channel in [red, green, blue] + (alpha.map { [$0] } ?? []) {
            bytes.append(digits[Int(channel >> 4)])
            bytes.append(digits[Int(channel & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
public enum HarborColorInput: Equatable, Sendable {
    case hex(String)
    case rgb(red: String, green: String, blue: String, alpha: String?)
}
public enum HarborColorError: Equatable, Sendable { case invalidHex, invalidComponent, componentOutOfRange }
public enum HarborColorResult: Equatable, Sendable {
    case value(HarborRGBA)
    case failure(HarborColorError)
}
@MainActor public final class HarborColorConverter: HarborModule {
    public static let id = "local.color-converter"
    public static func descriptor() -> HarborModuleDescriptor {
        HarborModuleDescriptor(info: .init(id: id, title: "色值换算", capabilities: [])) { _, notify in
            HarborColorConverter(publish: notify)
        }
    }
    private let publish: () -> Void
    private var active = false
    public private(set) var request: HarborColorInput?
    public private(set) var result: HarborColorResult?
    public init(publish: @escaping () -> Void) { self.publish = publish }
    public func start() { active = true }
    public func stop() { active = false; request = nil; result = nil }
    public func setVisible(_ visible: Bool) {}
    public func update(_ input: HarborColorInput) {
        guard active, request != input else { return }
        request = input; result = Self.convert(input); publish()
    }
    public func clear() {
        guard active, request != nil else { return }
        request = nil; result = nil; publish()
    }
    // Unicode White_Space only. Format controls such as U+200B are never stripped.
    nonisolated private static func trimWhitespace(_ input: String) -> String {
        let scalars = input.unicodeScalars
        var lo = scalars.startIndex
        var hi = scalars.endIndex
        while lo < hi, scalars[lo].properties.isWhitespace { lo = scalars.index(after: lo) }
        while lo < hi {
            let prev = scalars.index(before: hi)
            guard scalars[prev].properties.isWhitespace else { break }
            hi = prev
        }
        return String(scalars[lo..<hi])
    }
    nonisolated public static func convert(_ input: HarborColorInput) -> HarborColorResult {
        switch input {
        case .hex(let text):
            let trimmed = trimWhitespace(text)
            let raw = trimmed.hasPrefix("#") ? trimmed.dropFirst() : trimmed[...]
            // CSS-style nibble shorthand RGB/RGBA and full RRGGBB/RRGGBBAA.
            let count = raw.utf8.count
            guard [3,4,6,8].contains(count) else { return .failure(.invalidHex) }
            var n: [UInt8] = []
            for b in raw.utf8 {
                switch b {
                case 48...57: n.append(b - 48)
                case 65...70: n.append(b - 55)
                case 97...102: n.append(b - 87)
                default: return .failure(.invalidHex)
                }
            }
            let channels: [UInt8]
            if count <= 4 { channels = n.map{ $0 * 17 } }
            else { channels = stride(from: 0, to: count, by: 2).map { n[$0] * 16 + n[$0+1] } }
            return .value(.init(red: channels[0], green: channels[1], blue: channels[2], alpha: channels.count == 4 ? channels[3] : nil))
        case let .rgb(r,g,b,a):
            var channels:[UInt8] = []
            for field in [r,g,b] + (a.map{[$0]} ?? []) {
                let text = trimWhitespace(field)
                guard !text.isEmpty else { return .failure(.invalidComponent) }
                var value = 0
                for byte in text.utf8 {
                    guard (48...57).contains(byte) else { return .failure(.invalidComponent) }
                    value = min(256, value * 10 + Int(byte - 48))
                }
                guard value <= 255 else { return .failure(.componentOutOfRange) }
                channels.append(UInt8(value))
            }
            return .value(.init(red: channels[0], green: channels[1], blue: channels[2], alpha: channels.count == 4 ? channels[3] : nil))
        }
    }
}
