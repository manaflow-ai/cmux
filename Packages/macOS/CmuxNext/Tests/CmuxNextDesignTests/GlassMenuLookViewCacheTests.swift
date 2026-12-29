import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassMenuLookViewCacheTests {
    @Test func cachesUpdateAndLayerPaintAcrossAppearanceChanges() {
        let view = GlassMenuLookView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        var layerUpdates = 0
        view.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        let fill = ThemeRGB(hex: 0xF5F5F7)
        view.update(fill: fill, borderOpacity: 0.16, cornerRadius: 10)
        view.updateLayer()
        #expect(layerUpdates == 1)

        // Identical update still schedules updateLayer() so external theme/border/scale changes are never missed,
        // while AppliedLayerKey skips redundant layer writes.
        view.needsDisplay = false
        view.update(fill: fill, borderOpacity: 0.16, cornerRadius: 10)
        #expect(view.needsDisplay)
        view.updateLayer()
        #expect(layerUpdates == 1)

        // Switching theme scope light -> dark with identical update inputs invalidates border color cache.
        view.needsDisplay = false
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.update(fill: fill, borderOpacity: 0.16, cornerRadius: 10)
        #expect(view.needsDisplay)
        view.updateLayer()
        #expect(layerUpdates == 2)
        view.updateLayer()
        #expect(layerUpdates == 2)

        // Backing-property changes schedule updateLayer().
        view.needsDisplay = false
        view.viewDidChangeBackingProperties()
        #expect(view.needsDisplay)

        // Changing borderOpacity invalidates cache.
        view.update(fill: fill, borderOpacity: 0.25, cornerRadius: 10)
        view.updateLayer()
        #expect(layerUpdates == 3)
    }
}
