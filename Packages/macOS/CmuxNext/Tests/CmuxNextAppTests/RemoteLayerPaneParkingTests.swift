import AppKit
@testable import CmuxNextApp
@testable import CmuxNextRemoteLayerPane
import CmuxNextTabs
import Testing

/// A helper's pane stays in the window, hidden, while another tab shows: switching back puts the picture it already
/// hosts on screen with no window re-entry, and its frame nudge reads hidden, so a helper animating in a tab nobody
/// sees makes cmux's window commit nothing for it (2026-12-21: 58 `frame`s a second from a hidden FeedbackDashboard).
@MainActor @Suite struct RemoteLayerPaneParkingTests {
    @Test func aHelperPaneIsParkedNotRemovedOnASwitchAway() {
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let helper = RemoteLayerPaneView(frame: .zero)
        let other = NSView()
        pane.show(helper)
        #expect(helper.superview != nil && !helper.isHidden)
        pane.show(other)
        #expect(helper.superview != nil, "parked in the pane, not taken out")
        #expect(helper.isHidden)
        #expect(!RemoteLayerFrameNudge.isShown(helper))
        pane.show(helper)
        #expect(!helper.isHidden)
    }
}
