import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct PaneZoomDimViewCacheTests {
    @Test func cachesPlacedPartGeometryAndResolvedDimColorsAcrossThemeChanges() {
        let plane = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let sibling = NSView(frame: plane.bounds)
        plane.addSubview(sibling)

        let dim = PaneZoomDimView()
        var colorApplies = 0
        var partLayouts = 0
        dim.onApplyColors = { colorApplies += 1 }
        dim.onLayoutParts = { partLayouts += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(plane)

        let extent = CGRect(x: 0, y: 0, width: 600, height: 400)
        let hole = CGRect(x: 100, y: 80, width: 400, height: 240)
        dim.place(in: plane, below: sibling, extent: extent, hole: hole)
        #expect(colorApplies == 1)
        #expect(partLayouts == 1)

        // Identical extent & hole hits geometry cache; unchanged theme hits color cache.
        dim.place(in: plane, below: sibling, extent: extent, hole: hole)
        #expect(partLayouts == 1)
        dim.applyColors()
        #expect(colorApplies == 1)

        // Changing hole invalidates geometry cache.
        dim.place(in: plane, below: sibling, extent: extent, hole: CGRect(x: 120, y: 80, width: 380, height: 240))
        #expect(partLayouts == 2)

        // Switching theme scope light -> dark invalidates color cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        dim.applyColors()
        #expect(colorApplies == 2)
        dim.applyColors()
        #expect(colorApplies == 2)
    }
}
