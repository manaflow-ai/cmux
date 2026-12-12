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
extension SidebarListViewComponents {
    /// Gives `drag` the place its rows came from as its document target, once, before its first move is read, and
    /// names that place to `geometry`.
    ///
    /// Only under a row that sits in a group, where one gap means two places. Everywhere else, and for a block's
    /// item (`originHit`), a group, or rows whose place the list cannot name (a selection that is not one run of
    /// siblings), the drag starts as before: with no target.
    func holdOrigin(_ drag: SidebarListDrag, geometry: SidebarDocDragGeometry) {
        guard !drag.askedOrigin else { return }
        drag.askedOrigin = true
        guard drag.docTarget == nil, drag.tileSource == nil, drag.blockTarget == nil, drag.group == nil,
              let items = drag.docItems, !items.isEmpty, let origin = drag.origin, drag.target == .position(origin),
              let gapY = displayed.gapY else { return }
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
        if holds(member.target) { return }
        // Not a member of that group: the rows came from under it. At the list's inset the same point reads "after
        // the group"; the top of the row under the gap reads "before that row", the same place.
        let after = geometry.hit(CGPoint(x: inset, y: low))?.target
        if after != member.target, holds(after) { return }
        let before = geometry.hit(CGPoint(x: deepest, y: gapY + 1))?.target
        if before != after, before != member.target { _ = holds(before) }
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
