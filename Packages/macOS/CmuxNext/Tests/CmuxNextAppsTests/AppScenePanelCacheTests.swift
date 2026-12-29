import AppKit
@testable import CmuxNextApps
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
        view.appearance = NSAppearance(named: .aqua)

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
        let afterAqua = paints
        view.paint()
        #expect(paints == afterAqua)

        view.appearance = NSAppearance(named: .darkAqua)
        view.paint()
        #expect(paints > afterAqua)
    }
}
