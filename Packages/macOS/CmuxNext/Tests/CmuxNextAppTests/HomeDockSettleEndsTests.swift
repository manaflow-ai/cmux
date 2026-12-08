import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// Home's dock settle (``HomeDockSettle``) holds every action that acts on a pane while Home's dock move can retire the
/// pane Home shows in. It must end whenever nothing can move Home's page any more, or the hold is for good: each such
/// action waits out the control router's 10 s barrier and answers `not_run` (review of 31d40719, F1 and F2).
@MainActor @Suite(.serialized)
struct HomeDockSettleEndsTests {

    /// A dock move was sent and its Home went away before the tree showed the dock (its window closed): nothing will
    /// show that dock, so the move's wait ends, and with it the settle's count of moves in flight.
    @Test func aDockMoveWhoseHomeIsGoneStopsWaiting() {
        #expect(HomeDock.dockMoveShown(nil) != nil, "the wait never ends, and every pane action is held until relaunch")
    }

    /// A Home whose page is not in its dock yet keeps the move's wait going.
    @Test func aDockMoveKeepsWaitingWhileItsHomeShowsThePageOutsideTheDock() throws {
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, title: "Home")])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "home", name: "Home", screens: [screen])]))
        let home = try #require(store.workspaces.first)
        #expect(HomeDock.dockMoveShown(home) == nil)
    }
}
