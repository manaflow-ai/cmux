import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarIconViewCacheTests {
    @Test func cachesLayoutAndUpdateLayerAcrossSteadyPassesAndThemeSwitches() {
        let view = SidebarIconView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var layoutPasses = 0
        var layerUpdates = 0
        view.onLayoutPass = { layoutPasses += 1 }
        view.onUpdateLayer = { layerUpdates += 1 }

        view.configure(icon: .symbol("terminal", tint: nil))
        view.layout()
        #expect(layoutPasses == 1)

        // Repeat layout at identical bounds, icon, and density skips frame/layer work.
        view.layout()
        #expect(layoutPasses == 1)

        // updateLayer caches resolved theme colors across repeat passes.
        view.updateLayer()
        #expect(layerUpdates == 1)
        view.updateLayer()
        #expect(layerUpdates == 1)

        // Theme switch invalidates LayerKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.updateLayer()
        #expect(layerUpdates == 2)
        view.updateLayer()
        #expect(layerUpdates == 2)

        // Density switch invalidates LayoutKey cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.layout()
        }
        #expect(layoutPasses > afterCompact)
    }
}
