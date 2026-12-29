import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct CardSurfaceViewCacheTests {
    @Test func cachesLayerStateAndInvalidatesOnThemeTintTransparencyAndRadiusChanges() {
        var reduced = false
        let reduceTransparency = ReduceTransparency(system: { reduced }, changes: NotificationCenter())
        let card = CardSurfaceView(cornerRadius: 10, reduceTransparency: reduceTransparency)
        card.frame = NSRect(x: 0, y: 0, width: 220, height: 110)
        var layerApplies = 0
        card.onApplyLayer = { layerApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(card)

        // First updateLayer applies; repeat hits cache.
        card.updateLayer()
        #expect(layerApplies == 1)
        card.updateLayer()
        #expect(layerApplies == 1)

        // Toggling takesThemeTint invalidates cache.
        card.takesThemeTint = !card.takesThemeTint
        card.updateLayer()
        #expect(layerApplies == 2)
        card.updateLayer()
        #expect(layerApplies == 2)

        // Changing cornerRadius invalidates cache and updates rim/edge radius.
        card.cornerRadius = 14
        card.updateLayer()
        #expect(layerApplies == 3)
        #expect(card.rimView?.cornerRadius == 14)

        // Switching theme scope light -> dark invalidates cache and drops light-mode edgeView.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.updateLayer()
        #expect(layerApplies == 4)
        #expect(card.edgeView == nil)
        card.updateLayer()
        #expect(layerApplies == 4)

        // Enabling Reduce Transparency invalidates cache and removes rimView.
        reduced = true
        card.updateLayer()
        #expect(layerApplies == 5)
        #expect(card.rimView == nil)
        card.updateLayer()
        #expect(layerApplies == 5)
    }
}
