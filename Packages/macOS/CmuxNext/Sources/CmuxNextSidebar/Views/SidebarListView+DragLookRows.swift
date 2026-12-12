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
//
// The lift's own look is the one that brings a page of rows in, and in the frame the card lifts the list under it
// stood empty: each of those rows took its view at no opacity and faded in over the next frames, and a row with no
// view waiting came frames later still. The views that drew that part of the window a frame before are the lifted
// group's own, hidden under the card from the lift on (the card is cut and shows three of them). Each row the
// lift's look brings in now takes one of those, shown as it is, and is whole at once: the list under the card is
// drawn in the frame the card lifts, no view is made for it, and none is shown or hidden for it. The lifted rows
// get views again a frame at a time while the drag is held (`fillDragRows`), under the card.
extension SidebarListViewComponents {
    /// The row views one pass after a committed frame makes for the rows a held drag's look brought in.
    static let lookRowViewsPerFrame = 2

    /// Gives the rows a drag's look brought into the list's window their views (`rows`, top to bottom: none has a
    /// view, none is hidden for the drag). At a group's lift a workspace row takes the view of a lifted row the card
    /// does not show (`liftGivers`), and every row the lift's look draws is whole at once. A workspace row that
    /// finds no view waiting gets none in this pass while a drag is held and frames follow: it waits for them
    /// (`fillDragRows`). Every other row is drawn now.
    func showLookRows(_ rows: [SidebarRow]) {
        let paced = drag != nil && framesFollow()
        let lifts = drag.map { !$0.lookShown } ?? false
        drag?.lookShown = true
        var givers = lifts ? liftGivers() : []
        var waits = false
        for row in paced ? lookOrder(rows) : rows {
            if case .workspace = row.key, !rowPool.parks(row.key), let giver = givers.popLast() {
                showLookRow(row, in: giver, fades: false)
            } else if paced, case .workspace = row.key, !rowPool.waits(for: row.key, rebinding: true) {
                waits = true
            } else {
                showLookRow(row, fades: !lifts)
            }
        }
        guard let drag else { return }
        drag.lookRowsWait = waits
        fillDragRows(drag) // the rows that wait, and the lifted rows whose views went to the rows that came in
    }

    /// The list's own views of a lifted group's rows that its card does not show (the rows past its cut,
    /// `SidebarListLift.content`): each drew, a frame before, part of the window a row the lift brings in now stands
    /// in, and its own row is under the card until the drop. Workspace rows' views that nothing else holds, as the
    /// card asks of a view it takes (`lendRowView`).
    private func liftGivers() -> [WorkspaceRowView] {
        guard let drag, case .group = drag.payload, drag.liftBlock != nil else { return [] }
        return rowViews.compactMap { key, view in
            guard drag.hiddenKeys.contains(key), let view = view as? WorkspaceRowView, view.superview === self, !view.isHidden,
                  inlineRename.session?.key != key, view.closingEnd == nil, fadingRows[ObjectIdentifier(view)] == nil else { return nil }
            return view
        }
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

    /// `row` gets its view, at its slot with nothing running on it: `giver` (a lifted row's view, handed on as it
    /// is with no park between, as a scroll hands on a leaving row's: `scrollView(for:leavers:)`), else a parked
    /// view (its own, else another row's of its kind: it is placed, never moved), a spare, or a new one. The row
    /// fades in there; with `fades` off it is whole at once.
    private func showLookRow(_ row: SidebarRow, in giver: WorkspaceRowView? = nil, fades: Bool = true) {
        let target = drawnFrame(for: row)
        let view: SidebarRowView
        if let giver {
            // The lifted row has no view of the list's now, as a row whose view the card took: it is owed one.
            rowViews[giver.key] = nil
            drag?.liftBlock?.owed.append(giver.key)
            release(giver)
            giver.prepareForReuse(key: row.key)
            wire(giver, key: row.key)
            view = giver
        } else {
            view = dequeue(row.key, rebinding: true)
        }
        view.targetSize = target.size
        configure(view, row: row, animated: false)
        view.layer?.removeAllAnimations()
        Motion.withoutAnimation {
            view.frame = target
            view.alphaValue = fades ? 0 : 1
        }
        if view.superview !== self { addSubview(view, positioned: .above, relativeTo: decorations) } // a parked view is still here
        rowViews[row.key] = view
        if fades { SidebarDragSpring.fade(view, to: 1) }
    }
}
