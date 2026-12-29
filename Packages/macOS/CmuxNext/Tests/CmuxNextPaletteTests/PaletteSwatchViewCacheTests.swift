import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteSwatchViewCacheTests {
    @Test func reusesStripeLayersAndCachesLayoutAndBorderTheme() {
        let swatch = PaletteSwatchView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        var rebuilds = 0
        var borderApplies = 0
        var layoutPasses = 0
        swatch.onRebuildStripes = { rebuilds += 1 }
        swatch.onApplyBorder = { borderApplies += 1 }
        swatch.onLayoutPass = { layoutPasses += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(swatch)

        let three = [ThemeRGB(hex: 0x111111), ThemeRGB(hex: 0x222222), ThemeRGB(hex: 0x333333)]
        swatch.colors = three
        #expect(rebuilds == 1)
        #expect(swatch.stripeLayerCount == 3)

        swatch.layout()
        let afterFirstLayout = layoutPasses
        let afterLightBorder = borderApplies
        swatch.layout()
        #expect(layoutPasses == afterFirstLayout)
        #expect(borderApplies == afterLightBorder)

        swatch.colors = [ThemeRGB(hex: 0xAA0000), ThemeRGB(hex: 0x00AA00)]
        #expect(rebuilds == 2)
        #expect(swatch.stripeLayerCount == 3)
        swatch.layout()
        #expect(layoutPasses > afterFirstLayout)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        swatch.viewDidChangeEffectiveAppearance()
        #expect(borderApplies > afterLightBorder)
    }
}
