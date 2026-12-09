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
    /// `rowViews`: the list draws no view of the row until it gets one again (`refillLiftRows`, a reload).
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

    /// Gives the list a view of its own for the rows `drag`'s card took (`SidebarLiftBlockView.owed`): one after
    /// each committed frame while the drag is held, so no pass makes more than one row view. The spares wait
    /// meanwhile (`wantsSpareRow`) and go on when the last owed row has its view, or the drag has ended.
    func refillLiftRows(_ drag: Drag) {
        guard let block = drag.liftBlock, !block.owed.isEmpty, !block.refillScheduled else { return }
        block.refillScheduled = true
        afterFrameCommit { [weak self, weak drag] in
            guard let self else { return }
            defer { self.scheduleSpareRow() }
            guard let drag, let block = drag.liftBlock else { return }
            block.refillScheduled = false
            // The drag ended: its drop's reload draws the rows that still have no view.
            guard self.drag === drag else { return }
            self.refillLiftRow(block)
            self.refillLiftRows(drag)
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
