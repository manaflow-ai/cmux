import SwiftUI
import Testing
@testable import CmuxDesignSystem

/// The palette's rules: the values the app has always drawn, the contrast floor of every text
/// token on every ground it is drawn on, and a neutral accent.
@Suite struct PaletteTests {
    static let grounds: [(String, ColorToken)] = [
        ("bg", Palette.bg), ("bgGrouped", Palette.bgGrouped), ("surface", Palette.surface),
    ]

    /// Every token's dark and light value, as the app draws them today. A change here is a
    /// change of the app's look: make it on purpose, with the catalog's screenshots beside it.
    static let values: [(name: String, dark: String, light: String)] = [
        ("bg", "#000000", "#FFFFFF"), ("bgGrouped", "#000000", "#F2F2F7"),
        ("surface", "#1C1C1E", "#FFFFFF"), ("surfaceRaised", "#2C2C2E", "#F2F2F7"),
        ("sheet", "#1C1C1E", "#FFFFFF"), ("bubble", "#2C2C2E", "#EDEDED"),
        ("codeBg", "#1C1C1E", "#F5F5F7"), ("card", "#1C1C1E", "#F2F2F7"),
        ("fill", "#FFFFFF 8%", "#000000 5%"), ("fillSelected", "#FFFFFF 16%", "#000000 9%"),
        ("fillPressed", "#FFFFFF 22%", "#000000 13%"), ("separator", "#38383A", "#C6C6C8"),
        ("label", "#FFFFFF", "#000000"), ("label2", "#EBEBF5 60%", "#3C3C43 60%"),
        ("label3", "#EBEBF5 30%", "#3C3C43 30%"), ("legal", "#EBEBF5 60%", "#3C3C43 78%"),
        ("accent", "#FFFFFF", "#000000"), ("onAccent", "#000000", "#FFFFFF"),
        ("success", "#30D158", "#34C759"), ("danger", "#FF453A", "#FF3B30"),
        ("dangerText", "#FF453A", "#D70015"), ("warning", "#FFD60A", "#FFCC00"),
        ("needsYou", "#FF9F0A", "#C93400"), ("offline", "#48484A", "#C7C7CC"),
        ("monogramTop", "#545273", "#A8ADBF"), ("monogramBottom", "#302E45", "#878C9E"),
        ("avatarOnGrouped", "#2C2C2E", "#FFFFFF"),
        ("diffAddText", "#3FB950", "#1A7F37"), ("diffDelText", "#F85149", "#CF222E"),
        ("diffAddRow", "#2EA043 15%", "#DAFBE1"), ("diffDelRow", "#F85149 15%", "#FFEBE9"),
        ("diffAddGutter", "#2EA043 30%", "#CCFFD8"), ("diffDelGutter", "#F85149 30%", "#FFD7D5"),
        ("diffAddWord", "#2EA043 40%", "#ACEEBB"), ("diffDelWord", "#F85149 40%", "#FFCECB"),
        ("diffHunk", "#FFFFFF 4%", "#DDF4FF 50%"),
        ("syntaxKeyword", "#FF7AB2", "#AD3DA4"), ("syntaxString", "#FC6A5D", "#D12F1B"),
        ("syntaxNumber", "#D9C97C", "#272AD8"), ("syntaxType", "#5DD8FF", "#0B4F79"),
        ("syntaxFunction", "#67B7A4", "#326D74"), ("syntaxComment", "#7F8C98", "#707F8C"),
        ("scrim", "#000000 40%", "#000000 20%"), ("cardStroke", "#FFFFFF 10%", "#000000 8%"),
        ("shimmerBand", "#FFFFFF 6%", "#000000 4%"),
    ]

    @Test func everyTokenHasTheValueTheAppDraws() {
        let tokens = Dictionary(uniqueKeysWithValues: Palette.all.map { ($0.name, $0.token) })
        #expect(Set(tokens.keys) == Set(Self.values.map(\.name)), "a token was added or removed without its values here")
        for expected in Self.values {
            guard let token = tokens[expected.name] else { continue }
            #expect(token.dark.hexString == expected.dark, "\(expected.name) dark")
            #expect(token.light.hexString == expected.light, "\(expected.name) light")
        }
    }

    @Test func everyTokenDiffersBetweenLightAndDark() {
        for (name, token) in Palette.all {
            #expect(token.dark != token.light, "\(name) draws the same in both appearances")
        }
    }

    /// Increase Contrast strengthens the three translucent text tokens and nothing else.
    @Test func increaseContrastStrengthensSecondaryText() {
        let strengthened = ["label2": (0.7, 0.75), "label3": (0.42, 0.45), "legal": (0.7, 0.85)]
        for (name, token) in Palette.all {
            if let (dark, light) = strengthened[name] {
                #expect(token.darkHighContrast?.alpha == dark, "\(name) dark")
                #expect(token.lightHighContrast?.alpha == light, "\(name) light")
                for isDark in [true, false] {
                    let ground = Palette.bg.value(dark: isDark, highContrast: true)
                    let plain = token.value(dark: isDark, highContrast: false).contrast(on: ground)
                    let high = token.value(dark: isDark, highContrast: true).contrast(on: ground)
                    #expect(high > plain, "\(name) dark=\(isDark)")
                }
            } else {
                #expect(token.darkHighContrast == nil && token.lightHighContrast == nil, "\(name)")
            }
        }
    }

    /// `label` is AAA everywhere. `label2` (second lines, 15 pt regular) is AA in dark; in light
    /// it is the system's own secondary label, which is under AA: 3.5:1 on white and 3.3:1 on
    /// the grouped gray. Those are the app's values, held here so they cannot slip further.
    @Test(arguments: [true, false])
    func bodyTextReadsOnEveryGround(dark: Bool) {
        let label2Floors: [String: Double] = dark
            ? ["bg": 4.5, "bgGrouped": 4.5, "surface": 4.5]
            : ["bg": 3.4, "bgGrouped": 3.2, "surface": 3.4]
        for (name, ground) in Self.grounds {
            let base = ground.value(dark: dark, highContrast: false)
            let label = Palette.label.value(dark: dark, highContrast: false).contrast(on: base)
            let label2 = Palette.label2.value(dark: dark, highContrast: false).contrast(on: base)
            #expect(label >= 7, "label on \(name) dark=\(dark): \(label)")
            #expect(label2 >= label2Floors[name, default: 4.5], "label2 on \(name) dark=\(dark): \(label2)")
        }
    }

    /// With Increase Contrast, second lines reach AA on every ground in both appearances.
    @Test(arguments: [true, false])
    func increaseContrastBringsSecondLinesToAA(dark: Bool) {
        for (name, ground) in Self.grounds {
            let base = ground.value(dark: dark, highContrast: true)
            let label2 = Palette.label2.value(dark: dark, highContrast: true).contrast(on: base)
            #expect(label2 >= 4.5, "label2 on \(name) dark=\(dark): \(label2)")
        }
    }

    /// The accent is the foreground color: no hue, in either appearance.
    @Test(arguments: [true, false])
    func accentIsNeutral(dark: Bool) {
        #expect(Palette.accent == Palette.label)
        for token in [Palette.accent, Palette.onAccent] {
            let value = token.value(dark: dark, highContrast: false)
            #expect(value.red == value.green && value.green == value.blue && value.alpha == 1)
        }
    }

    @Test(arguments: [true, false])
    func accentAndItsTextAreOpposites(dark: Bool) {
        let accent = Palette.accent.value(dark: dark, highContrast: false)
        let on = Palette.onAccent.value(dark: dark, highContrast: false)
        #expect(on.contrast(on: accent) >= 15)
    }

    @Test(arguments: [true, false])
    func legalLineReadsOnTheWelcomeGround(dark: Bool) {
        let ground = Palette.bg.value(dark: dark, highContrast: false)
        #expect(Palette.legal.value(dark: dark, highContrast: false).contrast(on: ground) >= 4.5)
    }

    @Test(arguments: [true, false])
    func destructiveTextReads(dark: Bool) {
        for (name, ground) in Self.grounds {
            let base = ground.value(dark: dark, highContrast: false)
            let ratio = Palette.dangerText.value(dark: dark, highContrast: false).contrast(on: base)
            #expect(ratio >= 4.5, "dangerText on \(name) dark=\(dark): \(ratio)")
        }
    }

    /// A mark with no text beside it must read on its own: at least 3:1 on the list's ground.
    @Test(arguments: [true, false])
    func needsYouMarkReadsOnItsOwn(dark: Bool) {
        let ground = Palette.bg.value(dark: dark, highContrast: false)
        #expect(Palette.needsYou.value(dark: dark, highContrast: false).contrast(on: ground) >= 3)
    }

    /// The code colors are text: each reads on the code card.
    @Test(arguments: [true, false])
    func codeColorsReadOnTheCodeCard(dark: Bool) {
        let ground = Palette.codeBg.value(dark: dark, highContrast: false)
        let text: [(String, ColorToken)] = [
            ("syntaxKeyword", Palette.syntaxKeyword), ("syntaxString", Palette.syntaxString),
            ("syntaxNumber", Palette.syntaxNumber), ("syntaxType", Palette.syntaxType),
            ("syntaxFunction", Palette.syntaxFunction), ("syntaxComment", Palette.syntaxComment),
            ("diffAddText", Palette.diffAddText), ("diffDelText", Palette.diffDelText),
        ]
        for (name, token) in text {
            let ratio = token.value(dark: dark, highContrast: false).contrast(on: ground)
            #expect(ratio >= 3, "\(name) dark=\(dark): \(ratio)")
        }
    }

    @Test func teamColorsRoundTripTheirStoredHex() {
        #expect(Palette.teamChoices.count == 13)
        for choice in Palette.teamChoices {
            #expect(Palette.team(hex: choice.stored) == choice.token, "\(choice.name)")
            #expect(Palette.team(hex: choice.stored.lowercased()) == choice.token, "\(choice.name) lowercased")
            #expect(choice.token.dark.hexString == choice.stored, "\(choice.name) is stored as its dark value")
        }
        // An unknown color draws itself in both appearances; text that is no color draws mid gray.
        #expect(Palette.team(hex: "#123456") == ColorToken(RGBA(0x123456)))
        #expect(Palette.team(hex: "nope") == ColorToken(.unreadable))
    }

    /// The Chiefs list keeps its own names for the monogram: they are the same colors.
    @Test func monogramIsOneGradient() {
        #expect(ChiefsPalette.monogramTop == Palette.monogramTop)
        #expect(ChiefsPalette.monogramBottom == Palette.monogramBottom)
    }

    @Test func everyTokenIsNamedOnce() {
        let names = Palette.all.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(Palette.groups.map(\.title).count == Set(Palette.groups.map(\.title)).count)
    }

    @Test func hexReadsAndWrites() {
        #expect(RGBA(hex: "#30D158") == RGBA(0x30D158))
        #expect(RGBA(hex: "30d158") == RGBA(0x30D158))
        #expect(RGBA(hex: "#zzzzzz") == nil)
        #expect(RGBA(hex: "+12345") == nil)
        #expect(RGBA(hex: "#FFF") == nil)
        #expect(RGBA(0xEBEBF5, alpha: 0.6).hexString == "#EBEBF5 60%")
        #expect(RGBA(0x000000).hexString == "#000000")
    }

    @Test func tokenPicksTheValueOfItsAppearance() {
        let token = Palette.label2
        #expect(token.value(dark: true, highContrast: false) == token.dark)
        #expect(token.value(dark: false, highContrast: false) == token.light)
        #expect(token.value(dark: true, highContrast: true) == token.darkHighContrast)
        #expect(token.value(dark: false, highContrast: true) == token.lightHighContrast)
        // A token with no Increase Contrast value keeps its own.
        #expect(Palette.bg.value(dark: true, highContrast: true) == Palette.bg.dark)
    }
}
