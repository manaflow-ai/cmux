import AppKit
@testable import CmuxNextApps
import Testing

@MainActor
struct AppSceneNativeViewCacheTests {
    @Test func cachesPreferredHeightAndLayoutUntilSceneOrBoundsChange() {
        let model = AppSceneModel(status: .ready)
        model.apply([
            .create(id: "t1", type: "Text", props: ["text": .string("Hello")]),
            .root(id: "t1"),
        ])

        let view = AppSceneNativeView(model: model, copyText: { _ in })
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 80)

        let h1 = view.preferredHeight(width: 240)
        #expect(view.preferredHeightComputeCount == 1)

        let h2 = view.preferredHeight(width: 240)
        #expect(h2 == h1)
        #expect(view.preferredHeightComputeCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        model.apply([.update(id: "t1", props: ["text": .string("Updated headline text")])])
        _ = view.preferredHeight(width: 240)
        #expect(view.preferredHeightComputeCount == 2)

        view.layout()
        #expect(view.layoutApplyCount == 2)

        view.frame = NSRect(x: 0, y: 0, width: 180, height: 80)
        view.layout()
        #expect(view.layoutApplyCount == 3)
    }
}
