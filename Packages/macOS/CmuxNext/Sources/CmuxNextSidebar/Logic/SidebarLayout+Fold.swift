import CoreGraphics

nonisolated extension SidebarLayout {
    /// This layout with `group` folded (`collapsed`) or opened, as `make` would lay it out, spliced in
    /// place: only the group's member rows are built, and the rows after it move by the height change.
    ///
    /// A fold is view state the sidebar owns (plans/cmux-next/state-ownership-DESIGN.md), so it never
    /// waits for the daemon and never lays the whole list out: its cost is the group's rows, not the
    /// list's. Nil when the fold cannot be spliced and the list must be laid out again: a filter, a
    /// drag gap or excluded item, Group by Folder, or a group this layout does not draw.
    ///
    /// - Parameters:
    ///   - group: The group as the model holds it (its members; `isCollapsed` is ignored).
    ///   - collapsed: The fold to show.
    ///   - section: The section that lists the group (its machine names the rows of another computer).
    ///   - base: The list's metrics (`options` resolves them, as in `make`).
    ///   - o: The options the list lays out with.
    func folding(_ group: SidebarGroup, collapsed: Bool, in section: SidebarSection, metrics base: SidebarLayoutMetrics,
                 options o: SidebarLayoutOptions) -> SidebarLayout? {
        var next = self
        return next.fold(group, collapsed: collapsed, in: section, metrics: base, options: o) ? next : nil
    }

    /// `folding`, in place: no copy of the rows when this layout is the only holder of them. False (unchanged) when
    /// the fold cannot be spliced.
    ///
    /// The rule is Rust's (`sidebar_layout_fold`, rule `fold`). It is sent only the rows it reads (the group's block)
    /// and the group with its section's subgroups, so a fold's cost stays the group's rows, not the list's. The rows
    /// after the block move here by the block's change in height.
    mutating func fold(_ group: SidebarGroup, collapsed: Bool, in section: SidebarSection, metrics base: SidebarLayoutMetrics,
                       options o: SidebarLayoutOptions) -> Bool {
        // Archived workspaces sinking to their group's end (`sinksArchived`, #66391) are placed by the full layout.
        guard !(o.sinksArchived && group.workspaces.contains(where: \.isArchived)),
              let headerIndex = position(of: .group(group.id)) else { return false }
        materializeProjectedGeometry()
        var end = headerIndex + 1
        while end < rows.count, rows[end].group == group.id, !rows[end].key.isGroupHeader { end += 1 }
        let block = rows[headerIndex..<end]
        let m = base.resolved(for: o)
        // The section as the rule reads it: this group and the groups nested under it (`has_subgroups`).
        var listed = section
        listed.nodes = section.nodes.filter {
            if case let .group(g) = $0 { g.id == group.id || g.parent == group.id } else { false }
        }
        let label = SidebarLayout.machineLabel(section, options: o)
        let request = SidebarLayoutWire.Request(rule: "fold", layout: .init(self, rows: block), metrics: base, options: .init(o),
                                                group: .init(group, machine: label, metrics: m, options: o), collapsed: collapsed,
                                                section: .init(listed, metrics: m, options: o))
        let members = Dictionary(group.workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let spliced = SidebarLayoutWire.call(request)?.sidebarRows(content: { id in members[id].map { o.rowContent($0, machine: label) } }),
              let folded = spliced.first, folded.key == .group(group.id) else { return false }
        let built = Array(spliced.dropFirst())
        // Where the list goes on after the block, open or folded: one row spacing under its last row.
        let oldEnd = (block.count > 1 ? block[end - 1] : block[headerIndex]).maxY
        let newEnd = (built.last ?? folded).maxY
        setRow(folded, at: headerIndex)
        replaceRows((headerIndex + 1)..<end, with: built, shiftingFollowingBy: newEnd - oldEnd)
        return true
    }

    /// The rows of `keys` (and of group `id`'s block and its section header), as a small layout: what a fold's
    /// animation reads of the layout before it (old frames, the folding header) without keeping every row.
    func excerpt(_ keys: some Sequence<SidebarRowKey>, group id: GroupID) -> SidebarLayout {
        // Positions, not row copies: the rows are already in y order, so sorting the picked positions orders them,
        // and the group's block (10,000 members in a huge group) is one contiguous range appended once.
        var positions = Set<Int>()
        for key in keys { if let at = position(of: key) { positions.insert(at) } }
        if let start = position(of: .group(id)) {
            positions.insert(start)
            var end = start + 1
            while end < rows.count, rows[end].group == id, !rows[end].key.isGroupHeader { end += 1 }
            positions.formUnion(start..<end)
            if let section = position(of: .section(rows[start].section)) { positions.insert(section) }
        }
        var layout = SidebarLayout(rows: positions.sorted().map { resolvedRow(at: $0) }, totalHeight: totalHeight, gapY: nil, gapHeight: 0, gapShift: 0)
        layout.rowSpacing = rowSpacing
        return layout
    }
}

nonisolated extension SidebarRowKey {
    /// A group's header row.
    var isGroupHeader: Bool { if case .group = self { true } else { false } }
}
