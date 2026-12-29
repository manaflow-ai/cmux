import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarStuckVeilViewCacheTests {
    @Test func cachesVeilLayoutAndResolvedThemeLayer() {
        let veil = SidebarStuckVeilView(frame: .zero)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(veil)

        var layoutPasses = 0
        var layerUpdates = 0
        veil.onLayoutPass = { layoutPasses += 1 }
        veil.onUpdateLayer = { layerUpdates += 1 }

        veil.place(under: NSRect(x: 0, y: 0, width: 220, height: 28), width: 220)
        veil.layout()
        veil.layout()
        #expect(layoutPasses == 1)

        // Width change invalidates LayoutKey once.
        veil.place(under: NSRect(x: 0, y: 0, width: 260, height: 28), width: 260)
        veil.layout()
        veil.layout()
        #expect(layoutPasses == 2)

        // updateLayer caches sidebar tone across steady passes and invalidates on theme switch.
        veil.updateLayer()
        veil.updateLayer()
        #expect(layerUpdates == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        veil.updateLayer()
        #expect(layerUpdates == 2)
        veil.updateLayer()
        #expect(layerUpdates == 2)
    }
}
