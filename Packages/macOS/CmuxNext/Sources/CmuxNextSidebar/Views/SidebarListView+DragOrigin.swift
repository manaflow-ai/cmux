import AppKit

// A row drag at a group's end holds its own place from its first move (user, 2026-12-08: the boundary between the
// end of a group and the row after it "lets you go in the workspace group at the end of it or after the workspace
// group").
//
// A drag began with no document target. The gap it shows is where the rows came from, but the rule that reads a
// move (`SidebarDragGeometry.edgeY`) was told the drag held no place, so the first point decided alone. Under a
// group's last member that point is the one y between the member above and the row that follows, which reads "after
// the group": the last member, pressed and moved by a hair, left its group, and a release there sent the move. With
// the place held, the rule keeps a card that rests in its own gap where it is (`Geometry::edge_y` in Rust), and a
// release there is the release where it started (`dropKeepsPlace`): nothing is sent.
//
// The rule is told that place too (`SidebarDocDragGeometry.home`), for the way back. The row under a group, dragged
// up into the group and brought back to the point it was pressed at, still read "last in the group": the rule knew
// which drop the drag held, not where its rows had been, and a card that is in a group stays in until it has left
// the gap. A release there made the row a member. A card back over its rows' own place now reads that place.
//
// A block's item drawn as a row (a pinned workspace, link, tab or app) right under a pinned group is such a row too.
// Its drag named no place: its slot closes at the lift, so the list shows no gap to read one from, and its card was
// read at its own slot only while its centre was over that slot (`originHit`). So it stayed "under the group" for
// half a row whatever it covered, joined the group for two points, and on the way back read "last in the group" down
// to the point it was pressed at: a release there made the pinned row a member of the group (found 2026-12-09). Its
// place is read from its slot instead of a gap, and from there on the rule reads its card as it reads a list row's.
extension SidebarListViewComponents {
    /// Gives `drag` the place its rows came from as its document target, once, before its first move is read, and
    /// names that place to `geometry`.
    ///
    /// Only under a row that sits in a group, where one gap means two places. Everywhere else, and for a tile or a
    /// chip, a group, or rows whose place the list cannot name (a selection that is not one run of siblings), the
    /// drag starts as before: with no target.
    func holdOrigin(_ drag: SidebarListDrag, geometry: SidebarDocDragGeometry) {
        guard !drag.askedOrigin else { return }
        drag.askedOrigin = true
        guard drag.docTarget == nil, drag.blockTarget == nil, drag.group == nil, let items = drag.docItems, !items.isEmpty,
              let gapY = ownGapY(drag) else { return }
        // The base has the dragged rows out: the gap's top is the one y between the row over it and the row under it.
        // A point low on the row over it reads "after that row" at the level its x picks: at the far right the
        // deepest, a member of the group that row is in.
        let low = gapY - displayed.rowSpacing - 1, deepest = bounds.maxX - 1
        guard let member = geometry.hit(CGPoint(x: deepest, y: low)), member.slot.parent != nil else { return }
        func holds(_ target: SidebarDocTarget?) -> Bool {
            guard let target, dropKeepsPlace(items, target) else { return false }
            drag.hold(origin: target)
            geometry.home = target
            return true
        }
        // At the list's inset the same point reads "after the group"; the top of the row under the gap reads "before
        // that row", the same place.
        let after = geometry.hit(CGPoint(x: inset, y: low))?.target
        let before = geometry.hit(CGPoint(x: deepest, y: gapY + 1))?.target
        if drag.tileSource != nil {
            // A block's item is no member of the group over it. Only one that follows that group in its own band
            // is under its end (a block under another section's last group is not): "after the group" is then its
            // own place. That place is read on the last member's bottom edge, where the rule answers it whatever
            // the x; over the row the x picks a level only where two groups end. Named as "before the item under
            // it" when its run has one: the gap that drop opens is the slot the lift closed.
            let under = geometry.hit(CGPoint(x: inset, y: edgeOver(gapY)))?.target
            guard let under, under != member.target, dropKeepsPlace(items, under) else { return }
            if before != under, before != member.target, holds(before) { return }
            _ = holds(under)
            return
        }
        if holds(member.target) { return }
        // Not a member of that group: the rows came from under it.
        if after != member.target, holds(after) { return }
        if before != after, before != member.target { _ = holds(before) }
    }

    /// The top of the place `drag`'s rows were lifted from, where the list can read one: the gap a row drag shows from
    /// its lift, or the slot of a block's item that its block draws as a row. That slot closes at the lift, and no
    /// gap shows until the first move is read.
    private func ownGapY(_ drag: SidebarListDrag) -> CGFloat? {
        if let source = drag.tileSource {
            guard drag.target == nil, let blocks else { return nil }
            let key = blocks.key(of: source.item.rawValue, section: source.section)
            guard let block = blocks.sections[key], SectionFlow.mode(block, look: blocks.look) == nil else { return nil }
            return drag.restFrame.minY
        }
        guard let origin = drag.origin, drag.target == .position(origin) else { return nil }
        return displayed.gapY
    }

    /// The base y a block item's card is read at while it is back over the slot it was lifted from; nil where the drop
    /// rule reads the card.
    ///
    /// The base has the dragged items out, so that slot's centre is the next item's middle there, and a point either
    /// way picked a neighbour's half: a release where the drag started moved the item one place (2026-10-30, the
    /// stuck Home drag). The card over its slot reads the slot's own place (`originHit`).
    ///
    /// An item whose place is named to the rule (`holdOrigin`: the row right under a group) is read there only while
    /// no gap shows, which opens the gap at its slot. With a gap open the rule tells the group's end from the place
    /// under it by where the card is, as for a row of the list.
    func ownSlotY(_ drag: SidebarListDrag, geometry: SidebarDocDragGeometry, displayY: CGFloat, x: CGFloat) -> CGFloat? {
        guard let source = drag.tileSource, displayY >= drag.restFrame.minY, displayY < drag.restFrame.maxY else { return nil }
        guard let home = geometry.home else { return originHit(geometry, source: source, items: drag.docItems ?? [], x: x) }
        guard drag.target == nil, drag.blockTarget == nil else { return nil }
        // "Before the item under it" is the top of that item, "after the group" the bottom edge of its last member.
        let top = drag.restFrame.minY
        return [top + 1, edgeOver(top)].first { geometry.hit(CGPoint(x: x, y: $0))?.target == home }
    }

    /// A y under the bottom edge of the row over a slot whose top is `top`, short of that slot: a point there is out
    /// of every group that ends at the row, at any x (`Geometry::outlined` in Rust).
    private func edgeOver(_ top: CGFloat) -> CGFloat {
        top - max(displayed.rowSpacing / 2, 0.25)
    }

    /// Names the rows' own place again to the hit geometry made again under the held `drag`: the rows changed under
    /// it (a row added, closed or moved by another session), a block changed, an empty zone opened. Read once for
    /// each geometry, when it is made, and only while a drop there still leaves the dragged rows where they are.
    ///
    /// Seen with sessions running, 2026-12-08: the new geometry began without that place (`holdOrigin` looks once
    /// in a drag), so from the next move the rule read the way back as it did before it knew one, and a row brought
    /// back to the point it was pressed at was dropped in the far place.
    func keepHome(_ drag: SidebarListDrag) {
        guard let geometry = drag.docGeometry, geometry.home == nil, let home = drag.home, let items = drag.docItems,
              dropKeepsPlace(items, home) else { return }
        geometry.home = home
    }
}
