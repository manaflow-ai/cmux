import AppKit
import CmuxNextDesign

// User 2026-12-08: "an open wrokpascse group (Espeically a large one) takes considerably logner fo rintial darg
// movement". A lifted group's card is cut to its header and three rows, so the rows under a tall group come into the
// window in the lift's own turn, and the drag's look made a row view for each that found none waiting: a page of
// them for a group as tall as the window, in the turn the card should start to move in. Making a row view is the
// cost (its subviews, its first layout and its first drawing).
//
// A held drag's look now makes no workspace row view in the pointer's turn. A row that finds a view waiting (its
// own parked one, another parked row's of its kind, a spare) takes it at once, as before. The rows that find none
// get theirs after the frames that follow, `lookRowViewsPerFrame` a frame, the ones on screen first; each fades in
// at its slot, as it did. Where no frame follows (no event loop runs), and for a look no drag holds, every row gets
// its view in the pass, as before.
extension SidebarListViewComponents {
    /// The row views one pass after a committed frame makes for the rows a held drag's look brought in.
    static let lookRowViewsPerFrame = 2

    /// Gives the rows a drag's look brought into the list's window their views (`rows`, top to bottom: none has a
    /// view, none is hidden for the drag). A workspace row that finds no view waiting gets none in this pass while a
    /// drag is held and frames follow: it waits for them (`fillDragRows`). Every other row is drawn now.
    func showLookRows(_ rows: [SidebarRow]) {
        let paced = drag != nil && framesFollow()
        var waits = false
        for row in paced ? lookOrder(rows) : rows {
            if paced, case .workspace = row.key, !rowPool.waits(for: row.key, rebinding: true) {
                waits = true
            } else {
                showLookRow(row)
            }
        }
        guard let drag else { return }
        drag.lookRowsWait = waits
        if waits { fillDragRows(drag) }
    }

    /// One pass after a committed frame of held drag `drag`: the rows of its look that the list's window holds and
    /// that have no view get theirs, every one that finds a view waiting and `lookRowViewsPerFrame` that find none.
    /// The rest wait for the next frame. A scroll or a reload in between draws the rows it reaches itself.
    func fillLookRows(_ drag: Drag) {
        let realize = realizationRect()
        var (made, waits, shown) = (0, false, false)
        withRowGeometry {
            guard !realize.isNull else { return }
            let rows = displayed.rowIndices(from: realize.minY, to: realize.maxY).map { displayed.rows[$0] }.filter { row in
                rowViews[row.key] == nil && !suppressed.contains(row.key) && !ridesUnderCard(row.key)
                    && drawnFrame(for: row).intersects(realize)
            }
            for row in lookOrder(rows) {
                if case .workspace = row.key, !rowPool.waits(for: row.key, rebinding: true) {
                    guard made < Self.lookRowViewsPerFrame else {
                        waits = true
                        continue
                    }
                    made += 1
                }
                showLookRow(row)
                shown = true
            }
        }
        drag.lookRowsWait = waits
        if shown { updateVeiledRows() } // a row under the stuck header is covered as the rows around it are
    }

    /// `rows` (top to bottom) in the order they get their views: the ones on screen first, from the bottom up (a
    /// cut card uncovers the window from its bottom), then the ones past the window's edges.
    private func lookOrder(_ rows: [SidebarRow]) -> [SidebarRow] {
        let visible = visibleRect
        var (onScreen, past): ([SidebarRow], [SidebarRow]) = ([], [])
        for row in rows {
            if drawnFrame(for: row).intersects(visible) { onScreen.append(row) } else { past.append(row) }
        }
        onScreen.reverse()
        return onScreen + past
    }

    /// `row` gets its view, at its slot with nothing running on it, and fades in there: a parked view (its own,
    /// else another row's of its kind: it is placed, never moved), a spare, or a new one.
    private func showLookRow(_ row: SidebarRow) {
        let target = drawnFrame(for: row)
        let view = dequeue(row.key, rebinding: true)
        view.targetSize = target.size
        configure(view, row: row, animated: false)
        view.layer?.removeAllAnimations()
        Motion.withoutAnimation {
            view.frame = target
            view.alphaValue = 0
        }
        if view.superview !== self { addSubview(view, positioned: .above, relativeTo: decorations) } // a parked view is still here
        rowViews[row.key] = view
        SidebarDragSpring.fade(view, to: 1)
    }
}
