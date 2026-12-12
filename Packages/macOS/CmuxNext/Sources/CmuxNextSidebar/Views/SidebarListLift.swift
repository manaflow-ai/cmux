import AppKit

// cx-bp40 (Lawrence 2026-10-07: "dragging grouped workspaces around ... the
// workspaces inside disappear"): a group drag hides the group's header and
// member rows in the list, so the lifted card carries all of them. The card
// is the whole block, and it lands on the whole block.
@MainActor enum SidebarListLift {
    /// The rows a drag of `key` lifts, top to bottom: a group's header with
    /// its shown members, which the list hides with it, so the card is the
    /// block that leaves the list and lands back in it; else the one row.
    static func rows(_ list: SidebarListView, for key: SidebarRowKey, hidden: Set<SidebarRowKey>) -> [SidebarRow] {
        switch key {
        case .group:
            // The hidden rows the list draws, in its order: each is looked up by its key, so the lift reads the
            // group's rows and not every row of the list.
            return hidden.compactMap { list.displayed.position(of: $0) }.sorted().map { list.displayed.rows[$0] }
        default:
            return list.displayed.row(for: key).map { [$0] } ?? []
        }
    }

    /// The frame that holds `rows` (list coordinates), and a lifted group's members' line: the line
    /// runs in its lane beside the rows' pill edge (`SidebarStyle.groupRailOffset`), so the card grows over it
    /// (``withLines(_:_:_:frame:)``) and the line and rows stay where they were in the list when the group lifts.
    static func blockFrame(_ list: SidebarListView, _ rows: [SidebarRow]) -> NSRect? {
        guard let first = rows.first, let last = rows.last else { return nil }
        return withLines(list, rows, list.frame(for: first).union(list.frame(for: last)))
    }

    /// `block` grown over the members' lines of the open groups among `rows` (a rail, and a block's rail, which
    /// runs beside the block), each row placed by `frame` (default: its layout frame). The lift, the landing and a settled drop all use it, so a group's card
    /// keeps one frame from lift to landing (#23975).
    static func withLines(_ list: SidebarListView, _ rows: [SidebarRow], _ block: NSRect,
                          frame: ((SidebarRow) -> CGRect)? = nil) -> NSRect {
        guard rows.count > 1 else { return block }
        return lines(list, rows, frame: frame).reduce(block) { $0.union($1.frame).union($1.rail ?? $1.frame) }
    }

    /// The members' lines of the open groups among `rows` (list coordinates).
    static func lines(_ list: SidebarListView, _ rows: [SidebarRow], frame: ((SidebarRow) -> CGRect)? = nil) -> [SidebarGroupLine] {
        // The list's own look (`styled`): `sidebar.showColors` off, no group color on the lifted card either.
        list.styled(SidebarGroupLine.lines(lineRows(rows), colors: list.lineColors, style: list.model.groupHeaderDetails.background) { frame?($0) ?? list.frame(for: $0) })
    }

    /// The rows of `rows` (a lifted block, top to bottom) that decide its lines. A block that is one group's header
    /// over that group's own rows (no subgroup's header, no row that stands for a group) has one line, and the rule
    /// reads four rows for it: the header, the row under it, the group's last member and its last row of any kind
    /// (`SidebarGroupLine.lines`). Given every row, the rule did its work for each of them (two tables written a
    /// member), at the lift for the card's frame and again for its line. Any other block: all its rows.
    static func lineRows(_ rows: [SidebarRow]) -> [SidebarRow] {
        guard rows.count > 4, case let .group(id) = rows[0].key else { return rows }
        let nests = rows.dropFirst().contains { row in
            if case .group = row.key { return true }
            return row.standsForGroup
        }
        guard !nests else { return rows }
        let isMember = { (row: SidebarRow) -> Bool in
            switch row.key {
            case .workspace, .item, .emptyGroup: return row.group == id
            default: return false
            }
        }
        // The header's own `group` is its group too: a block with no other row of the group keeps the header.
        let lastAny = rows.lastIndex { $0.group == id } ?? 0
        let lastMember = rows.lastIndex(where: isMember) ?? 0
        return Set([0, 1, lastMember, lastAny]).sorted().map { rows[$0] }
    }

    /// The lifted card's content: one live row view, or for several rows (a
    /// group) a block that draws each at its
    /// offset from the first.
    static func content(_ list: SidebarListView, _ rows: [SidebarRow], in block: NSRect) -> NSView? {
        guard rows.count > 1 else { return rows.first.map { rowView(list, $0) } }
        let container = SidebarLiftBlockView(frame: NSRect(origin: .zero, size: block.size))
        // The group's members' line rides on the card as in the list (cx-qno.17): the list's own line view, the same
        // shape and color, painted in the scope the card lands in. A block goes under the rows, a rail (a block's too) above
        // them, in its lane beside the pill edge they share with the header (`SidebarGroupLine.drawsOverRows`).
        let shown = lines(list, rows).flatMap { [$0] + ($0.blockRailLine.map { [$0] } ?? []) }
        let lineViews = shown.map { line in
            let view = GroupLineView()
            view.frame = line.frame.offsetBy(dx: -block.minX, dy: -block.minY)
            view.isBlock = line.isBlock
            view.color = line.color
            view.background = line.background
            view.strength = SidebarGroupLine.opacity(level: line.level)
            return (view, line.drawsOverRows)
        }
        for (view, over) in lineViews where !over { container.addSubview(view) }
        for (view, over) in lineViews where over { container.addSubview(view) }
        // A row is drawn when it can first be seen (`SidebarLiftBlockView`): the cut card's rows now, on the list's
        // own views of them (`ownView`), so the lift makes no row view. The rows past the cut cannot be seen until
        // the card grows back to the whole group at its landing: they get views of the card's own a frame at a time
        // while the drag is held (`SidebarListView.fillDragRows`), and a landing shows the ones still missing. The
        // list's views of them go to the rows the lift brings into the window (`SidebarListView.showLookRows`): the
        // card took those too at first, a window of row views moved onto the card in the lift's turn and none left
        // for the rows under it. A view of the card's own is a parked one when the list has one of the row's kind
        // (it is placed, never moved, and a landed card's row views park: `SidebarListView.removeCard`), so a drag
        // after the first makes none. A row's frame is read when the row is shown.
        container.setRows(.init(count: rows.count, frame: { [weak list] place in
            list?.frame(for: rows[place]).offsetBy(dx: -block.minX, dy: -block.minY) ?? .zero
        }, view: { [weak list, weak container] place, lifting in
            guard let list else { return nil }
            let row = rows[place]
            if lifting, let own = ownView(list, row) {
                container?.owed.append(row.key)
                return own
            }
            return rowView(list, row, rebinding: true)
        }), under: lineViews.first { $0.1 }?.0)
        container.show(first: cardRows)
        container.lifting = false
        return container
    }

    /// The rows the cut card shows wherever it stands: a group's header and the three rows under it
    /// (`SidebarGroupDragPlan.cardHeight`).
    static let cardRows = 4

    /// Gives the rows of `block` (a lifted group's content, standing at `origin` in the list) that the list's window
    /// shows there their views. A list with nothing to cut it shows them all.
    static func showRows(_ list: SidebarListView, of block: SidebarLiftBlockView, at origin: NSPoint) {
        guard block.hasWaitingRows else { return }
        let visible = list.visibleRect
        // One pass: the block reads its rows' frames as it shows them, the row geometry once for all of them.
        let shown = visible.insetBy(dx: 0, dy: -reach).offsetBy(dx: -origin.x, dy: -origin.y)
        list.withRowGeometry {
            if visible.isEmpty { block.showAll() } else { block.show(shown) }
        }
    }

    /// How far under its top a lifted block can show rows when it lands in `list`'s window: the window's height
    /// and the reach past it. The card's rows down to there get their views while the drag is held.
    static func landingDepth(_ list: SidebarListView) -> CGFloat { list.visibleRect.height + reach }

    /// How far past the list's window a lifted block's rows are drawn: the card moves and the list scrolls a little
    /// before the next look at it. Never past the rows the list itself keeps views for (`SidebarStyle.overscan`), so
    /// every row the card shows at its lift has a view of the list's to ride on.
    private static var reach: CGFloat { min(120, SidebarStyle.overscan) }

    /// A multi-selection's card (Leo 2026-11-08: "ours vs edge's group moving i think we need to make ours more like
    /// edge and chrome"): every selected row the list draws, stacked in `ids` order (the order the drop and the drag's
    /// look lay them out, `SidebarDragLook`) at the list's row spacing, with the pressed row where it was, under the
    /// pointer. The card is as tall as the gap the list opens for the rows. `shown` counts the rows on the card (a row
    /// in a collapsed group has none). Nil for fewer than two rows.
    static func stack(_ list: SidebarListView, ids: [WorkspaceID], pressed: SidebarRowKey)
        -> (frame: NSRect, content: NSView, shown: Int)? {
        let rows = ids.compactMap { list.displayed.row(for: .workspace($0)) }
        guard rows.count > 1, let at = rows.firstIndex(where: { $0.key == pressed }) else { return nil }
        let spacing = list.displayed.rowSpacing
        let frames = rows.map { list.frame(for: $0) }
        let minX = frames.map(\.minX).min() ?? 0, maxX = frames.map(\.maxX).max() ?? 0
        let above = frames[..<at].reduce(0) { $0 + $1.height + spacing }
        let height = frames.reduce(0) { $0 + $1.height } + spacing * CGFloat(frames.count - 1)
        let frame = NSRect(x: minX, y: frames[at].minY - above, width: maxX - minX, height: height)
        let container = SidebarLiftBlockView(frame: NSRect(origin: .zero, size: frame.size))
        var y: CGFloat = 0
        for (row, rowFrame) in zip(rows, frames) {
            let view = rowView(list, row)
            view.frame = NSRect(x: 0, y: y, width: frame.width, height: rowFrame.height)
            view.autoresizingMask = [.width]
            container.addSubview(view)
            y += rowFrame.height + spacing
        }
        return (frame, container, rows.count)
    }

    /// `rebinding`: with no view of the row's own waiting, another parked row's of its kind (`SidebarListView.dequeue`).
    private static func rowView(_ list: SidebarListView, _ row: SidebarRow, rebinding: Bool = false) -> SidebarRowView {
        let content = list.dequeue(row.key, rebinding: rebinding)
        content.targetSize = list.frame(for: row).size
        list.configure(content, row: row, animated: false)
        return lifted(content)
    }

    /// The list's own view of `row` for the card (`SidebarListView.lendRowView`), shown as a view made for the
    /// card is; nil when the list has none to give.
    private static func ownView(_ list: SidebarListView, _ row: SidebarRow) -> SidebarRowView? {
        guard let own = list.lendRowView(row) else { return nil }
        return lifted(own)
    }

    /// `content` as it shows on the card.
    private static func lifted(_ content: SidebarRowView) -> SidebarRowView {
        content.isHovered = false
        // A selected row keeps its selection fill on the card, so it reads the same lifted as in the list
        // before and after the drag (Leo 2026-10-18). The card shows no row to VoiceOver (DragLiftView).
        // The lifted header shows no hover-only buttons and no focus ring.
        (content as? GroupHeaderRowView)?.isKeyboardFocused = false
        (content as? WorkspaceRowView)?.isKeyboardFocused = false
        (content as? GroupHeaderRowView)?.isEditing = false
        return content
    }
}
