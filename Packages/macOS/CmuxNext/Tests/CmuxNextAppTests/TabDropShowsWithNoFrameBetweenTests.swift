import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextControl
@testable import CmuxNextDaemon
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

/// A tab dropped from one pane's strip into another's shows in its new pane with no display frame between.
///
/// 2026-12-08, a film of web tabs dragged between two panes, one above the other (the report: a tab dragged from one
/// pane into another moved without smoothness and looked as if it lost frames): on two of four drops the whole window
/// stood for 6 refreshes right after its first changed one, inside the strip's move.
///
/// The pane a tab joins shows it when focus selects it there. While the pane it left still showed the tab on a strip
/// that had not taken the move, that show was queued behind the old pane's for a display frame or two
/// (`PaneController.canTakeContent`). A web tab that changes Chromium window stops the main thread inside that show, so
/// the stop came one or two frames into the motion. The drop now pushes the store's move into the pane the tab left
/// first, in its own turn (`TabDragSession.finish`): that pane shows its next tab there, and the new pane's show is
/// not queued.
///
/// The rig is `SourcePaneStaysOnMoveTests`': the app's content controller, pane controllers and content cache on an
/// offline store, the test as the presentation's clock. Not driven here: the drag session itself (it finds a strip's
/// pane through a window controller, which this rig has none of), so the pushes of the drop's turn are made by the
/// test in the session's order; and focus, whose selection of the dropped tab (one main-queue job after the drop in
/// the app) the test makes. Counted: display frames between the drop's turn and the new pane's show.
///
/// The rig's tabs are terminals with no daemon behind them: they never draw. A pane that switches to one keeps the
/// tab it showed until the new one draws, or a wall-clock limit this test never reaches (`PanePaintHold`), and a pane
/// never takes a view another pane still keeps painted (`canTakeContent`). A tab that has its frame holds nothing (a
/// web tab holds none; a terminal at an unchanged size holds none): `drawn` ends the hold where such a tab would not
/// have begun one. The third order leaves it: the limit this fix does not lift.
@Suite(.serialized, .closesItsWindows)
@MainActor struct TabDropShowsWithNoFrameBetweenTests {
    nonisolated enum Order: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// The drop's turn as it is: the pane the tab left takes the store's move, then the pane it joins.
        case oldPaneFirst = "the pane the tab left takes the move first"
        /// The drop's turn as it was: only the pane the tab joins takes it; the old pane waits for its next step.
        case newPaneOnly = "only the pane the tab joins takes the move"
        /// The drop's turn as it is, with a next tab in the old pane that has not drawn yet (a terminal at a new size,
        /// a chat page): the old pane keeps the moved tab painted until it does, and the new pane's show waits for it.
        case oldPaneFirstItsNextTabNotDrawn = "the pane the tab left takes the move first, its next tab has not drawn"
        var testDescription: String { rawValue }
    }

    @Test(arguments: Order.allCases)
    func displayFramesBetweenTheDropAndTheNewPanesShow(_ order: Order) throws {
        let rig = try SourcePaneRig.Rig(SourcePaneRig.tree(.moveKeepsTabs, after: false))
        defer { rig.close() }
        let store = rig.services.daemon.store
        let moved = try #require(store.tab(surface: SourcePaneRig.moved)?.id, "SETUP: no moved tab")
        let other = try #require(store.tab(surface: SourcePaneRig.other)?.id, "SETUP: no other tab")
        let left = try #require(rig.content.panes.values.first { $0.pane.handle == SourcePaneRig.pane(1) }, "SETUP: no pane to leave")
        let joined = try #require(rig.content.panes.values.first { $0.pane.handle == SourcePaneRig.pane(2) }, "SETUP: no pane to join")
        // Both tabs of the pane the tab leaves were shown before: its next tab needs no new surface.
        left.applySelection(StripTabID(other))
        rig.settle()
        drawn(left)
        left.applySelection(StripTabID(moved))
        rig.settle()
        drawn(left)
        drawn(joined)
        func state() -> String {
            let last = rig.services.cache.lastPresenter(of: moved) as? PaneController
            return "the pane it left shows \(left.currentTabKey ?? "nothing") (stale strip: \(left.stripIsStale), keeps a view painted: \(left.view.paintHold.kept != nil)); "
                + "the pane it joins shows \(joined.currentTabKey ?? "nothing") (stale strip: \(joined.stripIsStale), selects \(joined.stripModel.selectedID?.rawValue ?? "nothing")); "
                + "the tab's last presenter is \(last === left ? "the pane it left" : last === joined ? "the pane it joins" : "neither")"
        }
        try #require(left.currentTabKey == moved && left.view.hostsContent, "SETUP: the pane to leave does not show the tab: \(state())")
        try #require(rig.services.cache.existingTerminal(other) != nil, "SETUP: its other tab has no surface")
        try #require(joined.currentTabKey != nil && joined.currentTabKey != moved, "SETUP: the pane to join shows no tab of its own: \(state())")
        try #require(left.view.paintHold.kept == nil && joined.view.paintHold.kept == nil, "SETUP: a pane still keeps a view painted: \(state())")

        // The drop's command: the store holds the move.
        store.apply(snapshot: SourcePaneRig.tree(.moveKeepsTabs, after: true))
        // The drop's turn.
        if order != .newPaneOnly { left.syncStripFromStore() }
        if order == .oldPaneFirst { drawn(left) }
        let heldInTheTurn = left.view.paintHold.kept != nil
        joined.syncStripFromStore()
        // Focus selects the dropped tab in its new pane.
        joined.applySelection(StripTabID(moved))

        var frames = 0
        while joined.currentTabKey != moved, frames < 240 {
            frames += 1
            rig.step()
            rig.commit()
            // The old pane's next tab draws: at once where it has its frame, on the third frame where it had none.
            if order != .oldPaneFirstItsNextTabNotDrawn || frames >= 3 { drawn(left) }
        }
        print("drop-show: order=\(order) display_frames_between=\(frames) old_pane_kept_the_tab_painted_in_the_turn=\(heldInTheTurn)")
        try #require(joined.currentTabKey == moved, "the new pane never showed the tab: \(state())")
        switch order {
        case .oldPaneFirst:
            #expect(frames == 0, "the new pane showed the dropped tab \(frames) display frame(s) after the drop's turn: \(state())")
            #expect(left.currentTabKey == other, "after the drop's turn: \(state())")
        case .newPaneOnly:
            // Why the drop pushes the move into the old pane: without it the show is queued. If this turns 0, the
            // queue behind the old pane is gone and the drop's turn need not push the move into the old pane.
            #expect(frames > 0, "the new pane's show is not queued behind the old pane's any more")
        case .oldPaneFirstItsNextTabNotDrawn:
            // The limit of the fix, counted: the show waits for the old pane's next tab to draw. If this turns 0, a
            // pane takes a view another pane still keeps painted, or the old pane holds nothing any more.
            #expect(heldInTheTurn, "the pane the tab left kept nothing painted for a next tab that has not drawn: \(state())")
            #expect(frames > 3, "the new pane showed the tab \(frames) frame(s) after the turn, before the old pane's next tab drew (frame 3)")
        }
    }

    /// `pane`'s shown tab draws its frame: the pane stops keeping the tab before it painted.
    private func drawn(_ pane: PaneController) { pane.view.endPaintHold() }
}
