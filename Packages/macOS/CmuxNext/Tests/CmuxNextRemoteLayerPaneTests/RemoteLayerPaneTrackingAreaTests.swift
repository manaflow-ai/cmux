import AppKit
@testable import CmuxNextRemoteLayerPane
import Testing

/// The pane's pointer area (moves, enter and exit, the helper's cursor) is added once and kept: AppKit keeps an
/// `.inVisibleRect` area's rect in step itself and calls `updateTrackingAreas()` each frame of a resize, which once
/// removed and rebuilt it every frame.
@MainActor @Suite
struct RemoteLayerPaneTrackingAreaTests {
    @Test func thePointerAreaIsKeptAcrossUpdates() throws {
        let pane = RemoteLayerPaneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.updateTrackingAreas()
        let first = try #require(pane.pointerTrackingArea)
        #expect(first.options == RemoteLayerPaneView.trackingOptions)
        #expect(first.owner === pane)

        pane.setFrameSize(NSSize(width: 520, height: 340))
        pane.updateTrackingAreas()
        pane.updateTrackingAreas()
        #expect(pane.pointerTrackingArea === first)
        #expect(pane.trackingAreas.filter { $0.owner === pane && $0.options == RemoteLayerPaneView.trackingOptions }.count == 1)
    }

    /// An area removed by someone else is added again on the next update, not left missing.
    @Test func aRemovedAreaComesBack() throws {
        let pane = RemoteLayerPaneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.updateTrackingAreas()
        let first = try #require(pane.pointerTrackingArea)
        pane.removeTrackingArea(first)
        pane.updateTrackingAreas()
        let again = try #require(pane.pointerTrackingArea)
        #expect(again !== first)
        #expect(pane.trackingAreas.contains { $0 === again })
    }
}
