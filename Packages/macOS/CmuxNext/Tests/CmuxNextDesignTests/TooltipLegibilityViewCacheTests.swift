import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct TooltipLegibilityViewCacheTests {
    @Test func cachesResolvedTooltipTintAndInvalidatesOnThemeChange() {
        let veil = TooltipLegibilityView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        var updates = 0
        veil.onUpdateLayer = { updates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(veil)

        veil.updateLayer()
        let afterLight = updates
        #expect(afterLight >= 1)
        veil.updateLayer()
        #expect(updates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        veil.updateLayer()
        #expect(updates > afterLight)
    }
}
