import AppKit

/// Model changes nobody in this window asked for show calmly (calm-sidebar-movement, Lawrence
/// 2026-10-20: "my sidebar is moving too much and it shows me the animation when it moves. It
/// distracts me"; plans/cmux-next/sidebar-calm-movement.md).
///
/// - A change that follows this app's user's own request (`SidebarModel.followsUserIntent`: a
///   click, a drag, a menu, the palette, a shortcut) moves rows on the spring, as before.
/// - Any other change (an agent's status or title, a workspace the CLI made, a group an agent
///   fills, another client) takes its place in one step, with no row sliding, opening or closing.
/// - While the pointer is over the rows, such a change waits: rows never jump under the pointer
///   or under a scroll. It shows, still without motion, when the pointer leaves the list, or with
///   the next reload of any kind.
/// - Under a held drag it waits too, until the release (`SidebarListView+HeldDragChange`), and there a request
///   made before the lift does not count as the user's.
extension SidebarListView {
    /// Shows a model change (a structural set, or a row whose new content changes its height).
    /// `animates`: whether the change may animate at all (provisional rows swap in place).
    /// Returns false when the change waits for the pointer to leave.
    @discardableResult
    func showModelChange(animates: Bool) -> Bool {
        let byUser = model.followsUserIntent
        // Under a held drag a request from before its lift does not make the change the user's (`askedBeforeLift`).
        if !byUser || askedBeforeLift, holdsModelChangeNow {
            holdsModelChange = true
            heldDrag.drag = drag // the drag it waits under; none: it waits for the pointer
            return false
        }
        reload(animated: animates && byUser, fromModel: true)
        return true
    }

    /// Shows a change held while the pointer was over the rows, in one step.
    func releaseHeldModelChange() {
        guard holdsModelChange, drag == nil, settling == nil, landing == nil, external == nil else { return }
        reload(animated: false, fromModel: true)
    }

    /// Runs `lift`, a drag's lift of the row `press` went down on (`beginDrag`), after a change that waited for the
    /// pointer has shown, in one step, as it would have when the pointer left. The lift makes its base from the
    /// model's rows, so its first look showed such a change on the drag's spring: every row that had changed its
    /// place slid there through the rows between, under the card. `lift` gets the press on the row where the list
    /// shows it now, at the same place in the row: the card it cuts there is under the pointer at the drag's first
    /// read (`updateDrag`). With no change waiting, and for one that cannot show now, `lift` runs as before.
    func liftAfterChangeThatWaited(_ press: SidebarPress, lift: (SidebarPress) -> Void) {
        abandonSettle() // as the lift does: a drop that still settles and a card that still lands end before the rows are read
        endLanding()
        guard holdsModelChange, drag == nil, let before = displayed.row(for: press.key).map({ frame(for: $0) }) else { return lift(press) }
        let pointer = convert(press.point, to: nil)
        releaseHeldModelChange()
        guard !holdsModelChange, let after = displayed.row(for: press.key).map({ frame(for: $0) }) else { return lift(press) }
        var onRow = press
        onRow.point.x += after.minX - before.minX
        onRow.point.y += after.minY - before.minY
        lift(onRow)
        drag?.lastY = convert(pointer, from: nil).y // the hand did not move: the first read weighs no turn of the card's
    }

    /// Shows a held change once the pointer is over neither the rows nor this list's shown hover card
    /// (it left the list, or the card it rested on hid).
    func releaseHeldModelChangeIfPointerLeft() {
        guard holdsModelChange, !pointerIsOverList(self), !pointerIsOnShownHoverCard else { return }
        releaseHeldModelChange()
    }

    /// The pointer rests on the hover card of one of this list's rows: the card follows its row, so
    /// rows hold still while it is read.
    var pointerIsOnShownHoverCard: Bool { hoverCard.isVisible && hoverCards.pointerIsOnShownCard }

    /// A change waits now: the pointer is over the rows and no drop or landing runs (those reload at
    /// their end, which shows the change), or a drag is held that stands on its own base
    /// (`holdsChange(under:)`: its release shows the change).
    var holdsModelChangeNow: Bool {
        guard window != nil, settling == nil, landing == nil, external == nil, !displayed.rows.isEmpty else { return false }
        if let drag { return holdsChange(under: drag) }
        return pointerIsOverList(self) || pointerIsOnShownHoverCard
    }

    /// The window's pointer is inside the list's visible part, with the list on screen in the active app
    /// (a pointer resting over a background app's window is not the user reading this list).
    var pointerIsOverVisibleRows: Bool {
        guard NSApp?.isActive == true, let window, window.isVisible, !isHiddenOrHasHiddenAncestor else { return false }
        return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
}
