import AppKit
import CmuxNextDesign
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct OnboardingCardViewCacheTests {
    @Test func cachesResolvedCardFillAndBorderAndInvalidatesOnThemeChange() {
        let card = OnboardingCardView(cornerRadius: 12)
        var colorApplies = 0
        card.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(card)

        card.applyColors()
        let afterLight = colorApplies
        card.applyColors()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.applyColors()
        #expect(colorApplies == afterLight + 1)
        card.applyColors()
        #expect(colorApplies == afterLight + 1)
    }
}
