import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppSceneToggleCacheTests {
    @Test func cachesControlAndLabelMeasurementsAndPaintColors() {
        let initial = AppSceneNode(type: .toggle, props: ["label": "Auto-reload", "value": true, "onChange": true])
        let view = AppSceneToggleNSView(id: "toggle-1", node: initial)
        var labelMeasures = 0
        var controlMeasures = 0
        var paints = 0
        view.measureLabelSize = { label in
            labelMeasures += 1
            return label.naturalSize
        }
        view.measureControlSize = { control in
            controlMeasures += 1
            return control.fittingSize
        }
        view.onPaint = { paints += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        view.configure(initial)
        _ = view.contentHeight(width: 240)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 240, height: 28))
        #expect(labelMeasures == 1)
        #expect(controlMeasures == 1)

        view.configure(AppSceneNode(type: .toggle, props: ["label": "Auto-reload", "value": false, "onChange": true]))
        _ = view.contentHeight(width: 240)
        #expect(labelMeasures == 1)
        #expect(controlMeasures == 1)

        view.configure(AppSceneNode(type: .toggle, props: ["label": "Live reload", "value": false, "onChange": true]))
        _ = view.contentHeight(width: 240)
        #expect(labelMeasures == 2)
        #expect(controlMeasures == 1)

        view.paint()
        let afterLight = paints
        view.paint()
        #expect(paints == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.paint()
        #expect(paints > afterLight)
    }
}
