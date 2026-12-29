import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct HomeChiefFormGroupCacheTests {
    @Test func cachesResolvedThemeAndHairlineLayoutPasses() {
        let group = HomeChiefFormGroup()
        let rowA = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        let rowB = NSView(frame: NSRect(x: 0, y: 36, width: 180, height: 24))
        group.add(rowA)
        group.add(rowB)
        group.frame = NSRect(x: 0, y: 0, width: 200, height: 80)

        var themeApplies = 0
        var hairlinePlaces = 0
        group.onApplyTheme = { themeApplies += 1 }
        group.onPlaceHairlines = { hairlinePlaces += 1 }
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(group)

        group.viewDidChangeEffectiveAppearance()
        let afterLight = themeApplies
        group.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterLight)

        group.layout()
        let afterFirstLayout = hairlinePlaces
        group.layout()
        #expect(hairlinePlaces == afterFirstLayout)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        group.viewDidChangeEffectiveAppearance()
        #expect(themeApplies > afterLight)
        group.layout()
        #expect(hairlinePlaces > afterFirstLayout)
    }
}
