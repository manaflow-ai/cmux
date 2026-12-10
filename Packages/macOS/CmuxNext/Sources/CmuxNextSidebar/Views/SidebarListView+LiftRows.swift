import AppKit
import CmuxNextDesign

// User 2026-12-08: "btw workpacse group drags feel faster but coudl still use a lto more imporvement, also an open
// wrokpascse group (Espeically a large one) takes considerably logner fo rintial darg movement". An open group's
// card (cut to the rows on screen the day before) still made a row view of its own for every row of
// the group the list's window showed, in the lift's turn, while the list kept its own views of the same rows hidden
// under the card: 18 row views made for a group of 20 in a 640 pt window, one for a closed group. Making a row view
// is the cost (its subviews, its first layout and its first drawing); a view that already draws the row costs none.
//
// The card now carries the list's own views of the rows it shows at the lift: they draw those rows already, and the
// list hides them for the drag anyway. The list gets a view of its own for each again, one per committed frame while
// the drag is held (as a spare row is made, `SidebarListView+SpareRow`), hidden under the card as before, so a drop
// or a cancel finds its rows' views and makes none in its turn.
extension SidebarListViewComponents {
    /// The list's own view of `row`, taken out of the list for a lifted group's card, as it draws the row now; nil
    /// when the list has none to give: the row has no view, or its view is held by something that follows it (the
    /// stuck header, a rename in place, the group editor, a close or a fade that still runs). The view leaves
    /// `rowViews`: the list draws no view of the row until it gets one again (`fillDragRows`, a reload).
    func lendRowView(_ row: SidebarRow) -> SidebarRowView? {
        guard let view = rowViews[row.key], view.superview === self, !view.isHidden, !(view is SidebarBlockRowView),
              row.key != stuckHeader?.key, inlineRename.session?.key != row.key,
              row.key != groupEditor.shownGroup.map(SidebarRowKey.group), view.closingEnd == nil,
              fadingRows[ObjectIdentifier(view)] == nil else { return nil }
        rowViews[row.key] = nil
        // As a view that leaves the list (`recycle`): no completion of a move it left may reach it, and nothing the
        // list set on it for its place in the list rides on the card.
        view.reuseGeneration &+= 1
        view.clearFoldClip()
        view.clearPassClip()
        view.layer?.zPosition = 0
        view.isVeiled = false
        if view.key == hoveredKey {
            hoveredKey = nil
            view.clearHoverImmediately()
        }
        // At rest, whole, where it draws the row: a move or a fade still running on it (a fold that just opened the
        // group, an earlier drag's spring) does not go on on the card.
        view.layer?.removeAllAnimations()
        Motion.withoutAnimation {
            view.frame = frame(for: row)
            view.alphaValue = 1
            view.clipsToBounds = false
        }
        return view
    }

    /// Whether `key` is a row of the drag whose look the list shows (held, or dropped and not yet in the model). Such
    /// a row with no view in the list gets none from a scroll (`realizeVisibleRowsNow`) or a reload (`apply`), as in
    /// the drag's look (`showDragLayout`): it is under the card until the model shows the drop, and that reload draws
    /// it. A tall group's rows all stand in the card's gap, so a scroll or a change of the model under a held group
    /// made a view for every member in one turn (78 for a group of 100 on a built app, 2026-12-08).
    func ridesUnderCard(_ key: SidebarRowKey) -> Bool {
        shownDrag?.hiddenKeys.contains(key) == true
    }

    /// Whether rows of held drag `drag` wait for a view its passes give them (`fillDragRows`): a row its look brought
    /// in, a lifted row whose view the list gave away (`SidebarLiftBlockView.owed`), a row of the card past its cut
    /// that a landing in this window can show.
    func dragRowsWait(_ drag: Drag) -> Bool {
        if drag.lookRowsWait { return true }
        guard let block = drag.liftBlock else { return false }
        return !block.owed.isEmpty || block.waits(above: SidebarListLift.landingDepth(self))
    }

    /// Gives a held drag's rows the views they wait for, after each committed frame while the drag is held: first the
    /// rows its look brought into the window (`lookRowsWait`, `fillLookRows`), then the card's rows past its cut
    /// (`showCardRows`), then the lifted rows whose own views the list gave away (`SidebarLiftBlockView.owed`), one a
    /// frame, so no pass makes more row views than a frame has time for. None of the last two kinds can be seen
    /// while the drag is held; the card's come first because its landing shows them in the turn the pointer lets
    /// go, and the lifted rows' own are for the reload that follows the drop. The spares wait meanwhile
    /// (`wantsSpareRow`) and go on when the last row has its view, or the drag has ended.
    func fillDragRows(_ drag: Drag) {
        guard !drag.fillScheduled, dragRowsWait(drag) else { return }
        drag.fillScheduled = true
        afterFrameCommit { [weak self, weak drag] in
            guard let self else { return }
            defer { self.scheduleSpareRow() }
            guard let drag else { return }
            drag.fillScheduled = false
            // The drag ended: its drop's reload draws the rows that still have no view.
            guard self.drag === drag else { return }
            if drag.lookRowsWait {
                self.fillLookRows(drag)
            } else if let block = drag.liftBlock {
                if !self.showCardRows(block) { self.refillLiftRow(block) }
            }
            self.fillDragRows(drag)
        }
    }

    /// The rows a frame gives a held group's card while parked row views wait for them: such a row takes its view,
    /// it makes none.
    static let cardRowsPerFrame = 4

    /// One frame's rows of the card past its cut, ahead of its landing: one, and up to `cardRowsPerFrame` while
    /// parked workspace row views wait (a row then takes one and makes none), so a card whose rows wait in the pool
    /// has them a few frames after its lift and a drop soon after it makes no row view. False when no row of the
    /// card waits.
    private func showCardRows(_ block: SidebarLiftBlockView) -> Bool {
        let depth = SidebarListLift.landingDepth(self)
        guard block.showNext(above: depth) else { return false }
        var shown = 1
        while shown < Self.cardRowsPerFrame, rowPool.parkedWorkspaceRows > 0, block.showNext(above: depth) { shown += 1 }
        return true
    }

    /// A landed drag's card leaves the list, and the row views a group's card got for its rows park, as a row view
    /// that leaves the list does (`recycle`). They went with the card before: every drag of an open group then
    /// made a window of row views again while it was held, a frame at a time, and a drop sooner than that made the
    /// rest in its own turn. The next card takes them (`SidebarListLift.content`), as do the rows a lift brings in.
    func removeCard(_ drag: Drag) {
        drag.lift.removeFromSuperview()
        for view in drag.liftBlock?.takeRowViews() ?? [] {
            view.reuseGeneration &+= 1 // as a view that leaves the list: nothing it left may reach it
            view.removeFromSuperview()
            view.autoresizingMask = [] // the card's; the list places its rows itself
            for evicted in rowPool.put(view) where evicted.superview === self { evicted.removeFromSuperview() }
        }
    }

    /// One owed row gets its view, hidden where the drag's look holds the row (under the card): a parked view
    /// when the list has one of the row's kind (it is placed, never moved: `dequeue`), else a spare, else a new
    /// one. A row the look no longer holds, or holds outside the rows the list realizes, gets none: the drop's
    /// reload draws it.
    private func refillLiftRow(_ block: SidebarLiftBlockView) {
        let realize = realizationRect()
        while !block.owed.isEmpty {
            let key = block.owed.removeFirst()
            guard rowViews[key] == nil, suppressed.contains(key), let row = displayed.row(for: key) else { continue }
            let target = drawnFrame(for: row)
            guard target.intersects(realize) else { continue }
            let view = dequeue(key, rebinding: true)
            view.targetSize = target.size
            configure(view, row: row, animated: false)
            view.layer?.removeAllAnimations()
            Motion.withoutAnimation {
                view.frame = target
                view.alphaValue = 0
            }
            if view.superview !== self { addSubview(view, positioned: .above, relativeTo: decorations) } // a spare is still here
            rowViews[key] = view
            return
        }
    }
}
