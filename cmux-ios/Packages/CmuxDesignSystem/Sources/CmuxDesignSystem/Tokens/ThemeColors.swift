import SwiftUI

/// The semantic palette. Chrome is neutral: true black in dark, white in light, and a call to
/// action is the label color, never a hue. Hue is kept for meaning (success, danger, needs you).
public struct ThemeColors: Sendable, Hashable {
    // Grounds
    public var background = ColorToken(dark: "#000000", light: "#FFFFFF")
    public var backgroundGrouped = ColorToken(dark: "#000000", light: "#F2F2F7")
    public var surface = ColorToken(dark: "#1C1C1E", light: "#FFFFFF")
    public var surfaceRaised = ColorToken(dark: "#2C2C2E", light: "#F2F2F7")
    public var sheet = ColorToken(dark: "#1C1C1E", light: "#FFFFFF")
    public var bubble = ColorToken(dark: "#2C2C2E", light: "#EDEDED")
    public var codeBackground = ColorToken(dark: "#1C1C1E", light: "#F5F5F7")

    // Fills over a ground
    public var fill = ColorToken(dark: "#FFFFFF", light: "#000000", darkAlpha: 0.08, lightAlpha: 0.05)
    public var fillSelected = ColorToken(dark: "#FFFFFF", light: "#000000", darkAlpha: 0.16, lightAlpha: 0.09)
    public var fillPressed = ColorToken(dark: "#FFFFFF", light: "#000000", darkAlpha: 0.22, lightAlpha: 0.13)
    public var separator = ColorToken(dark: "#38383A", light: "#C6C6C8")
    public var scrim = ColorToken(dark: "#000000", light: "#000000", darkAlpha: 0.4, lightAlpha: 0.2)
    public var cardStroke = ColorToken(dark: "#FFFFFF", light: "#000000", darkAlpha: 0.10, lightAlpha: 0.08)
    public var shimmerBand = ColorToken(dark: "#FFFFFF", light: "#000000", darkAlpha: 0.06, lightAlpha: 0.04)

    // Text
    public var label = ColorToken(dark: "#FFFFFF", light: "#000000")
    public var label2 = ColorToken(
        dark: RGBA(hex: "#EBEBF5", alpha: 0.6), light: RGBA(hex: "#3C3C43", alpha: 0.6),
        darkHighContrast: RGBA(hex: "#EBEBF5", alpha: 0.7), lightHighContrast: RGBA(hex: "#3C3C43", alpha: 0.75)
    )
    public var label3 = ColorToken(
        dark: RGBA(hex: "#EBEBF5", alpha: 0.3), light: RGBA(hex: "#3C3C43", alpha: 0.3),
        darkHighContrast: RGBA(hex: "#EBEBF5", alpha: 0.42), lightHighContrast: RGBA(hex: "#3C3C43", alpha: 0.45)
    )
    /// Small print that must still read: `label2` in dark, darker in light (5.6:1 on white).
    public var legal = ColorToken(
        dark: RGBA(hex: "#EBEBF5", alpha: 0.6), light: RGBA(hex: "#3C3C43", alpha: 0.78),
        darkHighContrast: RGBA(hex: "#EBEBF5", alpha: 0.7), lightHighContrast: RGBA(hex: "#3C3C43", alpha: 0.85)
    )

    // Accent: neutral by default. A call to action is `accent` with `onAccent` text.
    public var accent = ColorToken(dark: "#FFFFFF", light: "#000000")
    public var onAccent = ColorToken(dark: "#000000", light: "#FFFFFF")

    // Meaning
    public var success = ColorToken(dark: "#30D158", light: "#34C759")
    public var danger = ColorToken(dark: "#FF453A", light: "#FF3B30")
    /// Small error text: light uses the high-contrast red (5.38:1 on white).
    public var dangerText = ColorToken(dark: "#FF453A", light: "#D70015")
    public var warning = ColorToken(dark: "#FFD60A", light: "#FFCC00")
    /// A textless mark that must read on its own (the "needs you" dot): at least 3:1.
    public var needsYou = ColorToken(dark: "#FF9F0A", light: "#C93400")
    public var offline = ColorToken(dark: "#48484A", light: "#C7C7CC")

    // Diff
    public var diffAddText = ColorToken(dark: "#3FB950", light: "#1A7F37")
    public var diffDeleteText = ColorToken(dark: "#F85149", light: "#CF222E")
    public var diffAddRow = ColorToken(dark: "#2EA043", light: "#DAFBE1", darkAlpha: 0.15)
    public var diffDeleteRow = ColorToken(dark: "#F85149", light: "#FFEBE9", darkAlpha: 0.15)

    public init() {}
}

/// A named team color: stored as its dark `#RRGGBB`, drawn per appearance.
public struct TeamColor: Sendable, Hashable, Identifiable {
    public let name: String
    public let dark: String
    public let light: String

    public var id: String { dark }
    public var token: ColorToken { ColorToken(dark: dark, light: light) }

    /// The 13 colors a team can take.
    public static let palette: [TeamColor] = [
        TeamColor(name: "Red", dark: "#FF453A", light: "#FF3B30"),
        TeamColor(name: "Orange", dark: "#FF9F0A", light: "#FF9500"),
        TeamColor(name: "Yellow", dark: "#FFD60A", light: "#FFCC00"),
        TeamColor(name: "Green", dark: "#30D158", light: "#34C759"),
        TeamColor(name: "Mint", dark: "#63E6E2", light: "#00C7BE"),
        TeamColor(name: "Teal", dark: "#40CBE0", light: "#30B0C7"),
        TeamColor(name: "Cyan", dark: "#64D2FF", light: "#32ADE6"),
        TeamColor(name: "Blue", dark: "#0A84FF", light: "#007AFF"),
        TeamColor(name: "Indigo", dark: "#5E5CE6", light: "#5856D6"),
        TeamColor(name: "Purple", dark: "#BF5AF2", light: "#AF52DE"),
        TeamColor(name: "Pink", dark: "#FF375F", light: "#FF2D55"),
        TeamColor(name: "Brown", dark: "#AC8E68", light: "#A2845E"),
        TeamColor(name: "Gray", dark: "#8E8E93", light: "#8E8E93"),
    ]

    /// The token for a stored `#RRGGBB`. A value outside the palette is used in both appearances.
    public static func token(forStoredHex hex: String) -> ColorToken {
        palette.first { $0.dark.caseInsensitiveCompare(hex) == .orderedSame }?.token ?? ColorToken(dark: hex, light: hex)
    }
}
