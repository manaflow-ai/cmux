import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSectionViewCacheTests {
    @Test func cachesCardLayoutAndLayerFillAcrossDensityAndThemeChanges() {
        let scene = AppSceneHostingView(model: AppSceneModel(), bundleDirectory: nil)
        let section = AppSectionView(scene: scene, look: .card)
        section.frame = NSRect(x: 0, y: 0, width: 240, height: 120)
        var frameLayouts = 0
        var layerUpdates = 0
        section.onLayoutFrames = { frameLayouts += 1 }
        section.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(section)

        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)
        DensityTokens.$scoped.withValue(tight) {
            section.layoutSubtreeIfNeeded()
            #expect(frameLayouts == 1)
            section.needsLayout = true
            section.layoutSubtreeIfNeeded()
            #expect(frameLayouts == 1)
        }
        DensityTokens.$scoped.withValue(wide) {
            section.needsLayout = true
            section.layoutSubtreeIfNeeded()
            #expect(frameLayouts == 2)
        }

        section.updateLayer()
        #expect(layerUpdates == 1)
        section.updateLayer()
        #expect(layerUpdates == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        section.updateLayer()
        #expect(layerUpdates == 2)
        section.updateLayer()
        #expect(layerUpdates == 2)
    }
}
