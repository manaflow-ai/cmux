import AppKit

// THE APP'S ROWS PASS UNDER A HELD DRAG. A change of the rows that nobody in this window asked for waits under a held
// drag (`SidebarListView+HeldDragChange`): the list is not reloaded until the release. The pass that MAKES such a
// change still ran in the carry: at each one (a chat takes a turn: several a second) the app named every listed
// workspace's row again on the main thread, for rows the list then kept back. user, 2026-12-08: "workspace dragging
// while scrolling fast is alright but there are still some lost frames ... we need to make it perfectly smooth."
//
// While a drag holds changes the pass waits too (`SidebarSameTurn`), and runs once at the release, before the drop is
// read: the release shows the change and lands the row as it did. It still runs at once:
// - for a request of the user's made while the drag is held, and in the window's own same-turn sync (a switch, a new
//   workspace);
// - when the store no longer lists a workspace the drag carries (asked by id when the pass begins to wait and at each
//   change of the store's workspaces after it, never by the pass): the pass's change ends the drag, as before;
// - under a drag that holds no change (a tile's, one over the band, one with no base yet), and at the next look of a
//   drag that stops holding while a pass waits (the card goes over the band, the base has to be made again).
// A row patched in place does not come through the pass and shows as before. What the pass sets beside the rows (the
// band's layout, the spaces, a machine's state) waits with them. One thing differs from a change that reached the
// list: a carried GROUP that another client deletes ends its drag at the release, with nothing moved (no lookup is
// made for it). `CMUX_NEXT_SIDEBAR_HELD_DRAG_PASS=0` in the app's environment turns it off.
extension SidebarListView {
    /// Whether the app's rows pass waits now: this list's drag holds a change nobody asked for (`holdsModelChangeNow`),
    /// and the user's last request is from before its lift or too old to count, as `showModelChange` rules.
    var holdsRowsPass: Bool {
        guard heldDrag.isOn, heldDrag.holdsPass, drag != nil, askedBeforeLift || !model.followsUserIntent else { return false }
        return holdsModelChangeNow
    }

    /// At each look of the running drag: a rows pass that waits under it decides again once the drag holds no
    /// change any more (the card went over the band, the drag's base has to be made again).
    func rowsPassFollowsLook() {
        guard heldDrag.passWaits, !holdsRowsPass else { return }
        heldDrag.passWaits = false
        model.heldRowsPass?.wake()
    }

    /// The list's drag changed (a lift, or a drag's end): the model names the list that holds one, and a rows pass
    /// that waited decides again on its own hop (after a cancel, when the cancel's own reload is done).
    func rowsPassFollows(_ drag: Drag?) {
        heldDrag.passWaits = false
        if drag != nil {
            model.draggingList = self
        } else if model.draggingList === self {
            model.draggingList = nil
        }
        model.heldRowsPass?.wake()
    }

    /// At a release, before the drop is read: runs the rows pass that waited under the drag, in this turn. The change
    /// it makes waits under the drag as one that landed in the carry, and the release shows it
    /// (`showChangeHeldUnderDrag`).
    func runHeldRowsPass() {
        guard drag != nil, heldDrag.isOn, heldDrag.holdsPass else { return }
        model.heldRowsPass?.runNow()
    }
}
