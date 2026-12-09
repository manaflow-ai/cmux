import AppKit
import CmuxNextDesign

/// The times a tab strip does not follow its model at once, and the one sync it owes for them.
///
/// - Out of sight (a parked workspace's strip, a hidden screen bar): the strip lays nothing out and animates nothing,
///   and syncs once to the final state when it shows.
/// - Its pane leaves: a close took the strip's last tabs out of its model, and the pane still shows until the layout's
///   next frame hides it. The strip keeps the tabs it shows, so the tab and its pane go in one frame. Without this the
///   pane showed for a frame with an empty tab bar. When the pane shows again (a refused close) the strip syncs once.
/// - Its pane holds the row (``holdRow()``): a drop on a pane's edge took the shown tab to a pane that the
///   layout has not placed yet. The view of that tab stays in this pane until the pass that places the new one, and so
///   does the row: without this the row showed the next tab selected over the old tab's content for the frames
///   between. The pane releases the row in that pass (``releaseRow(of:)``), which syncs it once.
@MainActor
public final class TabStripSyncHold {
    /// The model changed while the strip was out of sight.
    private var changedOutOfSight = false
    /// The strip kept the tabs of a pane that leaves, while its model had none.
    private var keptTabsOfLeavingPane = false
    /// The strip keeps the row it shows whatever its model takes, until ``releaseRow(of:)``: the pane a drop took the
    /// shown tab from keeps that tab's view until the pass that shows the drop's new pane, and its tab row with it.
    public private(set) var holdsRow = false

    /// Whether `strip` leaves its model's change for later, now. `atRest`: whether no gesture, drop or order override
    /// is in flight on the strip; read only for a strip that shows tabs while its model has none.
    ///
    /// A tab that left by a move to another pane shows there (`TabStripModel.departures`): a strip that shows such a
    /// tab keeps nothing, and neither does a strip in a gesture.
    func holds(_ strip: TabStripView, atRest: @autoclosure () -> Bool) -> Bool {
        if strip.window != nil, !strip.isShownInWindow {
            changedOutOfSight = true
            return true
        }
        if holdsRow { return true }
        let model = strip.model
        guard model.tabs.isEmpty, !strip.cells.isEmpty, atRest(), model.departures.isDisjoint(with: strip.cells.keys),
              strip.isInALeavingPane else { return false }
        keptTabsOfLeavingPane = true
        return true
    }

    /// Whether the strip owes a sync now that it shows. The hold ends.
    func takeOwedSync() -> Bool {
        let owed = changedOutOfSight || keptTabsOfLeavingPane
        changedOutOfSight = false
        keptTabsOfLeavingPane = false
        return owed
    }

    /// The strip keeps the row it shows from here. Set by the strip's pane, which releases it in the pass above.
    public func holdRow() { holdsRow = true }

    /// The row of `strip`, whose hold this is, follows its model again, now: the one sync it owes.
    public func releaseRow(of strip: TabStripView) {
        guard holdsRow else { return }
        holdsRow = false
        strip.syncFromModel()
    }
}
