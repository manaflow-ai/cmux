import AppKit
import CmuxNextDesign
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct CEFDevToolsDividerCacheTests {
    @Test func cachesGlowPlacementAndResolvedThemeAcrossSteadyCalls() {
        let divider = CEFDevToolsDivider(frame: NSRect(x: 0, y: 0, width: 8, height: 280))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(divider)

        var placements = 0
        var themeApplies = 0
        divider.onPlaceGlow = { placements += 1 }
        divider.onApplyTheme = { themeApplies += 1 }

        divider.setFrameSize(NSSize(width: 8, height: 320))
        divider.setFrameSize(NSSize(width: 8, height: 320))
        #expect(placements == 1)

        divider.setFrameSize(NSSize(width: 8, height: 400))
        #expect(placements == 2)

        divider.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 1)
        divider.viewDidChangeEffectiveAppearance()
        divider.viewDidMoveToWindow()
        #expect(themeApplies == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        divider.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 2)
        divider.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == 2)
    }
}
