import AppKit

// A held drag's slot in a group, said by the group itself. Under a group's last member the upper part of the gap is
// in the group and the lower part is after it (the user, 2026-12-08), and the list has to show which one the card
// holds. Two signs, no new mark: the group's header takes its drop fill while the carried rows would join the group
// (`highlightsDropGroup`), and the group's rail runs beside the slot (`enrollment`: under the last member too) and
// takes the same tint along it (`SidebarGroupLine.drop`). A slot after the group leaves both plain: the rail ends at
// the last member.
extension SidebarListViewComponents {
    /// The group `drag`'s slot is in, and the slot's y range in `layout` (list coordinates). The slot is the
    /// gap the layout opens (a tile's, a band item's), or the dragged rows where the look holds them under the card.
    /// Nil with no drag, for a slot outside every group, and for a drop onto a header or a row, which has no slot.
    func groupSlot(of drag: Drag?, in layout: SidebarLayout) -> (group: GroupID, range: ClosedRange<CGFloat>)? {
        guard let drag, case let .position(position)? = drag.target, let group = position.group else { return nil }
        if let y = layout.gapY, layout.gapHeight > 0 { return (group, y...(y + layout.gapHeight)) }
        // The carried rows are few: each is looked up by its key, never by a pass over the list's rows.
        let slot = drag.hiddenKeys.compactMap { layout.row(for: $0) }.filter { $0.group == group }
        guard let top = slot.map(\.y).min(), let bottom = slot.map(\.maxY).max(), bottom > top else { return nil }
        return (group, top...bottom)
    }

    /// The held drag's slot in a group (`groupSlot`): the stretch of that group's rail that takes the drop's tint.
    /// Nil with no held drag: a drop let go is landing, and the tint goes with the header's fill.
    func dropStretch(_ layout: SidebarLayout) -> (group: GroupID, range: ClosedRange<CGFloat>)? { groupSlot(of: drag, in: layout) }

    /// Whether the held drag's rows would join `id` at a slot among its members: one of them is not its member yet.
    /// A row moved inside its own group joins nothing, and a carried group never lands in a group.
    func dragJoins(_ id: GroupID) -> Bool {
        guard let drag, let group = groups[id] else { return false }
        switch drag.payload {
        case let .workspaces(ids): return !ids.allSatisfy { moved in group.workspaces.contains { $0.id == moved } }
        case let .item(item): return !group.items.contains { $0.item.id == item }
        case .group: return false
        }
    }

    /// `lines` with the held drag's slot marked on its group's line (`SidebarGroupLine.drop`).
    func markingDropStretch(_ lines: [SidebarGroupLine], in layout: SidebarLayout) -> [SidebarGroupLine] {
        guard let stretch = dropStretch(layout) else { return lines }
        return lines.map { line in
            guard line.group == stretch.group else { return line }
            var line = line
            line.drop = stretch.range
            return line
        }
    }
}
