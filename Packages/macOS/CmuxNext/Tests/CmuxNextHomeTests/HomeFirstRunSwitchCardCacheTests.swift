import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor @Suite struct HomeFirstRunSwitchCardCacheTests {
    @Test func cachesKeyApplicationThemeColorsNoteMeasurementAndLayout() {
        let card = HomeFirstRunSwitchCard(frame: NSRect(x: 0, y: 0, width: 340, height: 200))
        var keyApplies = 0
        var colorApplies = 0
        var noteMeasures = 0
        var layoutPasses = 0
        card.measureNoteHeight = { label, width in
            noteMeasures += 1
            label.preferredMaxLayoutWidth = width
            return ceil(label.fittingSize.height)
        }
        card.onApplyKeys = { keyApplies += 1 }
        card.onApplyColors = { colorApplies += 1 }
        card.onLayoutPass = { layoutPasses += 1 }

        let keys = HomeSwitchKeys(tabByNumber: "⌃1…9", workspaceByNumber: "⌘1…9", nextPreviousTab: "⇧⌘[ ⇧⌘]",
                                  nextPreviousWorkspace: nil, focusBackForward: "⌥⌘, ⌥⌘.", desktopConflict: true)
        card.apply(keys)
        #expect(keyApplies == 1)

        card.apply(keys)
        #expect(keyApplies == 1)

        _ = card.height(for: 340)
        card.layout()
        #expect(noteMeasures == 1)
        #expect(layoutPasses == 1)

        card.layout()
        #expect(noteMeasures == 1)
        #expect(layoutPasses == 1)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(card)

        card.performWithTheme {
            card.applyColors(primary: Palette.textPrimary, tertiary: Palette.textTertiary,
                             fill: Palette.hoverFill, border: Palette.separator)
        }
        let afterLight = colorApplies
        card.performWithTheme {
            card.applyColors(primary: Palette.textPrimary, tertiary: Palette.textTertiary,
                             fill: Palette.hoverFill, border: Palette.separator)
        }
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.performWithTheme {
            card.applyColors(primary: Palette.textPrimary, tertiary: Palette.textTertiary,
                             fill: Palette.hoverFill, border: Palette.separator)
        }
        #expect(colorApplies > afterLight)

        let afterScaleColor = colorApplies
        card.applyScale(1.25)
        card.performWithTheme {
            card.applyColors(primary: Palette.textPrimary, tertiary: Palette.textTertiary,
                             fill: Palette.hoverFill, border: Palette.separator)
        }
        #expect(colorApplies > afterScaleColor)
        card.layout()
        #expect(noteMeasures == 2)
        #expect(layoutPasses == 2)
    }
}
