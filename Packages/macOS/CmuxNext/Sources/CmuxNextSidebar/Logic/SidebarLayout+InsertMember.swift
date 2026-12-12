import CoreGraphics

// A create from a row in a group adds one member row to that group (`SidebarMemberInsertion`). `make` laid every row
// of the list out again for it, so one create cost more the longer the list. The layout the list shows takes the row
// spliced in at its place, as `make` lays it out with the member added: the rows under it move down by its slot (one
// vector add of their y, as a group's fold), the group's later members count one more before them and its header one
// more child. No other row is built again, so the rows laid out are the new row's, whatever the list's size.
//
// It knows the plain case only: an open group that draws its header, a new row that keeps its place in the group's
// order, and a member right beside it that keeps its own. Anything else, or any doubt, is `make`'s.
nonisolated extension SidebarLayout {
    /// Splices `insertion`'s member row into this layout, as `make(sections:metrics:options:)` lays it out with the
    /// workspace added to its group. False (unchanged) when the row cannot be spliced and the list must be laid out
    /// again: a filter, a drag, a grouping (Status, Folder, Recents), a row limit, the chat history or the session
    /// tree's keycaps; a group that is collapsed, archived, drawn without a header (empty, or one member named as the
    /// group) or holding link, tab or app rows; a new row that may fold or sink (archived, Done under the Done fold,
    /// settled) or that the session tree nests; or no member right beside it that draws at its own place in the
    /// group's order (each of them folded, sunk, hidden or nested under another session).
    ///
    /// - Parameters:
    ///   - insertion: The set that added the member (its section as the set left it, the group's node and the member's index).
    ///   - base: The list's metrics (`options` resolves them, as in `make`).
    ///   - o: The options the list lays out with; the layout was made with the same ones.
    mutating func insertMember(_ insertion: SidebarMemberInsertion, metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> Bool {
        guard let group = insertion.group, let ws = insertion.workspace else { return false }
        let (section, k) = (insertion.section, insertion.member)
        // What lists rows otherwise than a group's members in the model's order under its header is `make`'s.
        guard o.filterMatches == nil, o.gap == nil, o.excludedGroup == nil, o.excludedItem == nil, o.excludedWorkspaces.isEmpty,
              !o.hidesWorkspaces, !o.grouping.isGrouped, !Self.drawsRecents(o), o.rowLimit == 0,
              gapY == nil, pinnedChatsY == nil, earlierChatsY == nil,
              o.sessionTree == nil || (o.keycaps.isEmpty && o.chatHistory == nil) else { return false }
        // An open group of workspaces alone that draws its header, and a new row that keeps its place in its order.
        guard group.items.isEmpty, !group.isCollapsed, !group.isArchived, position(of: .workspace(ws.id)) == nil,
              !Self.mayLeaveItsPlace(ws, o), let headerAt = position(of: .group(group.id)) else { return false }
        // Under the session tree: no session started it and it started none, so it is a root with no row under it.
        if let tree = o.sessionTree, tree.parents[ws.id] != nil || tree.parents.values.contains(ws.id) { return false }
        let header = rows[headerAt]
        let m = base.resolved(for: o)
        guard header.section == section.id, !header.isCollapsed, m.rowSpacing == rowSpacing else { return false }

        // Its place, read from the member right beside it in the model that draws at its own place in the group's
        // order: right before the next one's row, in its slot, or right after the one before it.
        let at: Int, y: CGFloat, sibling: Int, last: Bool
        if let next = ownRow(ofMember: k + 1, of: group, under: header, at: headerAt, options: o) {
            (at, y, sibling, last) = (next, rows[next].y, rows[next].siblingIndex, false)
        } else if let previous = ownRow(ofMember: k - 1, of: group, under: header, at: headerAt, options: o) {
            // Not when that member draws sessions under it: they come before the new row.
            let after = previous + 1
            if after < rows.count, rows[after].group == group.id, (rows[after].content?.treeDepth ?? 0) > 0 { return false }
            (at, y, sibling, last) = (after, rows[previous].maxY + m.rowSpacing, rows[previous].siblingIndex + 1, rows[previous].isLastInGroup)
        } else {
            return false
        }

        // The one row's content, made once for its height and its row, as `appendGroup` makes a root member's.
        var content = o.splicedRowContent(ws, machine: Self.machineLabel(section, options: o))
        (content.treeDepth, content.treeFold, content.rollUp) = (0, nil, nil)
        let height = m.height(for: content)
        var row = SidebarRow(key: .workspace(ws.id), y: y, height: height, section: section.id, group: group.id, siblingIndex: sibling,
                             parentIndex: header.siblingIndex, isLastInGroup: last, isCollapsed: false, childCount: 0,
                             groupColor: group.color, content: content)
        row.depth = group.depth + 1
        replaceRows(at..<at, with: [row], shiftingFollowingBy: height + m.rowSpacing)

        // The header counts one more member, and the member the row follows is no longer the group's last row.
        updateRows(headerAt..<(headerAt + 1)) { $0.childCount += 1 }
        if last { updateRows((at - 1)..<at) { $0.isLastInGroup = false } }
        // The group's members after it in the model count one more before them: the rows under it (members in order,
        // then the ones a fold or the archive draws at the group's end) and, under the session tree, the rows above
        // it too (a row draws under the session that started it, wherever the model lists it).
        var end = at + 1
        while end < rows.count, rows[end].group == group.id { end += 1 }
        updateRows((o.sessionTree == nil ? at + 1 : headerAt + 1)..<end) { other in
            guard case let .workspace(id) = other.key, id != ws.id, other.parentIndex == header.siblingIndex,
                  other.siblingIndex >= sibling else { return }
            other.siblingIndex += 1
        }
        SidebarPerfCounters.add(.layoutRows)
        return true
    }

    /// The position of the row of `group`'s workspace `index` when it draws at its own place in the group's order: a
    /// row of this group under `header`, at the session tree's top level, that no fold and no archive takes elsewhere.
    /// Nil for no such member or no such row.
    private func ownRow(ofMember index: Int, of group: SidebarGroup, under header: SidebarRow, at headerAt: Int,
                        options o: SidebarLayoutOptions) -> Int? {
        guard group.workspaces.indices.contains(index) else { return nil }
        let member = group.workspaces[index]
        guard !Self.mayLeaveItsPlace(member, o), let at = position(of: .workspace(member.id)), at > headerAt else { return nil }
        let row = rows[at]
        guard row.section == header.section, row.group == group.id, row.parentIndex == header.siblingIndex, !row.standsForGroup,
              (row.content?.treeDepth ?? 0) == 0 else { return nil }
        return at
    }

    /// Whether `ws` may draw elsewhere than at its place in its list's order: archived (at the list's end, behind
    /// "Archived (N)" or out of the sidebar), marked Done under the Done fold, or settled. The selection keeps some of
    /// these in place; the splice takes none as its row and places no row by one.
    private static func mayLeaveItsPlace(_ ws: SidebarWorkspace, _ o: SidebarLayoutOptions) -> Bool {
        ws.isArchived || (o.foldsDone && ws.taskStatus == .done) || o.settled.contains(ws.id)
    }
}
