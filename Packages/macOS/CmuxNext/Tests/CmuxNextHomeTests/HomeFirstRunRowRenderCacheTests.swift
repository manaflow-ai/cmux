import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFirstRunRowRenderCacheTests {
    @Test func cachesScaleIconThemeColorsAndLayoutMeasurements() {
        let row = HomeFirstRunRow(title: "New Agent", icon: .agentChat)
        row.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        row.shortcut = "⌘N"

        var iconResolutions = 0
        var heightMeasures = 0
        var scaleApplies = 0
        var colorApplies = 0
        var layoutPasses = 0
        row.resolveIcon = { _, side in
            iconResolutions += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        row.measureLabelHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        row.onApplyScale = { scaleApplies += 1 }
        row.onApplyColors = { colorApplies += 1 }
        row.onLayoutPass = { layoutPasses += 1 }

        row.applyScale(1)
        #expect(scaleApplies == 0)
        #expect(iconResolutions == 0)

        row.layout()
        #expect(layoutPasses == 1)
        #expect(heightMeasures == 2)

        row.layout()
        #expect(layoutPasses == 1)
        #expect(heightMeasures == 2)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        row.performWithTheme {
            row.applyColors(text: Palette.textPrimary, quiet: Palette.textTertiary,
                            fill: Palette.groupFill, hover: Palette.hoverFill, border: Palette.separator)
        }
        let afterLight = colorApplies
        row.performWithTheme {
            row.applyColors(text: Palette.textPrimary, quiet: Palette.textTertiary,
                            fill: Palette.groupFill, hover: Palette.hoverFill, border: Palette.separator)
        }
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.performWithTheme {
            row.applyColors(text: Palette.textPrimary, quiet: Palette.textTertiary,
                            fill: Palette.groupFill, hover: Palette.hoverFill, border: Palette.separator)
        }
        #expect(colorApplies > afterLight)

        row.applyScale(1.25)
        #expect(scaleApplies == 1)
        #expect(iconResolutions == 1)
        row.layout()
        #expect(layoutPasses == 2)
    }
}
