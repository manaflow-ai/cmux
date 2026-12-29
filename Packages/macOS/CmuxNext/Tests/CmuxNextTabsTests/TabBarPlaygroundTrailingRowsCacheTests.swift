import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct TabBarPlaygroundTrailingRowsCacheTests {
    @Test func cachesThemeColorsAndLayoutFramesAcrossRepeatedPasses() {
        let model = TabStripModel(tabs: [TabItem(id: TabID("tab-1"), title: "Tab 1")])
        let strip = TabStripView(model: model)
        let row = TabBarPlaygroundTrailingRows(spec: .shipped, strip: strip)
        var colorApplies = 0
        var layoutPasses = 0
        row.onApplyColors = { colorApplies += 1 }
        row.onLayoutFrames = { layoutPasses += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        row.viewDidChangeEffectiveAppearance()
        let afterLight = colorApplies
        #expect(afterLight >= 1)

        // Repeated appearance passes hit the color cache.
        row.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight)

        // Light -> dark theme switch invalidates resolved colors.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)

        row.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)

        // Layout caches frame geometry at identical bounds and invalidates on resize.
        row.frame = NSRect(x: 0, y: 0, width: 640, height: TabBarPlaygroundTrailingRows.preferredHeight)
        row.layout()
        #expect(layoutPasses == 1)

        row.layout()
        row.layout()
        #expect(layoutPasses == 1)

        row.frame = NSRect(x: 0, y: 0, width: 760, height: TabBarPlaygroundTrailingRows.preferredHeight)
        row.layout()
        #expect(layoutPasses == 2)

        row.layout()
        #expect(layoutPasses == 2)
    }
}
