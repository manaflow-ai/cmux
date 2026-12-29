import AppKit
import CmuxNextDesign
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalSizeHatchViewCacheTests {
    @Test func cachesGeometryPathsAcrossHideShowAndResolvedDividerColors() {
        let view = TerminalSizeHatchView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var geometryBuilds = 0
        var themeApplies = 0
        view.onBuildGeometryPaths = { geometryBuilds += 1 }
        view.onApplyThemeColors = { themeApplies += 1 }

        let grid = CGRect(x: 0, y: 12, width: 380, height: 288)
        view.show(grid: grid)
        #expect(geometryBuilds == 1)

        // Hiding and re-showing the same grid/bounds reuses cached mask & border paths.
        view.show(grid: nil)
        #expect(view.isHidden)
        view.show(grid: grid)
        #expect(!view.isHidden)
        #expect(geometryBuilds == 1)

        // Resizing or changing grid invalidates cached geometry paths.
        view.show(grid: CGRect(x: 0, y: 20, width: 360, height: 280))
        #expect(geometryBuilds == 2)

        // Resolved divider color cache skips redundant writes for equivalent grounds and invalidates on theme/ground change.
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.applyThemeColors()
        let afterLight = themeApplies
        view.applyThemeColors()
        #expect(themeApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.applyThemeColors()
        let afterDark = themeApplies
        #expect(afterDark > afterLight)

        // Equivalent sRGB ground CGColor instances hit cache; distinct ground invalidates.
        let darkGroundA = CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1)
        let darkGroundB = CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1)
        let lightGround = CGColor(srgbRed: 0.94, green: 0.95, blue: 0.96, alpha: 1)
        view.ground = darkGroundA
        let afterGroundA = themeApplies
        #expect(afterGroundA > afterDark)
        view.ground = darkGroundB
        #expect(themeApplies == afterGroundA)
        view.ground = lightGround
        #expect(themeApplies == afterGroundA + 1)
    }
}
