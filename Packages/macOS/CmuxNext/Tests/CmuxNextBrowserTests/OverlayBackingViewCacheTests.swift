import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct OverlayBackingViewCacheTests {
    @Test func cachesVeilFillAndInvalidatesOnThemeChange() {
        let backing = OverlayBackingView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        var layerUpdates = 0
        backing.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(backing)

        backing.updateLayer()
        #expect(layerUpdates == 1)
        backing.updateLayer()
        #expect(layerUpdates == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        backing.updateLayer()
        #expect(layerUpdates == 2)
        backing.updateLayer()
        #expect(layerUpdates == 2)
    }
}
