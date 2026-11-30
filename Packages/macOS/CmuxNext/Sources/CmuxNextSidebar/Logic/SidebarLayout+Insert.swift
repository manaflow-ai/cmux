import CoreGraphics

// SIDEBAR INSERT 2 (profile cmux21, macOS 27, 120 Hz: Cmd-N's key turn laid every row out again for its one new row,
// `SidebarLayout.make` 1.1 ms at 50 rows and 4.6 ms at 200). A create's row is one loose workspace row: the layout the
// list shows takes it spliced in at its place, as `make` would lay it out, and the rows under it move down by its slot
// (one vector add of their y, as a group's fold). No other row is built again, so the cost is the new row's.
nonisolated extension SidebarLayout {
    /// Splices `insertion`'s workspace row into this layout, as `make(sections:metrics:options:)` lays it out with the
    /// row added to the sections; the rows after it move down by its slot and the section's later rows count one more
    /// node before them. False (unchanged) when the row cannot be spliced and the list must be laid out again: a
    /// filter, a drag, Group by Status, Folder or Recents, a row limit, the chat history, a row that folds (Done,
    /// archived), a section that showed no row, or no drawn neighbour row to place it by. Under the session tree
    /// (lineage nesting, on by default) only a row no session started and that started none (`splicesUnderTree`).
    ///
    /// - Parameters:
    ///   - insertion: The set that added the row (its section as the set left it, and the row's node index).
    ///   - base: The list's metrics (`options` resolves them, as in `make`).
    ///   - o: The options the list lays out with; the layout was made with the same ones.
    ///   - pending: Later nodes of the section a batch (`SidebarLooseEdits`) splices in after this one, in node order: no
    ///     row has them yet, so the row goes before the first later node that has one.
    mutating func insertLoose(_ insertion: SidebarRowInsertion, metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions,
                              pending: Set<Int> = []) -> Bool {
        let section = insertion.section
        let m = base.resolved(for: o)
        let label = SidebarRowIndex.machineLabel(section, options: o)
        var fields: [String: SidebarJSON] = [
            "section": SidebarLayoutWire.section(section, metrics: m, options: o), "node": .number(Double(insertion.node)),
        ]
        if let ws = insertion.workspace { fields["workspace"] = SidebarLayoutWire.workspace(ws, machine: label, metrics: m, options: o) }
        return splice(rule: "insert_loose", in: section.id, [
            "insertion": .object(fields), "pending": .array(pending.sorted().map { .number(Double($0)) }),
        ], metrics: base, options: o) { id in
            insertion.workspace.flatMap { $0.id == id ? o.rowContent($0, machine: label) : nil }
        }
    }

    /// Takes `removal`'s workspace row out of this layout, as `make(sections:metrics:options:)` lays out the sections
    /// without it (a close; a move's first half, `insertLoose` its second): the rows after it move up by its slot and
    /// the section's later rows count one node fewer before them. False (unchanged) when the row cannot be taken out
    /// and the list must be laid out again: the same cases as `insertLoose`, a section left with no row, or a row that
    /// is not its node's own row at the top level of the section in node order.
    mutating func removeLoose(_ removal: SidebarRowRemoval, metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> Bool {
        let m = base.resolved(for: o)
        let label = SidebarRowIndex.machineLabel(removal.section, options: o)
        return splice(rule: "remove_loose", in: removal.section.id, [
            "removal": .object([
                "section": SidebarLayoutWire.section(removal.section, metrics: m, options: o), "node": .number(Double(removal.node)),
                "workspace": SidebarLayoutWire.workspace(removal.workspace, machine: label, metrics: m, options: o),
            ]),
        ], metrics: base, options: o) { _ in nil }
    }

    /// One loose-row rule of `sidebar_layout_fold` over `section`'s rows: the rule reads and renumbers only the
    /// section's rows (its header, its nodes' rows, its folds), so only those go out and come back, and the rows after
    /// them move here by the change in height. A row the reply keeps takes the content it drew; a new one `content`.
    private mutating func splice(rule: String, in section: SectionID, _ request: [String: SidebarJSON], metrics base: SidebarLayoutMetrics,
                                 options o: SidebarLayoutOptions, content: (WorkspaceID) -> WorkspaceRowContent?) -> Bool {
        let window = sectionRows(section)
        var fields = request
        fields["layout"] = SidebarLayoutWire.layout(self, rows: rows[window])
        fields["metrics"] = SidebarLayoutWire.metrics(base)
        fields["options"] = SidebarLayoutWire.options(o)
        fields["keycaps"] = .bool(!o.keycaps.isEmpty)
        guard let reply = SidebarLayoutWire.call("sidebar_layout_fold", rule: rule, fields), reply != .null,
              case let .object(l) = reply, let total = l["totalHeight"]?.double else { return false }
        let drawn = Dictionary(rows[window].compactMap { row in row.content.map { (row.key, $0) } }, uniquingKeysWith: { first, _ in first })
        guard let spliced = SidebarLayoutWire.readRows(reply, content: { id in drawn[.workspace(id)] ?? content(id) }) else { return false }
        replaceRows(window, with: spliced, shiftingFollowingBy: CGFloat(total) - totalHeight)
        SidebarPerfCounters.add(.layoutRows)
        return true
    }

    /// The positions of `section`'s rows: contiguous, from its header (or first row) to its last.
    private func sectionRows(_ section: SectionID) -> Range<Int> {
        guard let first = position(of: .section(section)) ?? rows.firstIndex(where: { $0.section == section }) else {
            return rows.endIndex..<rows.endIndex
        }
        var end = first
        while end < rows.count, rows[end].section == section { end += 1 }
        return first..<end
    }
}
