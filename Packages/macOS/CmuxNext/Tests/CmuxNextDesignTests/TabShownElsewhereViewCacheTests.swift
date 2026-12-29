import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct TabShownElsewhereViewCacheTests {
    @Test func cachesResolvedSecondaryInkAndInvalidatesOnThemeChange() {
        let view = TabShownElsewhereView(message: "Shown in another window", action: "Show here") {}
        var colorApplies = 0
        view.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.applyColors()
        let afterLight = colorApplies
        view.applyColors()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.applyColors()
        #expect(colorApplies == afterLight + 1)
        view.applyColors()
        #expect(colorApplies == afterLight + 1)
    }
}
