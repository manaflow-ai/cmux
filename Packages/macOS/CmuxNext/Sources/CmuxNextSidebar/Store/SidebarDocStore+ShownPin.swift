extension SidebarDocStore {
    /// Whether item `id` reads as pinned (Pin/Unpin labels, the row's hover pin, the list's pin flights), as
    /// `SidebarDocRecords.isPinned` reads it, but for a group member from the document as shown: the person's pending
    /// Pin or Unpin included. The confirmed records keep a member's old pin until the daemon's batch comes back, and a
    /// just-unpinned member read pinned there while its rows were listed at their new place: the list took that for half
    /// of a pin to the Pinned band and held the move (`SidebarListView.holdsHalfPin`). A top-level item keeps the records.
    public func showsPinned(item id: String) -> Bool {
        guard records.items[id]?.parent != nil, let shown else { return records.isPinned(item: id) }
        return shown.pinnedInGroup.contains(id)
    }
}
