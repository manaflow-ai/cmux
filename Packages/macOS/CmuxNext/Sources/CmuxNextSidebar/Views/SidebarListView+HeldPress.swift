import AppKit

// A tile's drag (a pinned workspace, a link, the Chief) is the list's one drag, but its pointer events are the tile's:
// AppKit sends a press's drags and its release to the view that took the press, and the tile hands each one on
// (`SidebarRegionView.dragMoved` to `dragTile` to `updateDrag`, which places the card under the pointer; its mouse-up
// to `finishDrag`). The region keeps that tile's view for the press (`docPressedItem`), but the block row around the
// region could still leave. A tile alone in its block (the only pinned workspace, or one alone in a run between two
// pinned groups, `SidebarBandRuns`) leaves the block empty when it lifts, so its row leaves the look and fades
// (`showDragLook`). Any reload under the drag (a chat's turn changes a row) then recycled that row: hidden, and AppKit
// sends a hidden view no events. No move reached the list again, so the card stood where the last one left it while
// the pointer went on, and the release ended the gesture as a cancel: the drop was lost too. A long list that
// scrolled the tile's block out of reach under the drag pruned the row the same way.
//
// User report, 2026-12-08: a pinned workspace's card sometimes stopped following the pointer partway through a drag.
//
// While a tile's drag is held, the row that owns its press is never recycled, hidden or pooled: it stays in the list,
// faded while the look leaves it out, as a quiet list already kept it. The drag's end is a reload with no drag held,
// which treats the row as any other. A list row's and a group's press is the list's own (`SidebarListView+Mouse`),
// and the list is never recycled: only a tile's press can lose its view.
extension SidebarListViewComponents {
    /// Whether `view` is the block row whose tile holds the press of the tile drag held now.
    func ownsHeldPress(_ view: SidebarRowView) -> Bool {
        guard let region = drag?.tileRegion else { return false }
        return (view as? SidebarBlockRowView)?.region === region
    }

    /// `recycle`'s answer for the row that owns the held press: it stays in the window and stands for its key again,
    /// faded while the layout leaves it out (true). False for any other row, and when another view took the row's key
    /// meanwhile: that one is drawn, so this one goes.
    func keepsHeldPress(_ view: SidebarRowView) -> Bool {
        guard ownsHeldPress(view), view.superview === self else { return false }
        if let standing = rowViews[view.key] {
            if standing !== view { return false }
        } else {
            rowViews[view.key] = view
        }
        if displayed.row(for: view.key) == nil { SidebarDragSpring.fade(view, to: 0) }
        return true
    }
}
