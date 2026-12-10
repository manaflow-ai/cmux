extension TabStripModel {
    /// The tab a new tab placed right after `anchor` goes after once `anchor` left while the tab was made
    /// (Leo 2026-11-05: "if something is optimistic, then we should be able to follow along"): the nearest tab
    /// left of `anchor` that is in `staying`, in the strip's order (or, once the strip no longer shows `anchor`,
    /// left of the new tab, shown as any of `newTab`), else in `opened`, the pane's order when the open began
    /// (an open with no stand-in shows nothing to rebase on). The new tab stays where it shows, as an editor's
    /// insert stays put when the character before it is deleted. Nil (the first unpinned slot) when none is.
    public func anchor(replacing anchor: TabID, newTab: Set<TabID>, staying: Set<TabID>, opened: [TabID] = []) -> TabID? {
        let shown = orderedTabs.map(\.id)
        if let index = shown.firstIndex(of: anchor) ?? shown.firstIndex(where: newTab.contains) {
            return shown[..<index].last { staying.contains($0) }
        }
        guard let index = opened.firstIndex(of: anchor) else { return nil }
        return opened[..<index].last { staying.contains($0) }
    }
}

extension Array where Element == TabItem {
    /// These tabs with new tab `item` in the slot it will live in, shown there while it is made: right after the tab group
    /// of `anchor`; right after `anchor` itself when it takes the slot of a page it replaces (`inPagesSlot`) or joins
    /// `anchor`'s group (`joining`: a duplicate, which takes that group too). Never among the pinned tabs, except in a
    /// page's slot. With no `anchor` among them: first after the pinned tabs.
    ///
    /// `rejoining`: the group the tab was in when it closed (a reopened tab; the daemon lists it with no group and
    /// puts it back in a later change). Until its own record names another group it shows in that group when its
    /// slot is beside a member: right after `anchor` when `anchor` is one, and before the group's first tab when
    /// the slot is that tab's, so the group's chip stays before it. As a tab of no group there it stood before the
    /// chip, and the chip crossed it once the daemon said the group.
    public func placing(_ item: TabItem, after anchor: TabID?, inPagesSlot: Bool, joining: Bool, rejoining: TabGroupID? = nil) -> [TabItem] {
        var tabs = self, placed = item, slot = prefix(while: { $0.isPinned }).count
        let own = (item.groupID == nil || item.groupID == rejoining) && !item.isPinned && !inPagesSlot ? rejoining : nil
        if let anchor, var index = firstIndex(where: { $0.id == anchor }) {
            let joining = joining || (own != nil && self[index].groupID == own && !self[index].isPinned)
            if joining, let group = self[index].groupID { placed.groupID = group }
            while !inPagesSlot, !joining, let group = self[index].groupID, index + 1 < count, self[index + 1].groupID == group { index += 1 }
            slot = inPagesSlot ? index + 1 : Swift.max(index + 1, slot)
        }
        if let own, placed.groupID == nil, slot < count, self[slot].groupID == own, !self[slot].isPinned { placed.groupID = own }
        tabs.insert(placed, at: slot)
        return tabs
    }
}
