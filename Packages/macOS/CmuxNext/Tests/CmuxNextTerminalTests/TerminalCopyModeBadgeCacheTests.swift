import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalCopyModeBadgeCacheTests {
    @Test func cachesResolvedThemeColorsAndInvalidatesOnAppearanceChange() {
        let badge = TerminalCopyModeBadge()
        var themeApplies = 0
        badge.onApplyThemeColors = { themeApplies += 1 }
        badge.appearance = NSAppearance(named: .aqua)

        badge.viewDidChangeEffectiveAppearance()
        let afterAqua = themeApplies
        badge.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterAqua)

        badge.appearance = NSAppearance(named: .darkAqua)
        badge.viewDidChangeEffectiveAppearance()
        #expect(themeApplies > afterAqua)
    }
}
