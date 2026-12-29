import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingFeatureRowCacheTests {
    @Test func cachesScaleIconColorsTextMeasurementsAndLayout() {
        let row = HomeChiefOnboardingFeatureRow(icon: .agentChat, title: "Works across panes",
                                                detail: "Chief follows your workspace context and keeps actions scoped.")
        row.frame = NSRect(x: 0, y: 0, width: 320, height: 48)
        var iconResolutions = 0
        var titleMeasures = 0
        var detailMeasures = 0
        var scaleApplies = 0
        var colorApplies = 0
        var layoutPasses = 0
        row.resolveIcon = { _, side in
            iconResolutions += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        row.measureTitleHeight = { label in
            titleMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        row.measureDetailHeight = { label, width in
            detailMeasures += 1
            return ceil(label.size(forWidth: width).height)
        }
        row.onApplyScale = { scaleApplies += 1 }
        row.onApplyColors = { colorApplies += 1 }
        row.onLayoutPass = { layoutPasses += 1 }

        row.applyScale(1)
        #expect(scaleApplies == 0)
        #expect(iconResolutions == 0)

        _ = row.height(for: 320)
        row.layout()
        #expect(titleMeasures == 1)
        #expect(detailMeasures == 1)
        #expect(layoutPasses == 1)

        row.layout()
        #expect(titleMeasures == 1)
        #expect(detailMeasures == 1)
        #expect(layoutPasses == 1)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        row.performWithTheme {
            row.applyColors(primary: Palette.textPrimary, secondary: Palette.textSecondary, tile: Palette.hoverFill)
        }
        let afterLight = colorApplies
        row.performWithTheme {
            row.applyColors(primary: Palette.textPrimary, secondary: Palette.textSecondary, tile: Palette.hoverFill)
        }
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.performWithTheme {
            row.applyColors(primary: Palette.textPrimary, secondary: Palette.textSecondary, tile: Palette.hoverFill)
        }
        #expect(colorApplies > afterLight)

        row.applyScale(1.25)
        #expect(scaleApplies == 1)
        #expect(iconResolutions == 1)
        row.layout()
        #expect(layoutPasses == 2)
    }
}
