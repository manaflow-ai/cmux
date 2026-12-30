import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct LaunchMarkViewCacheTests {
    @Test func cachesChevronPathLayoutAndResolvedThemeLayerColors() {
        let mark = LaunchMarkView(frame: NSRect(x: 0, y: 0, width: 44, height: 36))
        var layoutRebuilds = 0
        var layerUpdates = 0
        mark.onLayoutRebuild = { layoutRebuilds += 1 }
        mark.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(mark)

        mark.layout()
        #expect(layoutRebuilds == 1)
        mark.layout()
        #expect(layoutRebuilds == 1)

        mark.frame = NSRect(x: 0, y: 0, width: 52, height: 42)
        mark.layout()
        #expect(layoutRebuilds == 2)

        mark.updateLayer()
        let afterLight = layerUpdates
        #expect(afterLight >= 1)
        mark.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        mark.updateLayer()
        #expect(layerUpdates > afterLight)
    }
}
