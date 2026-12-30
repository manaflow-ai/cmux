import AppKit
@testable import CmuxNextRemoteLayerPane
import Testing

@MainActor @Suite struct RemoteLayerStatusFastPathTests {
    @Test func statusViewSkipsHiddenPreviewMeasurementAndCachesPreviewRoomKey() throws {
        let view = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        // Hidden preview strip skips measuring preview room on layout.
        view.layout()
        #expect(view.cachedPreviewRoomKey == nil)

        // Showing preview populates preview room key on layout.
        view.showPreview(true, notSealed: false)
        view.layout()
        let key1 = try #require(view.cachedPreviewRoomKey)
        #expect(key1.width == 420)

        // Repeat showPreview with identical state is a no-op and preserves cachedPreviewRoomKey.
        view.showPreview(true, notSealed: false)
        #expect(view.cachedPreviewRoomKey == key1)

        // Changing notSealed invalidates cachedPreviewRoomKey.
        view.showPreview(true, notSealed: true)
        #expect(view.cachedPreviewRoomKey == nil)
        #expect(view.shownPreviewNotSealed == true)
    }
}
