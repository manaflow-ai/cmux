import AppKit
@testable import CmuxNextApps
import Testing

@Suite("AppSceneScrollView cache")
@MainActor
struct AppSceneScrollViewCacheTests {
    @Test func skipsIdenticalLayoutAndInvalidatesOnResizeOrContentChange() {
        let doc = AppSceneHostingView(model: AppSceneModel(), bundleDirectory: nil)
        let scroll = AppSceneScrollView(document: doc)
        scroll.frame = NSRect(x: 0, y: 0, width: 240, height: 320)

        var measures = 0
        scroll.onLayoutMeasure = { measures += 1 }

        scroll.layout()
        scroll.layout()
        #expect(measures == 1)

        scroll.frame = NSRect(x: 0, y: 0, width: 280, height: 320)
        scroll.layout()
        #expect(measures == 2)

        scroll.contentChanged()
        scroll.layout()
        #expect(measures == 3)

        doc.model.reloadFailure = "reload failed"
        scroll.layout()
        #expect(measures == 4)
        scroll.layout()
        #expect(measures == 4)
    }
}
