//
//  Color+AccentColor.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-24.
//

import SwiftUI
import Defaults

/// Subscribe only at the controls that use this setting. The music position
/// and HUD redraw frequently, but an NSColor archive changes very rarely.
@propertyWrapper
@MainActor
struct HarborAccent: DynamicProperty {
    @Default(.useCustomAccentColor) private var enabled
    @Default(.customAccentColorData) private var data

    var wrappedValue: Color {
        guard enabled, let data, let color = Self.decode(data) else { return .accentColor }
        return Color(nsColor: color)
    }

    private static var cachedData: Data?
    private static var cachedColor: NSColor?

    static func decode(_ data: Data) -> NSColor? {
        if data != cachedData {
            cachedColor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data)
            cachedData = data
        }
        return cachedColor
    }
}
