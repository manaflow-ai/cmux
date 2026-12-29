import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct CmuxDialogNeutralChromeThemeCacheTests {
    @Test func hairlineAndGroupBoxCacheThemeWritesAndInvalidateOnThemeChange() {
        _ = NSApplication.shared
        let hairline = CmuxDialogHairline(frame: NSRect(x: 0, y: 0, width: 120, height: 1))
        let groupBox = CmuxDialogGroupBox(frame: NSRect(x: 0, y: 0, width: 120, height: 60))
        var hairlineApplies = 0
        var groupBoxApplies = 0
        hairline.onApplyTheme = { hairlineApplies += 1 }
        groupBox.onApplyTheme = { groupBoxApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(hairline)
        scope.root(groupBox)

        // First appearance pass in light scope applies; repeated callbacks hit cache.
        hairline.viewDidChangeEffectiveAppearance()
        groupBox.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies == 1)
        #expect(groupBoxApplies == 1)

        hairline.viewDidMoveToWindow()
        hairline.viewDidChangeBackingProperties()
        groupBox.viewDidMoveToWindow()
        groupBox.viewDidChangeBackingProperties()
        #expect(hairlineApplies == 1)
        #expect(groupBoxApplies == 1)

        // Switching theme scope light -> dark invalidates both caches.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        hairline.viewDidChangeEffectiveAppearance()
        groupBox.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies == 2)
        #expect(groupBoxApplies == 2)

        hairline.viewDidChangeEffectiveAppearance()
        groupBox.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies == 2)
        #expect(groupBoxApplies == 2)
    }
}
