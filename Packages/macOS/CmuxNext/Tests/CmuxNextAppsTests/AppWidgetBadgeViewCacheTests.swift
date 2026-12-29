import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppWidgetBadgeViewCacheTests {
    @Test func cachesLayerLayoutAndResolvedThemeColorsAcrossStateAndAppearanceChanges() {
        let badge = AppWidgetBadgeView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        var layoutWrites = 0
        var layerUpdates = 0
        badge.onLayoutLayers = { layoutWrites += 1 }
        badge.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        // Layout caches bounds until size changes.
        badge.layoutSubtreeIfNeeded()
        #expect(layoutWrites == 1)
        badge.needsLayout = true
        badge.layoutSubtreeIfNeeded()
        #expect(layoutWrites == 1)
        badge.frame = NSRect(x: 0, y: 0, width: 22, height: 22)
        badge.layoutSubtreeIfNeeded()
        #expect(layoutWrites == 2)

        // updateLayer hits cache for unchanged theme & pressed state; invalidates on press and theme change.
        badge.updateLayer()
        #expect(layerUpdates == 1)
        badge.updateLayer()
        #expect(layerUpdates == 1)

        badge.isPressed = true
        badge.updateLayer()
        #expect(layerUpdates == 2)
        badge.updateLayer()
        #expect(layerUpdates == 2)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.updateLayer()
        #expect(layerUpdates == 3)
        badge.updateLayer()
        #expect(layerUpdates == 3)
    }
}
