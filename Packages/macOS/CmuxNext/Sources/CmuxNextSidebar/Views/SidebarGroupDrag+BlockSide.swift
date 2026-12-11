import CoreGraphics

// A GROUP DROPPED BESIDE A BAND'S ITEMS: a dragged group's slots are the places between the top-level blocks of its
// drag's base, and each slot asks for the drop right after the block above it, else right before the block below
// it. A band's items (the pinned workspaces) are one block row, and that row took no drop on either side: a pinned
// group could not go above the pinned workspaces, and "a pinned group dropped among pinned workspaces flies back"
// (Aziz 2026-12-07). The row's sides are now its first and its last item. With the band cut into the runs between
// its groups (`SidebarBandRuns`) every run is such a row, so the group lands beside any of them.
//
// A titled section's block draws the section's header above its items, and a header is no item (`itemKeys`). A
// block that draws its header and nothing else (an empty titled section) has no side: the group goes into it
// through the section's empty zone, which opens when the pointer reaches the title (`SidebarEmptyZones`). Taking the
// header as the block's first item gave that block a place above its title: the card stood there, the title moved
// down under the pointer and the zone opened and shut. A titled block with items keeps both sides: before its first
// item (the card stands above the title and the group lands first under it) and after its last.
extension SidebarGroupDrag {
    /// The slot keys of a block row's items among `slots` (the row's own slots, in the block's order). The slot of
    /// the section's header, which a titled section's block draws first, and of its empty drop zone are no items.
    @MainActor static func itemKeys(of slots: [SidebarDragGeometry.Slot]) -> [String] {
        slots.filter { $0.kind != .section }.map(\.key)
    }

    /// Where a group dropped right before (or after) `block` goes: the node index it takes in the block's section and
    /// the document slot the drop is asked about (`SidebarDocDragGeometry.beside`). Nil where no drop is.
    ///
    /// - Parameters:
    ///   - doc: The list's document half; without one a row's side has no slot and the model's reorder takes the index.
    ///   - blockItems: The slot keys of a block row's items in the block's own order, by the row's index in the base
    ///     (``itemKeys(of:)``: its section's header is none of them).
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
