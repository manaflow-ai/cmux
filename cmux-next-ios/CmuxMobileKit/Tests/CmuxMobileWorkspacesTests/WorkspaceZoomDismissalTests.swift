#if os(iOS)
@testable import CmuxMobileWorkspaces
import Testing
import UIKit

/// A workspace zoomed out of its list row closes on a rightward drag only (I38): a drag down
/// scrolls its terminal or agent TUI, a pinch zooms text, and the terminal's key bar keeps its
/// own sideways drags (R4-1).
@MainActor @Suite struct WorkspaceZoomDismissalTests {
    @Test func aRightwardDragCloses() {
        #expect(WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 600, dy: 40), willBegin: true, excluded: false))
        #expect(WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 300, dy: -300), willBegin: true, excluded: false))
    }

    @Test func aDragDownNeverCloses() {
        #expect(!WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 0, dy: 900), willBegin: true, excluded: false))
        #expect(!WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 120, dy: 700), willBegin: true, excluded: false))
    }

    @Test func aPinchOrALeftwardDragNeverCloses() {
        #expect(!WorkspaceZoomDismissal.allows(velocity: .zero, willBegin: true, excluded: false))
        #expect(!WorkspaceZoomDismissal.allows(velocity: CGVector(dx: -500, dy: 0), willBegin: true, excluded: false))
    }

    @Test func theKeyBarAndUIKitRefusalsWin() {
        #expect(!WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 600, dy: 0), willBegin: true, excluded: true))
        #expect(!WorkspaceZoomDismissal.allows(velocity: CGVector(dx: 600, dy: 0), willBegin: false, excluded: false))
    }

    @Test func onlyAPageItsRowOpenedZooms() {
        let sources = WorkspaceZoomSources()
        // Opened from code (a link, a notification): nothing armed, a plain push.
        #expect(!sources.takeArmed("ws-a"))
        sources.arm("ws-a")
        // Another page made meanwhile does not take it.
        #expect(!sources.takeArmed("ws-b"))
        #expect(sources.takeArmed("ws-a"))
        // Once: the same workspace opened again from code pushes.
        #expect(!sources.takeArmed("ws-a"))
    }

    @Test func theRowLandsOnTheTopBar() {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let landing = WorkspaceZoomDismissal.landing(in: bounds, safeTop: 62, rowHeight: 66)
        #expect(landing == CGRect(x: 0, y: 62, width: 402, height: 66))
        // A compact row still lands on a full bar height.
        #expect(WorkspaceZoomDismissal.landing(in: bounds, safeTop: 62, rowHeight: 30).height == 44)
    }
}
#endif
