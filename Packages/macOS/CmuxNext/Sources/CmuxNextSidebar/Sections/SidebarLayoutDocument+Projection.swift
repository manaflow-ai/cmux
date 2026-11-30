extension SidebarLayoutDocument {
    /// Convert an insertion slot in the visible layout to the saved layout.
    /// Moves exclude their own item; drop-to-pin insertions exclude nothing.
    /// Hidden rows stay saved while the insertion follows a visible neighbour
    /// (Rust `stored_insertion_index`).
    public func storedInsertionIndex(_ index: Int, in sectionID: LayoutSectionID,
                                     from projected: SidebarLayoutDocument, excluding id: LayoutItemID? = nil) -> Int {
        SidebarLayoutReducer.plan(.storedIndex(stored: self, projected: projected, sectionID, index, excluding: id)).index ?? index
    }
}
