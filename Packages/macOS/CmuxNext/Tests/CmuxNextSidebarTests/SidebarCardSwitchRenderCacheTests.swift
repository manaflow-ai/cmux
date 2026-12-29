import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarCardSwitchRenderCacheTests {
    @Test func cachesConfigureMeasurementsLayoutAndThemeColor() {
        let toggle = SidebarCardSwitch()
        toggle.frame = NSRect(x: 0, y: 0, width: 120, height: 22)
        var configures = 0
        var heightMeasures = 0
        var controlMeasures = 0
        var layoutPasses = 0
        var colorApplies = 0
        toggle.measureLabelHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        toggle.measureControlSize = { control in
            controlMeasures += 1
            return control.fittingSize
        }
        toggle.onConfigure = { configures += 1 }
        toggle.onLayoutPass = { layoutPasses += 1 }
        toggle.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(toggle)

        toggle.configure(title: "Always", identifier: "tidy.always")
        #expect(configures == 1)
        toggle.configure(title: "Always", identifier: "tidy.always")
        #expect(configures == 1)

        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            _ = toggle.fittingSize
            toggle.layout()
            #expect(heightMeasures == 1)
            #expect(controlMeasures == 1)
            #expect(layoutPasses == 1)

            toggle.layout()
            #expect(layoutPasses == 1)
        }

        DensityTokens.$scoped.withValue(wide) {
            toggle.layout()
            #expect(layoutPasses == 2)
        }

        toggle.applyColors()
        let afterLight = colorApplies
        toggle.applyColors()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        toggle.applyColors()
        #expect(colorApplies > afterLight)
    }
}
