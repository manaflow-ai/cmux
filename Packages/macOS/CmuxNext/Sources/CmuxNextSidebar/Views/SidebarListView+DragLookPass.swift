import AppKit

// User, 2026-12-08: "workpacse group drags feel faster but coudl still use a lto more imporvement, also an open
// wrokpascse group (Espeically a large one) takes considerably logner fo rintial darg movement". Every row of a lifted
// group stands in the card's gap, so the list's window reaches all of them: the drag's look visited each one at the
// lift and again at every slot the card took, and read its frame, although a row under the card that has no view
// gets none and moves nothing. A row's frame reads the row geometry (the list's inset and indent, derived from the
// design's values at every read) unless a pass over many rows has read it once (`withRowGeometry`). Neither the lift
// nor the look was such a pass: an open group of 1,000 read it 1,000 times for its card's rows, 1,000 times for the
// lift's look and 1,000 times at each slot after, a closed one a few dozen times.
//
// A look now visits the rows that have a view and the rows the window reaches that the drag does not hide, and the
// lift (`beginDrag`) and every look (`showDragLayout`) are one pass each: the geometry is read once in each, whatever
// the group holds (`SidebarOpenGroupDragPassTests`).
extension SidebarListViewComponents {
    /// The rows a drag look moves, in layout order: the rows with a view and the rows the realization rect reaches
    /// (found from the rows at or above its top: the rows are in y order and do not overlap) that the drag does not
    /// hide. The other rows have no view and get none, so a retarget costs the rows on screen, not every row the
    /// list holds and not every row the card carries.
    func dragLookRows(_ layout: SidebarLayout, realize: NSRect) -> [Int] {
        var rows = Set(rowViews.keys.compactMap { layout.position(of: $0) })
        if !realize.isNull {
            var i = layout.lastIndex(startingAtOrBefore: realize.minY) ?? 0
            while i < layout.rows.count, layout.resolvedRow(at: i).y < realize.maxY {
                // A hidden row that has a view is in `rows` already. One with no view gets none in a look (it is
                // under the card until the drop, whose reload draws it) and has nothing to move.
                if !suppressed.contains(layout.rows[i].key) { rows.insert(i) }
                i += 1
            }
        }
        return rows.sorted()
    }
}
