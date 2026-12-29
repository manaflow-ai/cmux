import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct PaneZoomIndicatorViewCacheTests {
    @Test func cachesLitGlyphTintAndGuardsLayoutFramesAcrossPlaceAndAppearanceChanges() {
        let model = TabStripModel(tabs: [TabItem(id: TabID("tab"), title: "Tab")])
        model.zoomsSelected = true
        let indicator = PaneZoomIndicatorView(model: model)
        var tintApplies = 0
        var frameLayouts = 0
        indicator.onApplyTint = { tintApplies += 1 }
        indicator.onLayoutFrames = { frameLayouts += 1 }

        let scope = ThemeScope(level: .room)
        var light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        light.accentColor = ThemeRGB(hex: 0x0969DA)
        var dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        dark.accentColor = ThemeRGB(hex: 0x58A6FF)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(indicator)

        let content = NSRect(x: 0, y: 0, width: 600, height: 400)
        _ = indicator.place(in: content, top: 28)
        indicator.layoutSubtreeIfNeeded()
        let afterFirstTint = tintApplies
        let afterFirstLayout = frameLayouts
        #expect(afterFirstTint == 1)
        #expect(afterFirstLayout == 1)

        // Repeated place and layout at the same bounds hit both frame and tint caches.
        _ = indicator.place(in: content, top: 28)
        indicator.needsLayout = true
        indicator.layoutSubtreeIfNeeded()
        #expect(tintApplies == afterFirstTint)
        #expect(frameLayouts == afterFirstLayout)

        // Theme + accent change invalidates tint cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        indicator.applyTint()
        #expect(tintApplies == afterFirstTint + 1)
        indicator.applyTint()
        #expect(tintApplies == afterFirstTint + 1)

        // TitlebarBandButton.applyInk() clobbering contentTintColor on unhide/appearance change
        // must NOT be masked by appliedTintKey; layout restores Palette.litGlyph.
        indicator.button.viewDidUnhide()
        indicator.needsLayout = true
        indicator.layoutSubtreeIfNeeded()
        #expect(tintApplies == afterFirstTint + 2)
        indicator.button.viewDidChangeEffectiveAppearance()
        indicator.viewDidChangeEffectiveAppearance()
        indicator.layoutSubtreeIfNeeded()
        #expect(tintApplies == afterFirstTint + 3)
        let expectedTint = indicator.performWithTheme { Palette.litGlyph.usingColorSpace(.extendedSRGB) }
        #expect(expectedTint != nil)
        #expect(indicator.button.contentTintColor?.usingColorSpace(.extendedSRGB) == expectedTint)
    }
}
