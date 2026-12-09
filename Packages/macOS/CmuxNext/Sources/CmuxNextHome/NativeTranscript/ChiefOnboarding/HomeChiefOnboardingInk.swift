import AppKit

/// Meet Chief's colours, measured from the onboarding lab's iMessage theme (outputs/2026-12-07-chief-onboarding,
/// `HomePalette.iMessageStyled` with Apple's system greys), in a dark and a light set. The chat's page stays the
/// theme's own (Lucas 2026-12-08: the whole background must not change); the bubbles and the primary pill keep the
/// chat's own palette.
struct HomeChiefOnboardingInk { // theme-fixed: the lab's measured iMessage page, scoped to Meet Chief
    var page, card, raised, separator, separatorStrong, inset, insetStrong, hover, selection, ring, track, field, fieldBorder: NSColor
    var text, secondary, tertiary, switchOff, switchOn, monogramTop, monogramBottom: NSColor
    /// The Free tag's fill and text (`--cmux-free-bg`, `--cmux-free-text`), and the radio's blue (`--cmux-blue`).
    var freeFill, freeText, blue: NSColor
    /// The Particle-1 notice's fill, border, icon and text (`--cmux-warn-*`).
    var warnFill, warnBorder, warnIcon, warnText: NSColor
    /// The dark set.
    var isDark: Bool

    private static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, // colour-allow: the Meet Chief lab's measured Messages palette
                alpha: alpha)
    }

    private static func white(_ alpha: CGFloat) -> NSColor { NSColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha) } // colour-allow: the Meet Chief lab's measured Messages palette
    private static func black(_ alpha: CGFloat) -> NSColor { NSColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha) } // colour-allow: the Meet Chief lab's measured Messages palette

    /// The lab's `[data-theme="dark"]` values.
    static let dark = HomeChiefOnboardingInk(
        page: rgb(0x1E1E1E), card: rgb(0x2B2B2E), raised: rgb(0x343438), separator: white(0.085), separatorStrong: white(0.14),
        inset: white(0.04), insetStrong: white(0.075), hover: white(0.06), selection: white(0.10), ring: white(0.30),
        track: black(0.32), field: black(0.28), fieldBorder: white(0.13),
        text: rgb(0xF5F5F7), secondary: rgb(0xA1A1A6), tertiary: rgb(0x75757B), switchOff: white(0.17), switchOn: rgb(0x34C759),
        monogramTop: rgb(0x8D909B), monogramBottom: rgb(0x686B75),
        freeFill: NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 0.15), freeText: rgb(0x56DF78), blue: rgb(0x0A84FF), // colour-allow: the Meet Chief lab's measured Messages palette
        warnFill: NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 0.09), // colour-allow: the Meet Chief lab's measured Messages palette
        warnBorder: NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 0.24), warnIcon: rgb(0xFFB340), warnText: rgb(0xD1D1D6), // colour-allow: the Meet Chief lab's measured Messages palette
        isDark: true)

    /// The lab's `[data-theme="light"]` values.
    static let light = HomeChiefOnboardingInk(
        page: rgb(0xFFFFFF), card: rgb(0xF2F2F5), raised: rgb(0xFFFFFF), separator: black(0.08), separatorStrong: black(0.14),
        inset: black(0.03), insetStrong: black(0.06), hover: black(0.04), selection: black(0.065), ring: black(0.25),
        track: black(0.07), field: rgb(0xFFFFFF), fieldBorder: black(0.15),
        text: rgb(0x141416), secondary: rgb(0x5C5C62), tertiary: rgb(0x86868B), switchOff: black(0.16), switchOn: rgb(0x34C759),
        monogramTop: rgb(0xA9ADB9), monogramBottom: rgb(0x868A97),
        freeFill: NSColor(srgbRed: 36 / 255, green: 138 / 255, blue: 61 / 255, alpha: 0.11), freeText: rgb(0x1B7A34), blue: rgb(0x007AFF), // colour-allow: the Meet Chief lab's measured Messages palette
        warnFill: NSColor(srgbRed: 1, green: 149 / 255, blue: 0, alpha: 0.09), // colour-allow: the Meet Chief lab's measured Messages palette
        warnBorder: NSColor(srgbRed: 204 / 255, green: 112 / 255, blue: 0, alpha: 0.24), warnIcon: rgb(0xC46B00), warnText: rgb(0x45454B), // colour-allow: the Meet Chief lab's measured Messages palette
        isDark: false)

    /// The set for a chat whose received bubble is `bubble` (a dark bubble: the dark set).
    static func matching(_ bubble: NSColor) -> HomeChiefOnboardingInk {
        guard let c = bubble.usingColorSpace(.sRGB) else { return dark }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent < 0.5 ? dark : light
    }
}
