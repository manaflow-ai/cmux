import SwiftUI

/// The semantic palette.
///
/// Chrome is neutral: true black in dark, white in light, and the accent is the foreground color
/// (white in dark, black in light). There is no blue in chrome. The only saturated hues are status
/// (system green, red, yellow, orange) and a team's own color, which is the person's content.
///
/// Every color a screen draws comes from here. A literal color in a feature is a bug:
/// `PaletteTests` holds the contrast floor for each text token on each ground.
public enum Palette {
    // MARK: Grounds

    /// Every root, list and transcript.
    public static let bg = pair(0x000000, 0xFFFFFF)
    /// Grouped lists (Settings).
    public static let bgGrouped = pair(0x000000, 0xF2F2F7)
    /// Grouped rows and cards.
    public static let surface = pair(0x1C1C1E, 0xFFFFFF)
    /// Cards on `surface`, skeleton bars, inline inputs.
    public static let surfaceRaised = pair(0x2C2C2E, 0xF2F2F7)
    /// A full-height sheet.
    public static let sheet = pair(0x1C1C1E, 0xFFFFFF)
    /// The person's own message bubble.
    public static let bubble = pair(0x2C2C2E, 0xEDEDED)
    /// Code and diff cards.
    public static let codeBg = pair(0x1C1C1E, 0xF5F5F7)

    // MARK: Fills

    /// Idle chips, key caps, small circles.
    public static let fill = wash(dark: 0.08, light: 0.05)
    /// A selected row or chip.
    public static let fillSelected = wash(dark: 0.16, light: 0.09)
    /// A pressed row or key.
    public static let fillPressed = wash(dark: 0.22, light: 0.13)
    /// Hairlines.
    public static let separator = pair(0x38383A, 0xC6C6C8)

    // MARK: Text

    public static let label = pair(0xFFFFFF, 0x000000)
    /// Second lines, values, timestamps.
    public static let label2 = ColorToken(
        dark: RGBA(0xEBEBF5, alpha: 0.6), light: RGBA(0x3C3C43, alpha: 0.6),
        darkHighContrast: RGBA(0xEBEBF5, alpha: 0.7), lightHighContrast: RGBA(0x3C3C43, alpha: 0.75)
    )
    /// Placeholders, chevrons, disabled text. Not for text a person must read.
    public static let label3 = ColorToken(
        dark: RGBA(0xEBEBF5, alpha: 0.3), light: RGBA(0x3C3C43, alpha: 0.3),
        darkHighContrast: RGBA(0xEBEBF5, alpha: 0.42), lightHighContrast: RGBA(0x3C3C43, alpha: 0.45)
    )
    /// Small print that must still read on white (the welcome's legal line).
    public static let legal = ColorToken(
        dark: RGBA(0xEBEBF5, alpha: 0.6), light: RGBA(0x3C3C43, alpha: 0.78),
        darkHighContrast: RGBA(0xEBEBF5, alpha: 0.7), lightHighContrast: RGBA(0x3C3C43, alpha: 0.85)
    )

    // MARK: Accent

    /// Primary controls: capsule fills, the send circle, the selected tab. Neutral by design.
    public static let accent = label
    /// Text and glyphs on an `accent` fill.
    public static let onAccent = pair(0x000000, 0xFFFFFF)

    // MARK: Status

    /// Online, connected, switches.
    public static let success = pair(0x30D158, 0x34C759)
    /// Destructive fills and glyphs, error marks.
    public static let danger = pair(0xFF453A, 0xFF3B30)
    /// Destructive text (Sign Out): the light value reads on white, where `danger` is 3.6:1.
    public static let dangerText = pair(0xFF453A, 0xD70015)
    /// Permission prompts, a working agent's caution.
    public static let warning = pair(0xFFD60A, 0xFFCC00)
    /// An agent is waiting on the person.
    public static let needsYou = pair(0xFF9F0A, 0xC93400)
    /// An offline Mac's dot.
    public static let offline = pair(0x48484A, 0xC7C7CC)

    // MARK: Overlays

    /// Dims content under a drawer or a modal layer.
    public static let scrim = ColorToken(dark: RGBA(0x000000, alpha: 0.4), light: RGBA(0x000000, alpha: 0.2))
    /// A hairline around a floating card.
    public static let cardStroke = wash(dark: 0.10, light: 0.08)
    /// The moving band of a skeleton's shimmer.
    public static let shimmerBand = wash(dark: 0.06, light: 0.04)

    // MARK: Teams

    /// A team's color: Apple's system colors as dark and light pairs. A team stores the dark hex;
    /// an unknown hex draws itself in both appearances.
    public static func team(hex: String) -> ColorToken {
        let key = hex.uppercased()
        if let known = teamPairs.first(where: { $0.stored == key }) { return known.token }
        guard let value = RGBA(hex: hex) else { return fillSelected }
        return ColorToken(value)
    }

    /// The team colors a person can choose from, in display order.
    public static let teamChoices: [(name: String, stored: String, token: ColorToken)] = teamPairs

    private static let teamPairs: [(name: String, stored: String, token: ColorToken)] = {
        let source: [(String, UInt32, UInt32)] = [
            ("Red", 0xFF453A, 0xFF3B30), ("Orange", 0xFF9F0A, 0xFF9500), ("Yellow", 0xFFD60A, 0xFFCC00),
            ("Green", 0x30D158, 0x34C759), ("Mint", 0x63E6E2, 0x00C7BE), ("Teal", 0x40CBE0, 0x30B0C7),
            ("Cyan", 0x64D2FF, 0x32ADE6), ("Blue", 0x0A84FF, 0x007AFF), ("Indigo", 0x5E5CE6, 0x5856D6),
            ("Purple", 0xBF5AF2, 0xAF52DE), ("Pink", 0xFF375F, 0xFF2D55), ("Brown", 0xAC8E68, 0xA2845E),
            ("Gray", 0x8E8E93, 0x8E8E93),
        ]
        return source.map { entry in
            (name: entry.0, stored: String(format: "#%06X", entry.1), token: pair(entry.1, entry.2))
        }
    }()

    // MARK: Building

    private static func pair(_ dark: UInt32, _ light: UInt32) -> ColorToken {
        ColorToken(dark: RGBA(dark), light: RGBA(light))
    }

    /// White over dark grounds, black over light ones, at the given strengths.
    private static func wash(dark: Double, light: Double) -> ColorToken {
        ColorToken(dark: RGBA(0xFFFFFF, alpha: dark), light: RGBA(0x000000, alpha: light))
    }
}

extension Palette {
    /// Every token with its name, for the catalog and the contrast tests.
    public static let all: [(name: String, token: ColorToken)] = [
        ("bg", bg), ("bgGrouped", bgGrouped), ("surface", surface), ("surfaceRaised", surfaceRaised),
        ("sheet", sheet), ("bubble", bubble), ("codeBg", codeBg),
        ("fill", fill), ("fillSelected", fillSelected), ("fillPressed", fillPressed), ("separator", separator),
        ("label", label), ("label2", label2), ("label3", label3), ("legal", legal),
        ("accent", accent), ("onAccent", onAccent),
        ("success", success), ("danger", danger), ("dangerText", dangerText), ("warning", warning),
        ("needsYou", needsYou), ("offline", offline),
        ("scrim", scrim), ("cardStroke", cardStroke), ("shimmerBand", shimmerBand),
    ]
}
