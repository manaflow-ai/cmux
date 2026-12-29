import AppKit
import CmuxNextDesign
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalCopyModeBadgeCacheTests {
    @Test func cachesResolvedThemeColorsAndInvalidatesOnAppearanceChange() {
        let badge = TerminalCopyModeBadge()
        var themeApplies = 0
        badge.onApplyThemeColors = { themeApplies += 1 }
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.viewDidChangeEffectiveAppearance()
        let afterLight = themeApplies
        badge.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.viewDidChangeEffectiveAppearance()
        #expect(themeApplies > afterLight)
    }
}
