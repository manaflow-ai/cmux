import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct CmuxToastCountdownRingCacheTests {
    @Test func cachesArcPathLayoutAndResolvedThemeColors() {
        let ring = CmuxToastCountdownRing(duration: .seconds(4))
        var layoutRebuilds = 0
        var colorApplies = 0
        ring.onLayoutRebuild = { layoutRebuilds += 1 }
        ring.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(ring)

        ring.layout()
        #expect(layoutRebuilds == 1)
        let afterLight = colorApplies
        #expect(afterLight >= 1)

        ring.layout()
        #expect(layoutRebuilds == 1)
        #expect(colorApplies == afterLight)

        ring.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
        ring.layout()
        #expect(layoutRebuilds == 2)
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        ring.viewDidChangeEffectiveAppearance()
        #expect(colorApplies > afterLight)
    }
}
