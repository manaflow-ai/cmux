import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
@Suite
struct TextBoxViewCacheTests {
    @Test func layoutAndLayerPaintCacheAcrossRepeatedPasses() {
        let model = TextBoxModel()
        let view = TextBoxView(model: model)
        #expect(view.actionIconApplyCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 420, height: 40)
        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.layerPaintCount == 1)

        view.layout()
        view.layout()
        view.updateLayer()
        #expect(view.layoutApplyCount == 1)
        #expect(view.layerPaintCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 520, height: 40)
        view.layout()
        #expect(view.layoutApplyCount == 2)
    }
}
