import CoreGraphics

// A group drag's base is the list without the dragged group (`SidebarListView+GroupDrag`). `make` laid every row of
// the list out again for it at each lift: 2,349 rows for a group of 5 in a list of 2,356 (user, 2026-12-08: "an open
// wrokpascse group (Espeically a large one) takes considerably logner fo rintial darg movement"). The list already
// shows those rows, so the base is the shown layout with the group's rows taken out: the lift lays out no row.
nonisolated extension SidebarLayout {
    /// This layout without `group`'s rows, as `make(sections:metrics:options:)` lays `sections` out with `group`
    /// excluded (`SidebarLayoutOptions.excludedGroup`): the group's rows (its header or the one row it draws as, its
    /// members, its folds, its subgroups and theirs) leave, the rows after them move up by their slots (one vector
    /// add of their y), and its section's other rows and header count the nodes that left. The cost is a copy of the
    /// row values, the group's rows and one pass over its section's; no row is laid out again, no row's content is
    /// made and no rule is asked.
    ///
    /// This layout must be the full layout of `sections` under `o`, with no group excluded and no gap. Nil when the
    /// rows cannot be taken out as `make` would lay the list out, which the caller then does: a filter, Group by
    /// Status or Folder, Projects and Recents, a row limit, a band whose groups sit between its items (a run follows
    /// the group before it), a section the group leaves with no row, or a subgroup that does not follow its group.
    ///
    /// - Parameters:
    ///   - group: The group a drag lifts.
    ///   - head: The row that is the group's on screen: its header, or the one row it draws as (`standsForGroup`).
    ///   - sections: The sections this layout was made from.
    ///   - o: The options this layout was made with.
    func lifting(_ group: GroupID, headed head: SidebarRowKey, from sections: [SidebarSection], options o: SidebarLayoutOptions) -> SidebarLayout? {
        guard o.excludedGroup == nil, o.gap == nil, gapY == nil, o.filterMatches == nil, o.rowLimit == 0, !o.hidesWorkspaces,
              !o.grouping.byStatus, !o.grouping.groupsByFolder, !Self.drawsRecents(o),
              let start = position(of: head), rows[start].group == group, rows[start].key == .group(group) || rows[start].standsForGroup,
              let section = sections.first(where: { $0.id == rows[start].section }) else { return nil }
        if case let .custom(band) = section.kind, o.blockRuns[band.id]?.isEmpty == false { return nil }
        // The groups `make` hides with it: its subgroups and theirs, each listed after its parent. Only when they are
        // the nodes right after it are their rows the rows right after its own.
        let isGroup = { (node: SidebarNode) -> Bool in if case let .group(listed) = node { listed.id == group } else { false } }
        guard let node = section.nodes.firstIndex(where: isGroup) else { return nil }
        var lifted: Set<GroupID> = [group]
        for (index, listed) in section.nodes.enumerated().dropFirst(node + 1) {
            guard case let .group(child) = listed, let parent = child.parent, lifted.contains(parent) else { continue }
            guard index == node + lifted.count else { return nil }
            lifted.insert(child.id)
        }
        var end = start + 1
        while end < rows.count, let owner = rows[end].group, lifted.contains(owner) { end += 1 }
        // Each lifted group that draws is one node fewer for the rows after it: they are numbered in a row from the
        // group's own node.
        let first = rows[start].parentIndex ?? rows[start].siblingIndex
        var nodes = 0, slots: CGFloat = 0
        for row in rows[start..<end] {
            slots += row.height + rowSpacing
            var heads = row.standsForGroup
            if case .group = row.key { heads = true }
            guard heads else { continue }
            guard (row.parentIndex ?? row.siblingIndex) == first + nodes else { return nil }
            nodes += 1
        }
        // The section keeps a node whose row stands right above or right under the group's: with none it may list
        // nothing, and `make` then draws it another way (no header, a drop row, another gap to the next section).
        let home = section.id
        func keepsNode(_ row: SidebarRow) -> Bool {
            guard row.section == home else { return false }
            switch row.key {
            case .workspace, .item, .group, .emptyGroup, .doneFold, .showMore: return true
            default: return false
            }
        }
        guard (start > 0 && keepsNode(rows[start - 1])) || (end < rows.count && keepsNode(rows[end])) else { return nil }
        let top = rows[start].y
        var layout = self
        layout.replaceRows(start..<end, with: [], shiftingFollowingBy: -slots)
        if let y = layout.pinnedChatsY, y >= top { layout.pinnedChatsY = y - slots }
        if let y = layout.earlierChatsY, y >= top { layout.earlierChatsY = y - slots }
        // The section's rows, above the group too: under the session tree a later node's row can stand above it.
        var (low, high) = (start, start)
        while low > 0, layout.rows[low - 1].section == home { low -= 1 }
        while high < layout.rows.count, layout.rows[high].section == home { high += 1 }
        layout.updateRows(low..<high) { row in
            if let parent = row.parentIndex {
                if parent > first { row.parentIndex = parent - nodes }
                return
            }
            switch row.key {
            case .section: row.childCount -= nodes
            case .workspace, .item, .group: if row.siblingIndex > first { row.siblingIndex -= nodes }
            default: break
            }
        }
        return layout
    }
}
