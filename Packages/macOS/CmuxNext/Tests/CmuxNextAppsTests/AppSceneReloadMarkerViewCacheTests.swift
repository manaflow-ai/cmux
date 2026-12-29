import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSceneReloadMarkerViewCacheTests {
    @Test func cachesShowLabelMeasurementLayoutAndThemeColors() {
        let marker = AppSceneReloadMarkerView(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        var labelMeasures = 0
        var showWrites = 0
        var layoutPasses = 0
        var layerUpdates = 0
        marker.measureLabelSize = { label in
            labelMeasures += 1
            return label.size(forWidth: .greatestFiniteMagnitude)
        }
        marker.onShowWrite = { showWrites += 1 }
        marker.onLayoutPass = { layoutPasses += 1 }
        marker.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(marker)

        marker.show("init: SyntaxError: bad token at main.js:12")
        #expect(showWrites == 1)
        marker.show("init: SyntaxError: bad token at main.js:12")
        #expect(showWrites == 1)

        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            _ = marker.height
            marker.layout()
            #expect(labelMeasures == 1)
            #expect(layoutPasses == 1)

            marker.layout()
            #expect(labelMeasures == 1)
            #expect(layoutPasses == 1)
        }

        DensityTokens.$scoped.withValue(wide) {
            marker.layout()
            #expect(layoutPasses == 2)
        }

        marker.updateLayer()
        let afterLight = layerUpdates
        marker.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        marker.updateLayer()
        #expect(layerUpdates > afterLight)
    }
}
