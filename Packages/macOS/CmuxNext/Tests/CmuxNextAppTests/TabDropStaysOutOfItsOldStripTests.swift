import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A tab dragged out of its strip and dropped on its pane's bottom edge, through the real pane controller, strip and
/// drag session, with a daemon whose snapshot is slow (Aziz 2026-12-07: "when a tab moves for any reason it
/// reappears before moving into the new place"). The drag ends its presentation once the store holds the move
/// (`TabDragSession.execute`: `whenApplied`, then `TabDragLifecycle.settle`). That ran on the daemon's echo, one
/// snapshot early, so the strip drew the dropped tab back in its old place until the snapshot landed. The snapshot
/// here lands only when the test applies it.
@MainActor @Suite(.closesItsWindows)
struct TabDropStaysOutOfItsOldStripTests {
    private static let stays = TabSnapshot(surface: 1, title: "stays")
    private static let dragged = TabSnapshot(surface: 7, title: "dragged")

    private static func tree(dropped: Bool) -> DaemonTree {
        let panes = dropped ? [PaneSnapshot(id: 1, tabs: [stays]), PaneSnapshot(id: 2, tabs: [dragged])] : [PaneSnapshot(id: 1, tabs: [stays, dragged])]
        let layout: LayoutNode = dropped ? .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(1), b: .leaf(2)) : .leaf(1)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [ScreenSnapshot(id: 1, layout: layout, panes: panes)])])
    }

    @Test func theDroppedTabStaysOutOfItsOldStripUntilTheSplitShows() throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.tree(dropped: false))
        defer { shown.end() }
        let store = shown.services.daemon.store
        let pane = try shown.controller(1)
        let strip = pane.view.stripView
        strip.syncFromModel()
        let id = StripTabID(try #require(pane.pane.tabs.last).id)
        let kept = StripTabID(try #require(pane.pane.tabs.first).id)
        #expect(strip.presentedTabIDs == [kept, id])

        // The strip hands the tab to the drag session (`TabStripView.handOffDrag`).
        strip.detachedID = id
        strip.sync(fromModel: false)
        let frame = shown.window.convertToScreen(strip.convert(strip.bounds, to: nil))
        let session = shown.services.dragSession
        session.begin(TabDragStart(tabID: id, stripID: pane.stripModel.stripID, screenFrame: frame, grabOffset: .zero,
                                   screenPoint: CGPoint(x: frame.midX, y: frame.midY), snapshot: nil), from: pane)
        let drag = try #require(session.drag)
        defer {
            session.drag = nil
            session.end(drag)
        }
        #expect(strip.presentedTabIDs == [kept])

        // The drop: the commit's reply came, and the drag waits for the store to hold the move.
        let transaction = try #require(drag.lifecycle.beginCommit())
        store.whenApplied(transaction, reaching: 2) { drag.lifecycle.settle(transaction, ok: true) }
        // The daemon's events for the drop: `tree-changed`, then the echo naming a pane the app has never held.
        let echo = TabDelta(workspace: 1, screen: 1, pane: 2, surface: 7, index: 0, entity: Self.dragged, clientTransactionID: transaction)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .treeChanged(transaction: nil)),
                                    DaemonEventEnvelope(sequence: 2, event: .tabChanged(echo))]) == .resync)
        // The snapshot is still on its way: the tab has not moved, and it must not show back in its old strip.
        #expect(!drag.lifecycle.isEnded)
        #expect(strip.presentedTabIDs == [kept], "the dropped tab reappeared in its old strip before it moved")

        // The snapshot lands: the drag ends on records that hold the split.
        store.apply(snapshot: Self.tree(dropped: true))
        store.advanceAppliedSequence(to: 2)
        shown.content.applyCurrent()
        #expect(drag.lifecycle.phase == .settled)
        #expect(strip.presentedTabIDs == [kept])
        #expect(try shown.controller(2).pane.tabs.map(\.surface) == [7])
    }
}
