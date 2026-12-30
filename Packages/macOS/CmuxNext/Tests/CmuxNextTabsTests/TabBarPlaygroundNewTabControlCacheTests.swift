import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct TabBarPlaygroundNewTabControlCacheTests {
    @Test func cachesThemeFillAndLayoutFramesAcrossRepeatedPassesAndThemeChanges() {
        let model = TabStripModel(tabs: [TabItem(id: TabID("tab-1"), title: "Tab 1")])
        let control = TabBarPlaygroundNewTabControl(style: .segmented, model: model)
        var colorApplies = 0
        var layoutPasses = 0
        control.onApplyColors = { colorApplies += 1 }
        control.onLayoutFrames = { layoutPasses += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(control)

        control.viewDidChangeEffectiveAppearance()
        let afterLight = colorApplies
        #expect(afterLight >= 1)

        // Repeated appearance and window notifications hit the resolved fill cache.
        control.viewDidChangeEffectiveAppearance()
        control.viewDidMoveToWindow()
        #expect(colorApplies == afterLight)

        // Light -> dark theme switch invalidates resolved fill color.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        control.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)

        control.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)

        // Layout caches frame geometry at identical bounds and invalidates on resize.
        control.frame = NSRect(x: 0, y: 0, width: control.preferredWidth, height: 32)
        control.layout()
        #expect(layoutPasses == 1)

        control.layout()
        control.layout()
        #expect(layoutPasses == 1)

        control.frame = NSRect(x: 0, y: 0, width: control.preferredWidth + 20, height: 36)
        control.layout()
        #expect(layoutPasses == 2)

        control.layout()
        #expect(layoutPasses == 2)
    }
}
