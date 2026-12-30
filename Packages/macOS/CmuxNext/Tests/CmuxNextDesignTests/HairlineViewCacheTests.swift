import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct HairlineViewCacheTests {
    @Test func cachesSeparatorColorAcrossUpdateLayerPassesAndInvalidatesOnThemeChange() {
        _ = NSApplication.shared
        let hairline = HairlineView(frame: NSRect(x: 0, y: 0, width: 120, height: 1))
        var applies = 0
        hairline.onApplyLayer = { applies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(hairline)

        hairline.updateLayer()
        #expect(applies == 1)
        hairline.updateLayer()
        #expect(applies == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        hairline.updateLayer()
        #expect(applies == 2)
        hairline.updateLayer()
        #expect(applies == 2)

        // External layer clear forces reapply once.
        hairline.layer?.backgroundColor = nil
        hairline.updateLayer()
        #expect(applies == 3)
    }
}
