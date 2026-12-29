import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassMenuVeilViewCacheTests {
    @Test func cachesVeilBackgroundAcrossUpdateLayerPassesAndInvalidatesOnThemeChange() {
        _ = NSApplication.shared
        let veil = GlassMenuVeilView(frame: NSRect(x: 0, y: 0, width: 180, height: 120))
        var applies = 0
        veil.onApplyLayer = { applies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(veil)

        veil.updateLayer()
        #expect(applies == 1)
        veil.updateLayer()
        #expect(applies == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        veil.updateLayer()
        #expect(applies == 2)
        veil.updateLayer()
        #expect(applies == 2)

        // Clearing layer background externally forces reapply.
        veil.layer?.backgroundColor = nil
        veil.updateLayer()
        #expect(applies == 3)
    }
}
