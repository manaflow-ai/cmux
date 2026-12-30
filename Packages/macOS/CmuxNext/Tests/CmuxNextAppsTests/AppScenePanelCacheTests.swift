import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor @Suite struct AppScenePanelCacheTests {
    @Test func cachesTitleNaturalSizeAndResolvedPaintColors() {
        let initial = AppSceneNode(type: .panel, props: ["title": "Overview", "style": "card"])
        let view = AppScenePanelNSView(id: "panel-1", node: initial)
        var titleMeasures = 0
        var paints = 0
        view.measureTitleSize = { label in
            titleMeasures += 1
            return label.naturalSize
        }
        view.onPaint = { paints += 1 }
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        _ = view.contentHeight(width: 240)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 240, height: 120))
        #expect(titleMeasures == 1)

        view.configure(AppSceneNode(type: .panel, props: ["title": "Overview", "style": "card"]))
        _ = view.contentHeight(width: 240)
        #expect(titleMeasures == 1)

        view.configure(AppSceneNode(type: .panel, props: ["title": "Details", "style": "card"]))
        _ = view.contentHeight(width: 240)
        #expect(titleMeasures == 2)

        view.paint()
        let afterLight = paints
        view.paint()
        #expect(paints == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.paint()
        #expect(paints > afterLight)
    }
}
