import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingSwitchCacheTests {
    @Test func switchCachesKnobShadowSideAcrossTogglesAndLayouts() throws {
        let toggle = HomeChiefOnboardingSwitch(frame: NSRect(origin: .zero, size: HomeChiefOnboardingSwitch.size))
        toggle.layoutSubtreeIfNeeded()
        let firstSide = try #require(toggle.cachedKnobShadowSide)
        #expect(firstSide == HomeChiefOnboardingSwitch.knobSide)

        toggle.isOn = true
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.cachedKnobShadowSide == firstSide)

        toggle.applyScale(1.25)
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.cachedKnobShadowSide == HomeChiefOnboardingSwitch.knobSide * 1.25)
    }

    @Test func cachesThemeColorsAndKnobLayoutShadowPath() {
        let toggle = HomeChiefOnboardingSwitch(frame: NSRect(x: 0, y: 0, width: 32, height: 19))
        var colorApplies = 0
        var knobLayouts = 0
        toggle.onApplyColors = { colorApplies += 1 }
        toggle.onKnobLayout = { knobLayouts += 1 }

        toggle.layout()
        #expect(knobLayouts == 1)
        toggle.layout()
        #expect(knobLayouts == 1)

        toggle.applyScale(1)
        toggle.layout()
        #expect(knobLayouts == 1)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(toggle)

        toggle.performWithTheme {
            toggle.applyColors(on: Palette.success, off: Palette.hoverFill)
        }
        let afterLight = colorApplies
        toggle.performWithTheme {
            toggle.applyColors(on: Palette.success, off: Palette.hoverFill)
        }
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        toggle.performWithTheme {
            toggle.applyColors(on: Palette.success, off: Palette.hoverFill)
        }
        #expect(colorApplies > afterLight)

        toggle.isOn = true
        #expect(knobLayouts == 2)
    }
}
