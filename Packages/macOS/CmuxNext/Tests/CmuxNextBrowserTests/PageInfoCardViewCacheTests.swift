import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct PageInfoCardViewCacheTests {
    @Test func cachesGlassThemeApplyAndInvalidatesOnThemeChange() {
        let card = PageInfoCardView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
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

        card.glass.materialOverride = .opaque
        card.applyColors()
        let afterOpaque = colorApplies
        #expect(afterOpaque >= afterLight + 1)
        card.applyColors()
        #expect(colorApplies == afterOpaque)

        card.glass.materialOverride = .vibrancy
        card.applyColors()
        #expect(colorApplies == afterOpaque + 1)
        card.applyColors()
        #expect(colorApplies == afterOpaque + 1)
    }
}
