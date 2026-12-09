import AppKit

// A held group drag (plans/cmux-next/sidebar-owner.md, "Group drag: design for the rewrite"; Lawrence 2026-10-23).
// At lift the base is the list without the group: the shown layout with the group's rows taken out (`groupBase`),
// laid out only when that cannot be done. The card is cut to its header and three rows. The base's top-level blocks
// and each slot's drop are worked out where the card is (`SidebarGroupDragSlots`), so a lift and a pointer move cost
// the rows near the card, not the list. A pointer move only asks for the slot under the card's centre, and a slot
// change only sets the rows' targets (`SidebarGroupDragPlan.layout`). A group drag reorders top-level blocks only
// (u9772): it never drops into another group.
extension SidebarListViewComponents {
    /// Freezes the drag of a lifted group (`lifted`: its rows, `card`: the lifted card's frame) and cuts the card
    /// to its header and three rows, at once (`DragLiftView.cap`). Call with the drag set and its acceptance table taken.
    func beginGroupDrag(_ drag: Drag, lifted rows: [SidebarRow], card: NSRect) {
        let first = rows.first?.y ?? card.minY, last = rows.last?.maxY ?? card.maxY
        let cut = SidebarGroupDragPlan.cardHeight(rows: rows.lazy.map { $0.y...$0.maxY }, top: first, full: last - first)
        // The spacing the list keeps around the group, as it is drawn at lift: to the shown row right under it and
        // from the one right above it. The rows are in y order, so both are found next to the lifted rows.
        var (trail, lead) = (displayed.rowSpacing, displayed.rowSpacing)
        if let low = rows.first.flatMap({ displayed.position(of: $0.key) }), let high = rows.last.flatMap({ displayed.position(of: $0.key) }) {
            let shows = { (row: SidebarRow) in row.height > 0 && !drag.hiddenKeys.contains(row.key) }
            if let below = displayed.rows[(high + 1)...].first(where: { shows($0) && $0.y >= last - 0.5 }) { trail = below.y - last }
            if let above = displayed.rows[..<low].last(where: { shows($0) && $0.maxY <= first + 0.5 }) { lead = first - above.maxY }
        }
        let carried = rows.map { row in
            var row = row
            row.y -= first
            return row
        }
        drag.group = groupDrag(drag, groupTop: first, card: cut, lead: lead, trail: trail, carried: carried)
        if cut < last - first - 0.5 { drag.lift.cap(to: card.height - (last - first - cut), fade: min(SidebarGroupDragPlan.fade, cut / 3)) }
        // The rows whose own views the list gave away get new ones, and the card's rows past its cut get theirs, a
        // frame at a time (`SidebarListView+LiftRows`).
        fillDragRows(drag)
    }

    /// A pointer move of a held group drag: the slot under the card's centre; the rows move only when the slot or
    /// its seam-side drop (Pinned vs Unpinned across the divider) changes.
    func updateGroupDrag(_ drag: Drag) {
        // Not while a change waits under the drag: its frozen base is what the list draws (`holdsChangeUnderDrag`).
        if !holdsChangeUnderDrag, drag.group.map({ $0.revision != model.sectionsRevision }) == true { rebaseGroupDrag(drag) }
        guard let group = drag.group else { return }
        let centre = groupCardCentre(drag, group)
        let slot = group.slots.slot(cardCentre: centre)
        let drop = group.slots.drop(at: slot, cardCentre: centre)
        guard slot != group.slot || drop != drag.groupDrop else { return }
        setGroupSlot(drag, slot, drop: drop)
        showDragLayout()
    }

    /// The model changed under a held group drag (a batch, an adopt, a close): the base is laid out again and the
    /// card keeps its cut; the slot is the new base's under the card. `shift`: how far the group's own place moved in
    /// the new base (an empty section's zone opened or closed above it, `SidebarEmptyZones`), so its origin stays its own.
    func rebaseGroupDrag(_ drag: Drag, shift: CGFloat = 0) {
        guard let old = drag.group?.slots else { return }
        drag.restFrame.origin.y += shift
        let group = groupDrag(drag, groupTop: old.groupTop + shift, card: old.card, lead: old.lead, trail: old.trail, carried: old.carried)
        drag.group = group
        let centre = groupCardCentre(drag, group)
        let slot = group.slots.slot(cardCentre: centre)
        setGroupSlot(drag, slot, drop: group.slots.drop(at: slot, cardCentre: centre))
    }

    /// The cut card's centre: its header's top (the card may reach a little above it, `SidebarListLift.blockFrame`)
    /// plus half the cut height.
    private func groupCardCentre(_ drag: Drag, _ group: SidebarGroupDrag) -> CGFloat {
        drag.lift.frame.minY + (group.slots.groupTop - drag.restFrame.minY) + group.slots.card / 2
    }

    /// Puts the card in `slot`: the drop it makes there (none accepted: back where it came from).
    private func setGroupSlot(_ drag: Drag, _ slot: Int, drop: SidebarGroupDrag.Drop?) {
        guard var group = drag.group else { return }
        group.stand(in: slot)
        drag.group = group
        drag.groupDrop = drop
        drag.target = drop.map { .position($0.position) } ?? drag.origin.map(DropTarget.position)
        drag.docTarget = drop?.doc
        updateDragLiftPinPreview(drag)
    }

    /// The landing frame of a dropped group: its slot's top at the cut card's height (the frame the drawn list leaves
    /// for it). The whole group shows once the model does (`landSettled` grows the card to the group's frame).
    func groupSlotFrame(_ drag: Drag) -> NSRect? {
        guard let group = drag.group else { return nil }
        let card = drag.lift.frame
        // The card may start a little above the header (its members' line, `SidebarListLift.blockFrame`): the lifted
        // block's top as it stood, less the header's.
        let above = group.slots.groupTop - drag.restFrame.minY
        return NSRect(x: card.minX, y: group.slots.top(of: group.slot) - above, width: card.width, height: card.height)
    }

    /// The base (the list as drawn without the dragged group) and its slots. A slot's drop goes after the block
    /// above it, else before the block below it: each is asked for when the card first comes near it.
    private func groupDrag(_ drag: Drag, groupTop: CGFloat, card: CGFloat, lead: CGFloat, trail: CGFloat,
                           carried: [SidebarRow]) -> SidebarGroupDrag {
        let base = groupBase(drag)
        let geometry = model.docDrag.map { $0.geometry(base, width: bounds.width, acceptance: drag.docAcceptance, blocks: blockBases()) }
        let section = drag.origin?.section
        let slots = SidebarGroupDragSlots(base: base, groupTop: groupTop, card: card, lead: lead, trail: trail, carried: carried) { [weak self] block, after in
            self?.groupDrop(beside: block, after: after, geometry: geometry, section: section)
        }
        return SidebarGroupDrag(slots: slots, revision: model.sectionsRevision)
    }

    /// The list as drawn without the dragged group. At the lift the list still shows the full layout of the model
    /// (`spliceBase`), and the base is that layout with the group's rows taken out (`SidebarLayout.lifting`): no row
    /// is laid out, whatever the list holds. Any doubt lays the list out as before: a model change under the held
    /// drag (the list shows the drag's look by then), a shown layout of another revision, other options or other
    /// metrics, a change that waits for the pointer to leave, a row whose new height the list has not shown.
    private func groupBase(_ drag: Drag) -> SidebarLayout {
        let o = options(includeGap: false)
        if case let .group(group) = drag.payload, let shown = spliceBase, shown.revision == model.sectionsRevision, !holdsModelChange,
           pendingHeights == nil, spacePages.shownMetrics == metrics {
            var plain = o
            plain.excludedGroup = nil
            let head = drag.standingWorkspace.map(SidebarRowKey.workspace) ?? .group(group)
            if plain == shown.options, let base = displayed.lifting(group, headed: head, from: listSections, options: plain) { return base }
        }
        return SidebarLayout.make(sections: listSections, metrics: metrics, options: o)
    }

    /// A drop right after (or before) `block`: first in a section after its header, beside a top-level row's item,
    /// before the first or after the last item of a band's block; a block's own title is no item (`SidebarGroupDrag.side`).
    /// On the document, only where the acceptance table takes it; without one, only in the group's own section
    /// (the model's reorder moves a group among its section's nodes).
    private func groupDrop(beside block: SidebarGroupDragPlan.Block, after: Bool, geometry: SidebarDocDragGeometry?,
                           section: SectionID?) -> SidebarGroupDrag.Drop? {
        let head = block.head
        // A block row's items in the block's own order: the row's slots, made for this row alone. The slot of the
        // section's header (a titled section's block draws it first) is no item.
        guard let side = SidebarGroupDrag.side(beside: block, after: after, doc: model.docDrag, blockItems: { row in
            SidebarGroupDrag.itemKeys(of: geometry?.entries(at: row).map(\.slot) ?? [])
        }) else { return nil }
        let position = DropPosition(section: head.section, index: side.index)
        guard let geometry else { return head.section == section ? SidebarGroupDrag.Drop(position: position) : nil }
        guard let key = side.key, let hit = geometry.beside(row: block.row, key: key, after: after), let target = hit.target else { return nil }
        // The document reducer may snap a whole-group drop to another section. Keep the list
        // reorder beside that accepted target so the two projections cannot land apart.
        var accepted = position
        accepted.section = model.sections.first { model.docDrag?.section($0.id) == target.section }?.id ?? position.section
        return SidebarGroupDrag.Drop(position: accepted, doc: target)
    }
}
