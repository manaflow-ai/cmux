import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppSceneEmptyStateAndTextFieldFastPathTests {
    @Test func emptyStateCachesSymbolPaintAndMeasuredPartsAcrossHeightAndLayout() throws {
        let node = AppSceneNode(type: .emptyState, props: [
            "symbol": .string("tray"),
            "title": .string("Nothing here yet"),
            "message": .string("Items will appear once synced."),
        ])
        let view = AppSceneEmptyStateNSView(id: "empty-1", node: node)
        view.configure(node)
        #expect(view.appliedSymbol?.symbol == "tray")

        view.paint()
        let paint1 = try #require(view.appliedPaintState)
        view.paint()
        #expect(view.appliedPaintState == paint1)

        let height = view.contentHeight(width: 240)
        #expect(height > 0)
        let key1 = try #require(view.cachedPartsKey)
        #expect(key1.width == 240)

        // Immediate layout at the same width reuses the measured parts key.
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 240, height: height))
        #expect(view.cachedPartsKey == key1)

        // Changing width invalidates and recalculates parts cleanly.
        let narrowHeight = view.contentHeight(width: 140)
        #expect(narrowHeight >= height)
        #expect(view.cachedPartsKey?.width == 140)
    }

    @Test func textFieldPreservesPlaceholderAndFrameAcrossRepeatConfigureAndLayout() {
        let node = AppSceneNode(type: .textField, props: [
            "placeholder": .string("Filter items"),
            "text": .string("alpha"),
            "disabled": .bool(false),
        ])
        let view = AppSceneTextFieldNSView(id: "field-1", node: node)
        view.configure(node)
        let rect = CGRect(x: 0, y: 0, width: 220, height: 30)
        view.layoutContent(in: rect)
        let firstFrames = view.subviews.map(\.frame)

        view.configure(node)
        view.layoutContent(in: rect)
        #expect(view.subviews.map(\.frame) == firstFrames)
    }
}
