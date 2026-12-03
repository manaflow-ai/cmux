import SwiftUI

/// The semantic palette.
///
/// Chrome is neutral: true black in dark, white in light, and the accent is the foreground color
/// (white in dark, black in light). There is no blue in chrome. The only saturated hues are status
/// (system green, red, yellow, orange), a team's own color, which is the person's content, and the
/// colors of code (diffs and syntax), which are content too.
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
    /// A card on `bg` (permission, question, plan): `surface` in dark, a light gray in light.
    public static let card = pair(0x1C1C1E, 0xF2F2F7)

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

    // MARK: Avatars

    /// A monogram avatar's gradient (a Chief, a contact): a muted slate, lighter at the top.
    /// Its initials are always white.
    public static let monogramTop = ColorToken(
        dark: RGBA(red: 0.33, green: 0.32, blue: 0.45), light: RGBA(red: 0.66, green: 0.68, blue: 0.75)
    )
    public static let monogramBottom = ColorToken(
        dark: RGBA(red: 0.19, green: 0.18, blue: 0.27), light: RGBA(red: 0.53, green: 0.55, blue: 0.62)
    )
    /// An initials avatar that sits on `bgGrouped` with no row behind it (Account's header).
    public static let avatarOnGrouped = pair(0x2C2C2E, 0xFFFFFF)

    // MARK: Diffs

    public static let diffAddText = pair(0x3FB950, 0x1A7F37)
    public static let diffDelText = pair(0xF85149, 0xCF222E)
    public static let diffAddRow = ColorToken(dark: RGBA(0x2EA043, alpha: 0.15), light: RGBA(0xDAFBE1))
    public static let diffDelRow = ColorToken(dark: RGBA(0xF85149, alpha: 0.15), light: RGBA(0xFFEBE9))
    public static let diffAddGutter = ColorToken(dark: RGBA(0x2EA043, alpha: 0.30), light: RGBA(0xCCFFD8))
    public static let diffDelGutter = ColorToken(dark: RGBA(0xF85149, alpha: 0.30), light: RGBA(0xFFD7D5))
    public static let diffAddWord = ColorToken(dark: RGBA(0x2EA043, alpha: 0.40), light: RGBA(0xACEEBB))
    public static let diffDelWord = ColorToken(dark: RGBA(0xF85149, alpha: 0.40), light: RGBA(0xFFCECB))
    public static let diffHunk = ColorToken(dark: RGBA(0xFFFFFF, alpha: 0.04), light: RGBA(0xDDF4FF, alpha: 0.5))

    // MARK: Syntax

    /// Code colors: Apple's system colors pushed toward readable on `codeBg`.
    public static let syntaxKeyword = pair(0xFF7AB2, 0xAD3DA4)
    public static let syntaxString = pair(0xFC6A5D, 0xD12F1B)
    public static let syntaxNumber = pair(0xD9C97C, 0x272AD8)
    public static let syntaxType = pair(0x5DD8FF, 0x0B4F79)
    public static let syntaxFunction = pair(0x67B7A4, 0x326D74)
    public static let syntaxComment = pair(0x7F8C98, 0x707F8C)

    // MARK: Overlays

    /// Dims content under a drawer or a modal layer.
    public static let scrim = ColorToken(dark: RGBA(0x000000, alpha: 0.4), light: RGBA(0x000000, alpha: 0.2))
    /// A hairline around a floating card.
    public static let cardStroke = wash(dark: 0.10, light: 0.08)
    /// The moving band of a skeleton's shimmer.
    public static let shimmerBand = wash(dark: 0.06, light: 0.04)

    // MARK: Teams

    /// A team's color: Apple's system colors as dark and light pairs. A team stores the dark hex;
    /// an unknown hex draws itself in both appearances, and text that is not a color draws mid gray.
    public static func team(hex: String) -> ColorToken {
        if let known = teamPairs.first(where: { $0.stored.caseInsensitiveCompare(hex) == .orderedSame }) {
            return known.token
        }
        return ColorToken(RGBA(hex: hex) ?? .unreadable)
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
    /// Every token with its name, grouped as the catalog shows them.
    public static let groups: [(title: String, tokens: [(name: String, token: ColorToken)])] = [
        ("Grounds", [
            ("bg", bg), ("bgGrouped", bgGrouped), ("surface", surface), ("surfaceRaised", surfaceRaised),
            ("sheet", sheet), ("bubble", bubble), ("codeBg", codeBg), ("card", card),
        ]),
        ("Fills", [
            ("fill", fill), ("fillSelected", fillSelected), ("fillPressed", fillPressed), ("separator", separator),
        ]),
        ("Text", [("label", label), ("label2", label2), ("label3", label3), ("legal", legal)]),
        ("Accent", [("accent", accent), ("onAccent", onAccent)]),
        ("Status", [
            ("success", success), ("danger", danger), ("dangerText", dangerText), ("warning", warning),
            ("needsYou", needsYou), ("offline", offline),
        ]),
        ("Avatars", [
            ("monogramTop", monogramTop), ("monogramBottom", monogramBottom), ("avatarOnGrouped", avatarOnGrouped),
        ]),
        ("Diffs", [
            ("diffAddText", diffAddText), ("diffDelText", diffDelText), ("diffAddRow", diffAddRow),
            ("diffDelRow", diffDelRow), ("diffAddGutter", diffAddGutter), ("diffDelGutter", diffDelGutter),
            ("diffAddWord", diffAddWord), ("diffDelWord", diffDelWord), ("diffHunk", diffHunk),
        ]),
        ("Syntax", [
            ("syntaxKeyword", syntaxKeyword), ("syntaxString", syntaxString), ("syntaxNumber", syntaxNumber),
            ("syntaxType", syntaxType), ("syntaxFunction", syntaxFunction), ("syntaxComment", syntaxComment),
        ]),
        ("Overlays", [("scrim", scrim), ("cardStroke", cardStroke), ("shimmerBand", shimmerBand)]),
    ]

    /// Every token with its name, for the catalog and the contrast tests.
    public static let all: [(name: String, token: ColorToken)] = groups.flatMap(\.tokens)
}
