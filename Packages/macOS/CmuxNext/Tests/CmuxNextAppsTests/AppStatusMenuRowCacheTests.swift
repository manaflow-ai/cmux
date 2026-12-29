import AppKit
@testable import CmuxNextApps
import Testing

@Suite("AppStatusMenuRow cache")
@MainActor
struct AppStatusMenuRowCacheTests {
    @Test func skipsIdenticalLayoutAndInvalidatesOnResizeOrContentChange() {
        let scene = AppSceneHostingView(model: AppSceneModel(), bundleDirectory: nil)
        let row = AppStatusMenuRow(scene: scene)
        row.frame = NSRect(x: 0, y: 0, width: 280, height: 40)

        var layouts = 0
        row.onLayoutScene = { layouts += 1 }

        row.layout()
        row.layout()
        #expect(layouts == 1)

        row.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
        row.layout()
        #expect(layouts == 2)

        row.layout()
        #expect(layouts == 2)

        row.invalidateContentSize()
        row.layout()
        #expect(layouts == 3)
    }
}
