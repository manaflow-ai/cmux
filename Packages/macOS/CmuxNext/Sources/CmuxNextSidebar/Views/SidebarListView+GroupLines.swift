import AppKit
import CmuxNextDesign

/// One open group's members' line (cx-qno.17), in the coordinates of the
/// row frames it was computed from.
struct SidebarGroupLine: Equatable {
    var group: GroupID
    var frame: CGRect
    var color: GroupTint
    /// The header bar's `sidebar.groupHeader.background` look: under glass the line takes the bar's translucent paint.
    var background: SidebarGroupBackgroundStyle = .auto
    /// The group's tree level: a nested group's rail is fainter, so stacked rails stay quiet.
    var level = 0
    /// A group with no color: `frame` is its block, the header and its members (`SidebarNoColorGroupLook`), not a rail.
    var isBlock = false
    /// A block's members' rail (list coordinates): the rail a colored group draws over the same rows, at the same x, top
    /// and width, drawn as a view of its own (``blockRailLine``) in a neutral color (Lawrence 2026-11-17: the host-made "Chief's workspaces", a
    /// group with no color, had no left rail). Nil for a rail line (its `frame` is the rail) and a collapsed group.
    var rail: CGRect?
    /// A group shown as its only member has no header. Keep its key for the same indexed lookup during resize.
    var soleMember: SidebarRowKey?

    /// A block's members' rail (`rail`) as a line of its own, in list coordinates: drawn as a colored group's rail is,
    /// over the rows (`SidebarGroupLineViews.place`), while the block goes under them. Nil for any other line.
    var blockRailLine: SidebarGroupLine? {
        guard isBlock, let rail else { return nil }
        return SidebarGroupLine(group: group, frame: rail, color: color, background: background, level: level, soleMember: soleMember)
    }

    /// The line draws above the rows: a rail, in its lane beside them (`SidebarStyle.groupRailOffset`). A block or card
    /// goes under them, and a tree's guide (`SidebarGroupBackgroundStyle.tree`) stays among them.
    var drawsOverRows: Bool { !isBlock && background != .tree }

    /// How much of its color a rail at `level` draws: 1 at the top, then less per level.
    static func opacity(level: Int) -> CGFloat { max(0.35, 1 - 0.2 * CGFloat(level)) }
}

// The members' line (the Chrome tab group line): ONE view per open group
// (SidebarGroupLineViews), in its lane beside its rows, from under the header bar to the
// end of the last member row. Per-row pieces left gaps at the row spacing and
// under the header (cx-qno.17 proof), so the line is drawn per group.
extension SidebarListViewComponents {
    /// The list's lines. Rows a drag hides (`suppressed`) have none: a lifted
    /// group's line goes with its card (SidebarListLift). `current` places
    /// each row where its view is drawn now, the animation's start (mid-move
    /// too: the model frame is already at the move's end), so a new line
    /// starts over its rows and moves with them (cx-ai79).
    ///
    /// Only the lines near the visible rows (`lineWindow`): a pass costs the rows on screen and the groups they sit in,
    /// never every row the list holds. A scroll past `lineCover` shows the lines it reaches (`showLinesInView`).
    ///
    /// A pass makes the whole line of every group among its rows (`lineRows` widens to whole top-level groups), so
    /// its lines cover a scroll to anywhere over those rows, not only the window it was asked for: `lineCover` is
    /// both. With the window alone, a scroll down a group taller than the window made that group's same line again
    /// every window height, reading every row of the group each time (85 of 369 samples in the wheel events of a flick
    /// down 1,500 workspaces in a few groups, 2026-12-07).
    func groupLines(_ layout: SidebarLayout, current: Bool = false) -> [SidebarGroupLine] {
        let window = lineWindow()
        let (rows, edge, reach) = lineRows(layout, around: window)
        lineCover = window.map { window in
            guard let reach else { return window }
            return window.union(NSRect(x: window.minX, y: reach.lowerBound, width: window.width, height: reach.upperBound - reach.lowerBound))
        }
        SidebarPerfCounters.add(.groupLineRows, rows.count)
        // `current` is where the lines are now: the slot's reach is only in the layout the lines move to.
        let enrolling = current ? nil : enrollment(layout)
        return styled(SidebarGroupLine.lines(rows.filter { !suppressed.contains($0.key) }, colors: lineColors, nested: !legacyNestedRails,
                                             style: model.groupHeaderDetails.background, enrolling: enrolling) { row in
            current ? rowViews[row.key]?.drawnFrame ?? frame(for: row) : frame(for: row)
        }.filter { $0.group != edge })
    }

    /// The group a held drag's open slot joins and the slot's bottom (list coordinates): the group's rail reaches over
    /// it, on the rows' spring, so the rail takes the row in as it enters and lets it go as it leaves (Leo 2026-11-08,
    /// Chrome's groups: "that group enrollment animation is really nice"). Nil with no drag, no slot or a loose slot.
    func enrollment(_ layout: SidebarLayout) -> (group: GroupID, bottom: CGFloat)? {
        guard let gapY = layout.gapY, layout.gapHeight > 0, case let .position(position)? = shownDrag?.target,
              let group = position.group else { return nil }
        return (group, gapY + layout.gapHeight)
    }

    /// `lines` in the sidebar's settings: the header's `sidebar.groupHeader.background` look (Sections draws none), and
    /// with `sidebar.showColors` off every group as one with no color, its line unseen. Every path that makes lines (a
    /// rebuild, a fold, a lift) passes them through here, so none draws a look the headers do not.
    func styled(_ lines: [SidebarGroupLine]) -> [SidebarGroupLine] {
        let background = model.groupHeaderDetails.background, showsColors = model.showsColors
        return lines.map { line in
            var line = line
            line.background = background
            if !showsColors { line.color = .none }
            return line
        }
    }

    /// Where the lines are made: the realization rect and one of its heights above and below it, so a scroll
    /// finds its lines already made; nil (the whole list) while the list has no realization rect.
    func lineWindow() -> NSRect? {
        let realize = realizationRect()
        return realize.isNull ? nil : realize.insetBy(dx: 0, dy: -realize.height)
    }

    /// The rows `window` reaches, widened to whole top-level groups (the line of every group among them is the one a
    /// pass over every row makes), and the row under the last of them when that last row is a group header: its
    /// line's top stops at the row under it. `edge` is that row's group when the row is a header itself: the
    /// caller drops its line, which these rows hold only the start of. `reach` is the list y the whole groups span
    /// (without that row under them): every group with a row there has its whole line among these rows' lines.
    func lineRows(_ layout: SidebarLayout, around window: NSRect?) -> (rows: ArraySlice<SidebarRow>, edge: GroupID?, reach: ClosedRange<CGFloat>?) {
        guard let window, !layout.rows.isEmpty else { return (layout.rows[...], nil, nil) }
        let colors = lineColors
        func top(_ row: SidebarRow) -> GroupID? {
            var id: GroupID? = if case let .group(header) = row.key { header } else { row.group }
            var seen = Set<GroupID>()
            while let current = id, let parent = colors[current]?.parent, seen.insert(current).inserted { id = parent }
            return id
        }
        let shown = layout.rowIndices(from: window.minY, to: window.maxY)
        var start = shown.first ?? layout.lastIndex(startingAtOrBefore: window.minY) ?? 0
        var end = (shown.last ?? start) + 1
        if let group = top(layout.rows[start]) { while start > 0, top(layout.rows[start - 1]) == group { start -= 1 } }
        if let group = top(layout.rows[end - 1]) { while end < layout.rows.count, top(layout.rows[end]) == group { end += 1 } }
        let reach = layout.rows[start].y...max(layout.rows[start].y, layout.rows[end - 1].maxY)
        guard end < layout.rows.count, layout.rows[end - 1].key.isGroupHeader else { return (layout.rows[start..<end], nil, reach) }
        let below = layout.rows[end]
        let edge: GroupID? = if case let .group(id) = below.key { id } else { nil }
        return (layout.rows[start...end], edge, reach)
    }

    /// After a scroll past `lineCover`: the lines of the groups now near the visible rows, each that has none shown at
    /// once at its frame. Lines already shown, moving or not, stay as they are.
    func showLinesInView(realize: NSRect? = nil) {
        let realize = realize ?? realizationRect()
        guard let cover = lineCover, !realize.isNull, realize.minY < cover.minY || realize.maxY > cover.maxY else { return }
        groupLineViews.showMissing(groupLines(displayed), in: self, above: decorations)
    }

    /// The groups as their lines draw them: with `sidebar.showColors` off every group has no color, so each draws
    /// its block (`SidebarGroupLine.isBlock`) as a group nobody colored does.
    /// Under the gradient palette, a placed group's line takes its place's color (`drawnTints`), as its header does.
    var lineColors: [GroupID: SidebarGroup] {
        guard model.showsColors else {
            return groups.mapValues { group in
                var group = group
                group.tint = .none
                return group
            }
        }
        guard !drawnTints.isEmpty else { return groups }
        var colored = groups
        for (id, tint) in drawnTints { colored[id]?.tint = tint }
        return colored
    }
}

extension SidebarGroupLine {
    /// Every open group in `rows` with shown members: its line from its header to the last member row's bottom,
    /// Chrome's shape (Leo 2026-10-19): 2 pt (`SidebarStyle.groupBarWidth`), the katana on top and a round cap below (`SidebarGroupLineShape`), a cut
    /// (`SidebarStyle.groupLineCut`, never past the top of the row under the header) below the bar, or out of the bar's square corner when `joined` under the solid
    /// band (`joinsBar`); in its lane left of the members' pill edge, which is the header's (`SidebarStyle.groupRailOffset`,
    /// ``railX(_:_:)``), so no row's fill is under it or covers it (cx-q5jw: straight and unbroken). `frame` places a row.
    /// With `nested` off, the rails before the nested-groups prototype: one per group, ending at its own
    /// last member, at full strength (the "before" capture).
    /// A group with no color (`blocks`, unless `sidebar.noColorGroup` is plain) draws its block instead: from its header's
    /// top to its last shown member's bottom, the header's width, a collapsed group's header alone (Leo 2026-11-05: "a
    /// grouped up thing", with no hue and no indent).
    /// `enrolling`: a held drag's slot in a group (`SidebarListView.enrollment`): that group's line or block, and with
    /// `nested` every drawn ancestor's, runs down to at least the slot's bottom, an empty group's from its header.
    static func lines(_ rows: [SidebarRow], colors: [GroupID: SidebarGroup], nested: Bool = true,
                      layout: SidebarGroupLineLayout = SidebarStyle.groupLineLayout, joinsBar: Bool = SidebarGroupLine.joinsBar,
                      blocks plainBlocks: Bool = SidebarNoColorGroupLook.tunable.value != .plain,
                      style: SidebarGroupBackgroundStyle = .auto,
                      enrolling: (group: GroupID, bottom: CGFloat)? = nil,
                      frame: (SidebarRow) -> CGRect) -> [SidebarGroupLine] {
        // Cards (`SidebarGroupBackgroundStyle.card`) draw every group as a block, tinted by its color; chips and trees
        // draw a group with no color as a rail too, never the neutral block.
        let cards = style.drawsCard
        let blocks = cards || (plainBlocks && style != .chip && style != .tree)
        let guide = style == .tree
        var headers: [(GroupID, SidebarRow)] = []
        // Groups drawn as their one member's row (`SidebarRow.standsForGroup`): a line along that row, no header.
        var soles: [(GroupID, SidebarRow)] = []
        var last: [GroupID: SidebarRow] = [:]
        // Each group's last row of any kind, its Done, Archived and Show more rows too: a block runs to it (the rail keeps
        // ending at the last member, `last`).
        var lastAny: [GroupID: SidebarRow] = [:]
        var below: [GroupID: SidebarRow] = [:] // the row right under each header: the rail never starts inside it
        var pending = Set<GroupID>()
        var drawn = Set<GroupID>()
        // A row ends its own group's rail and every drawn ancestor's (nested-groups prototype): a subgroup sits
        // inside its parent's rail, so nesting reads as nesting, never as a sibling drawn a little to the right.
        func extend(_ group: GroupID, to row: SidebarRow) {
            var current: GroupID? = group
            var seen = Set<GroupID>()
            while let id = current, drawn.contains(id), seen.insert(id).inserted {
                last[id] = row
                current = nested ? colors[id]?.parent : nil
            }
        }
        for row in rows {
            for id in pending { below[id] = row }
            pending.removeAll()
            if let group = row.group, drawn.contains(group) {
                var current: GroupID? = group
                var seen = Set<GroupID>()
                while let id = current, drawn.contains(id), seen.insert(id).inserted {
                    lastAny[id] = row
                    current = nested ? colors[id]?.parent : nil
                }
            }
            switch row.key {
            case let .group(id):
                headers.append((id, row))
                drawn.insert(id)
                pending.insert(id)
                if nested, let parent = colors[id]?.parent { extend(parent, to: row) }
            case .workspace, .item, .emptyGroup:
                if row.standsForGroup, let group = row.group {
                    soles.append((group, row))
                    drawn.insert(group)
                }
                if let group = row.group { extend(group, to: row) }
            default: break
            }
        }
        let width = SidebarStyle.groupBarWidth
        // A sole member's line runs the row's height at the bar's x a header would have: no bar above it, so no cut.
        func tint(_ id: GroupID, _ row: SidebarRow) -> GroupTint { colors[id]?.tint ?? row.groupColor.map(GroupTint.palette) ?? .none }
        func block(_ id: GroupID, _ head: CGRect, _ tail: CGRect, level: Int, rail: CGRect?, color: GroupTint = .none) -> SidebarGroupLine {
            // A card wraps its rows with a margin in the list's inset, where a rail sits.
            let outset = cards ? SidebarStyle.groupRailReach : 0
            return SidebarGroupLine(group: id, frame: CGRect(x: head.minX - outset, y: head.minY,
                                                             width: max(head.maxX, tail.maxX) - head.minX + 2 * outset,
                                                             height: max(head.maxY, tail.maxY) - head.minY),
                                    color: color, level: level, isBlock: true, rail: cards ? nil : rail)
        }
        let soleLines = soles.map { id, row in
            let head = frame(row), tail = frame(last[id] ?? row)
            let rail = CGRect(x: railX(head, layout), y: head.minY, width: width, height: tail.maxY - head.minY)
            var line: SidebarGroupLine
            if cards || (blocks && tint(id, last[id] ?? row).isNone) {
                line = block(id, head, frame(lastAny[id] ?? last[id] ?? row), level: nested ? max(0, row.depth - 1) : 0, rail: rail,
                             color: cards ? tint(id, last[id] ?? row) : .none)
            } else {
                line = SidebarGroupLine(group: id, frame: rail, color: tint(id, row), level: nested ? max(0, row.depth - 1) : 0)
            }
            line.soleMember = row.key
            return line
        }
        // The groups the slot enrolls into: its group and, nested, the ancestors whose rails hold it.
        var reached = Set<GroupID>()
        var enrolled = enrolling?.group
        while let id = enrolled, reached.insert(id).inserted { enrolled = nested ? colors[id]?.parent : nil }
        func reach(_ id: GroupID) -> CGFloat? { reached.contains(id) ? enrolling?.bottom : nil }
        // An open group's members' rail, one rule for every group (colored or not): from under its header to its last
        // member's bottom (or the enrolling slot's), in the lane beside its rows. Nil when it has nothing to run along.
        func railFrame(_ id: GroupID, _ header: SidebarRow) -> CGRect? {
            guard !header.isCollapsed else { return nil }
            let end = last[id].flatMap { $0.y > header.y ? $0 : nil }
            guard end != nil || reach(id) != nil else { return nil }
            let head = frame(header)
            var tail = end.map(frame) ?? CGRect(x: head.minX, y: head.maxY, width: head.width, height: 0)
            if let bottom = reach(id), bottom > tail.maxY { tail.size.height = bottom - tail.minY }
            // The header's bar fills its row: the line starts a cut under it, or joined, right where it ends. The cut is
            // at most the gap down to the row under the header, so the line never starts part way down that row
            // (Lawrence 2026-10-30, "alignment here is bad": a 6 pt cut under a 2.5 pt gap).
            if guide {
                // A tree's guide: a hairline under the header's folder glyph, down to the middle of the last member.
                let glyphBottom = head.midY + SidebarStyle.iconColumnBox / 2
                let guideBottom = reach(id) != nil ? tail.maxY : tail.midY
                let guideWidth = Metrics.lineWidth(1)
                guard guideBottom > glyphBottom else { return nil }
                return CGRect(x: guideX(head, width: guideWidth), y: glyphBottom, width: guideWidth, height: guideBottom - glyphBottom)
            }
            let cutTop = below[id].map { max(head.maxY, frame($0).minY) } ?? head.maxY + SidebarStyle.groupLineCut
            let top = layout == .joined && joinsBar ? head.maxY : min(head.maxY + SidebarStyle.groupLineCut, cutTop)
            let bottom = tail.maxY
            guard bottom > top else { return nil }
            // From the header bar's left edge, its members' own (`SidebarListView.frame(for:)`; not the subtree's
            // last row, which may sit deeper): one x for the bar and every member's pill, and the rail's lane beside it.
            return CGRect(x: railX(head, layout), y: top, width: width, height: bottom - top)
        }
        return soleLines + headers.compactMap { id, header in
            if cards || (blocks && tint(id, last[id] ?? header).isNone) {
                let end = header.isCollapsed ? header : [lastAny[id], last[id]].compactMap { $0 }.max { $0.y < $1.y } ?? header
                var tail = frame(end)
                if !header.isCollapsed, let bottom = reach(id), bottom > tail.maxY { tail.size.height = bottom - tail.minY }
                return block(id, frame(header), tail, level: nested ? header.depth : 0, rail: railFrame(id, header),
                             color: cards ? tint(id, last[id] ?? header) : .none)
            }
            guard let rail = railFrame(id, header) else { return nil }
            let end = last[id].flatMap { $0.y > header.y ? $0 : nil }
            return SidebarGroupLine(group: id, frame: rail,
                                    color: colors[id]?.tint ?? (end ?? header).groupColor.map(GroupTint.palette) ?? .none, level: nested ? header.depth : 0)
        }
    }
}

extension SidebarGroupLine {
    /// The horizontal edges follow the header, including when a narrow list caps a nested group's indent.
    /// A drag or fold owns the vertical extent, which can still be moving.
    mutating func resize(in list: SidebarListView, departing: Bool = false) {
        let head: CGRect
        if !departing, let row = list.displayed.row(for: soleMember ?? .group(group)) {
            head = list.frame(for: row)
        } else {
            // A parent fold removes a nested header before its outline finishes fading.
            // Its previous depth still positions the outline even if the key has already reappeared.
            head = list.pillFrame(level: level + 1, header: soleMember == nil, y: frame.minY, height: frame.height)
        }
        if isBlock {
            let outset = background.drawsCard ? SidebarStyle.groupRailReach : 0
            frame.origin.x = head.minX - outset
            frame.size.width = head.width + 2 * outset
            rail?.origin.x = Self.railX(head)
        } else if background == .tree && soleMember == nil {
            frame.origin.x = Self.guideX(head, width: frame.width)
        } else {
            frame.origin.x = Self.railX(head)
        }
    }

    private static func guideX(_ head: CGRect, width: CGFloat) -> CGFloat {
        head.minX + SidebarStyle.iconColumnCenterX(leading: SidebarStyle.columns(rowWidth: head.width).lead) - width / 2
    }

    /// A rail's left edge beside the rows whose pill starts at `head`'s left edge (`SidebarStyle.groupRailOffset`),
    /// never off the list: a row inset smaller than the lane (`appearance.metrics.sidebarRowInset`) leaves the rail
    /// at the sidebar's edge.
    static func railX(_ head: CGRect, _ layout: SidebarGroupLineLayout = SidebarStyle.groupLineLayout) -> CGFloat {
        max(0, head.minX + SidebarStyle.groupRailOffset(layout))
    }
}

extension GroupLineView {
    func resizeLine(to target: CGRect, in list: SidebarListView) {
        let next = CGRect(x: target.minX, y: frame.minY, width: target.width, height: frame.height)
        guard next != frame else { return }
        let resized = next.width != frame.width
        setSidebarFrame(next, in: list)
        // Both paths are built in layout(). Coalesce redraws with the window's next layout pass.
        if resized && isBlock {
            needsLayout = true
            rim.needsLayout = true
        }
    }
}

extension GroupTint {
    /// The color a group's rail draws in: its own, or for a group with no color the palette's neutral grey, so every
    /// open group shows its rail (Lawrence 2026-11-17: "chief workspaces group missing left rail").
    var railTint: GroupTint { isNone ? .palette(.grey) : self }
}

extension SidebarGroupLine {
    /// Whether a `joined` line joins its header's bar: only the solid band has one (the quieter header looks,
    /// `SidebarGroupHeaderStyle`, keep the line's cut).
    static var joinsBar: Bool { SidebarGroupHeaderStyle.tunable.value == .band }

    /// A group header bar's rounded corners: all four, or, for an `open` group whose line joins it (`joined`, the
    /// solid band), every one but the bottom-left, where the line runs out (`flipped`: the layer's y runs down).
    static func barCorners(open: Bool, flipped: Bool) -> CACornerMask {
        let all: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        guard open, SidebarStyle.groupLineLayout == .joined, joinsBar else { return all }
        return all.subtracting(flipped ? .layerMinXMaxYCorner : .layerMinXMinYCorner)
    }
}
