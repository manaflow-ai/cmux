import AppKit
import CmuxNextDesign

/// The times a tab strip does not follow its model at once, and the one sync it owes for them.
///
/// - Out of sight (a parked workspace's strip, a hidden screen bar): the strip lays nothing out and animates nothing,
///   and syncs once to the final state when it shows.
/// - Its pane leaves: a close took the strip's last tabs out of its model, and the pane still shows until the layout's
///   next frame hides it. The strip keeps the tabs it shows, so the tab and its pane go in one frame. Without this the
///   pane showed for a frame with an empty tab bar. When the pane shows again (a refused close) the strip syncs once.
/// - Its pane's new selection waits for its content (a cold tab: its surface or page is made at a later display
///   frame, within the one-new-surface budget). The strip keeps what it shows until the pane installs that content,
///   and both commit in one transaction: a new tab's cell and its content appear in the same frame, and a selection
///   never shows on the strip over another tab's content. The model changes at once (keys act on the new tab); only
///   the picture waits. One release for any number of holds: the pane shows only the selection it has at that frame.
@MainActor
final class TabStripSyncHold {
    /// The model changed while the strip was out of sight.
    private var changedOutOfSight = false
    /// The strip kept the tabs of a pane that leaves, while its model had none.
    private var keptTabsOfLeavingPane = false
    /// The pane's selection waits for its content (`TabStripView.holdUntilContentShows()`); the pane's show of it ends this.
    private var waitsForContent = false
    /// How many times a selection asked to wait for its content: a hold that began after the last ask knows that no
    /// newer selection waits (``waitsForNewerContent(since:)``).
    private(set) var contentAsks: UInt64 = 0

    /// The pane's selection shows at a later frame: the strip keeps what it shows until then.
    func holdForContent() { waitsForContent = true; contentAsks &+= 1 }

    /// A selection newer than ask `since` waits for its content (a cold Cmd-T after the one a paint hold waits for).
    func waitsForNewerContent(since: UInt64) -> Bool { waitsForContent && contentAsks != since }

    /// The pane shows its selection's content in this turn: the strip may sync with it.
    func endContentHold() { waitsForContent = false }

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
        let model = strip.model
        guard model.tabs.isEmpty, !strip.cells.isEmpty, atRest(), model.departures.isDisjoint(with: strip.cells.keys),
              strip.isInALeavingPane else { return waitsForContent }
        keptTabsOfLeavingPane = true
        return true
    }

    /// Whether the strip owes a sync now that it shows. The hold ends: a strip shown again takes its model's final
    /// state at once, and its pane shows its selection then too (its apply or the presentation scheduler).
    func takeOwedSync() -> Bool {
        let owed = changedOutOfSight || keptTabsOfLeavingPane || waitsForContent
        changedOutOfSight = false
        keptTabsOfLeavingPane = false
        waitsForContent = false
        return owed
    }
}
