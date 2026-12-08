import CoreGraphics

// A GROUP DROPPED BESIDE A BAND'S ITEMS: a dragged group's slots are the places between the top-level blocks of its
// drag's base, and each slot asks for the drop right after the block above it, else right before the block below
// it. A band's items (the pinned workspaces) are one block row, and that row took no drop on either side: a pinned
// group could not go above the pinned workspaces, and "a pinned group dropped among pinned workspaces flies back"
// (Aziz 2026-12-07). The row's sides are now its first and its last item. With the band cut into the runs between
// its groups (`SidebarBandRuns`) every run is such a row, so the group lands beside any of them.
extension SidebarGroupDrag {
    /// Where a group dropped right before (or after) `block` goes: the node index it takes in the block's section and
    /// the document slot the drop is asked about (`SidebarDocDragGeometry.beside`). Nil where no drop is.
    ///
    /// - Parameters:
    ///   - doc: The list's document half; without one a row's side has no slot and the model's reorder takes the index.
    ///   - blockItems: The slot keys of a block row's items in the block's own order, by the row's index in the base.
    @MainActor static func side(beside block: SidebarGroupDragPlan.Block, after: Bool, doc: SidebarDocDrag?,
                                blockItems: (Int) -> [String]) -> (index: Int, key: String?)? {
        let head = block.head
        switch head.key {
        case .section, .emptySection:
            guard after else { return nil } // before a section's header is after the block above it
            return (0, doc?.section(head.section))
        case .group, .workspace, .item:
            return (after ? block.nextIndex : head.siblingIndex, doc?.item(head.key))
        case .block:
            // The block is no node of its section: either side of it is the node its row sits before
            // (`SidebarLayout.make` gives a run's row that index; the leading block sits before the first node).
            let items = blockItems(block.row)
            guard let key = after ? items.last : items.first else { return nil }
            return (head.siblingIndex, key)
        default:
            return nil
        }
    }
}
