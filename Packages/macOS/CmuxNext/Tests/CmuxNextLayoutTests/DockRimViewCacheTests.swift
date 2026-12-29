import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct DockRimViewCacheTests {
    @Test func cachesResolvedPaneBorderThemeAndInvalidatesOnScopeChange() {
        let rim = DockRimView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var themeApplies = 0
        rim.onApplyTheme = { themeApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(rim)

        rim.applyTheme()
        let afterLight = themeApplies
        #expect(afterLight >= 1)
        rim.applyTheme()
        #expect(themeApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        rim.applyTheme()
        #expect(themeApplies > afterLight)
    }
}
