import AppKit
@testable import CmuxNextApps
import Testing

@Suite("AppSceneHostingView cache")
@MainActor
struct AppSceneHostingViewCacheTests {
    @Test func cachesPreferredHeightAndGuardsNativeFrameWrites() {
        let hosting = AppSceneHostingView(model: AppSceneModel(), bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 120)

        var measures = 0
        var layouts = 0
        hosting.onMeasureHeight = { measures += 1 }
        hosting.onLayoutNative = { layouts += 1 }

        let h1 = hosting.preferredHeight(width: 300)
        let h2 = hosting.preferredHeight(width: 300)
        #expect(h1 == h2)
        #expect(measures == 1)

        _ = hosting.preferredHeight(width: 360)
        #expect(measures == 2)

        hosting.fillsBounds = true
        _ = hosting.preferredHeight(width: 360)
        #expect(measures == 3)

        hosting.layout()
        hosting.layout()
        #expect(layouts == 1)

        hosting.frame = NSRect(x: 0, y: 0, width: 360, height: 120)
        hosting.layout()
        #expect(layouts == 2)
    }

    @Test func modelMutationsInvalidatePreferredHeightWithoutLayoutSubtree() {
        let model = AppSceneModel()
        let hosting = AppSceneHostingView(model: model, bundleDirectory: nil)
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 120)

        var measures = 0
        hosting.onMeasureHeight = { measures += 1 }

        _ = hosting.preferredHeight(width: 300)
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 1)

        // Scene revision change invalidates cache immediately without calling layoutSubtreeIfNeeded().
        model.apply([
            .create(id: "t1", type: "Text", props: ["text": .string("Hello")]),
            .root(id: "t1"),
        ])
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 2)
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 2)

        // reloadFailure change invalidates cache immediately.
        model.reloadFailure = "SyntaxError: unexpected token"
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 3)
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 3)

        // status change invalidates cache immediately.
        model.status = .failed("app crashed")
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 4)
        _ = hosting.preferredHeight(width: 300)
        #expect(measures == 4)
    }
}
