import Testing
@testable import CmuxDesignSystem

/// The contrast floor of every text token on every ground it is drawn on, in both appearances
/// and with Increase Contrast.
@Suite struct PaletteTests {
    static let grounds: [(String, ColorToken)] = [
        ("bg", Palette.bg), ("bgGrouped", Palette.bgGrouped), ("surface", Palette.surface),
    ]

    @Test(arguments: [true, false], [true, false])
    func bodyTextReadsOnEveryGround(dark: Bool, highContrast: Bool) {
        for (name, ground) in Self.grounds {
            let base = ground.value(dark: dark, highContrast: highContrast)
            let label = Palette.label.value(dark: dark, highContrast: highContrast).contrast(on: base)
            let label2 = Palette.label2.value(dark: dark, highContrast: highContrast).contrast(on: base)
            #expect(label >= 7, "label on \(name) dark=\(dark): \(label)")
            // Second lines are 15 pt regular: WCAG AA for normal text is 4.5; light label2 is the system's own 3.5.
            #expect(label2 >= (dark ? 4.5 : 3.4), "label2 on \(name) dark=\(dark): \(label2)")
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

    @Test func teamColorsRoundTripTheirStoredHex() {
        for choice in Palette.teamChoices {
            #expect(Palette.team(hex: choice.stored) == choice.token, "\(choice.name)")
            #expect(Palette.team(hex: choice.stored.lowercased()) == choice.token, "\(choice.name) lowercased")
        }
        #expect(Palette.team(hex: "#123456") == ColorToken(RGBA(0x123456)))
        #expect(Palette.team(hex: "nope") == Palette.fillSelected)
    }

    @Test func everyTokenIsNamedOnce() {
        let names = Palette.all.map(\.name)
        #expect(Set(names).count == names.count)
    }
}
