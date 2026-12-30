import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarCardTextButtonCacheTests {
    @Test func cardTextButtonCachesMetricsAndLayerColorsAndInvalidatesOnTitleDensityAndAppearance() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-card-btn-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let button = SidebarCardTextButton(frame: .zero)
        button.appearance = NSAppearance(named: .aqua)

        var labelMeasures = 0
        button.measureLabel = { label in
            labelMeasures += 1
            return (ceil(label.naturalSize.width), ceil(label.intrinsicContentSize.height))
        }
        var layerApplies = 0
        button.onApplyLayer = { layerApplies += 1 }

        DensityTokens.$scoped.withValue(compact) {
            button.configure(title: "Hide", help: "Hide notice")
            let w1 = button.fittingWidth
            button.frame = NSRect(x: 0, y: 0, width: w1, height: SidebarCardTextButton.height)
            button.layout()
            let w2 = button.fittingWidth
            #expect(labelMeasures == 1)
            #expect(w1 == w2)

            // Identical configure is a no-op and preserves measurement cache.
            button.configure(title: "Hide", help: "Hide notice")
            _ = button.fittingWidth
            #expect(labelMeasures == 1)

            // New title invalidates measurement cache.
            button.configure(title: "Dismiss", help: "Dismiss notice")
            _ = button.fittingWidth
            #expect(labelMeasures == 2)

            // updateLayer skips redundant writes at unchanged appearance/focus/hover.
            button.updateLayer()
            #expect(layerApplies == 1)
            button.updateLayer()
            #expect(layerApplies == 1)

            // Appearance flip invalidates resolved layer colors.
            button.appearance = NSAppearance(named: .darkAqua)
            button.updateLayer()
            #expect(layerApplies == 2)
        }

        // Density/font change invalidates cached label metrics.
        let beforeRoomy = labelMeasures
        DensityTokens.$scoped.withValue(roomy) {
            _ = button.fittingWidth
        }
        #expect(labelMeasures == beforeRoomy + 1)
    }

    @Test func cachesConfigureMeasurementsLayoutAndThemeColors() {
        let button = SidebarCardTextButton(frame: NSRect(x: 0, y: 0, width: 64, height: 22))
        var configures = 0
        var widthMeasures = 0
        var heightMeasures = 0
        var layoutPasses = 0
        var layerUpdates = 0
        button.measureNaturalWidth = { label in
            widthMeasures += 1
            return ceil(label.naturalSize.width)
        }
        button.measureIntrinsicHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        button.onConfigure = { configures += 1 }
        button.onLayoutPass = { layoutPasses += 1 }
        button.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(button)

        button.configure(title: "Hide", help: "Hide update card")
        #expect(configures == 1)
        button.configure(title: "Hide", help: "Hide update card")
        #expect(configures == 1)

        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            _ = button.fittingWidth
            _ = button.fittingWidth
            #expect(widthMeasures == 1)

            button.layout()
            button.layout()
            #expect(heightMeasures == 1)
            #expect(layoutPasses == 1)
        }

        DensityTokens.$scoped.withValue(wide) {
            button.layout()
            #expect(layoutPasses == 2)
        }

        button.updateLayer()
        let afterLight = layerUpdates
        button.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.updateLayer()
        #expect(layerUpdates > afterLight)
    }
}
