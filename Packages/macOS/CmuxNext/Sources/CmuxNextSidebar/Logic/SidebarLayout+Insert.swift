import CoreGraphics

// SIDEBAR INSERT 2 (profile cmux21, macOS 27, 120 Hz: Cmd-N's key turn laid every row out again for its one new row,
// `SidebarLayout.make` 1.1 ms at 50 rows and 4.6 ms at 200). A create's row is one loose workspace row: the layout the
// list shows takes it spliced in at its place, as `make` would lay it out, and the rows under it move down by its slot
// (one vector add of their y, as a group's fold). No other row is built again, so the cost is the new row's.
//
// The rule is Rust's (`sidebar_layout_fold`), run on the rows the layout's handle holds (`SidebarLayoutChange`): the
// change crosses with its own row and the nodes beside it, and only the new row comes back. Each insert and close
// used to send every node and every row of the row's section as JSON and decode every row back.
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
        guard let ws = insertion.workspace else { return false }
        let (section, k) = (insertion.section, insertion.node)
        // The one row's content, made once for its height and its row; no other row's is looked up or made.
        let content = o.splicedRowContent(ws, machine: SidebarLayout.machineLabel(section, options: o))
        // The nodes the rule reads: the one before the row, and the later ones up to the first a batch does not add
        // after it. At most the batch's size, never the section's.
        var beside: [SidebarLayoutChange.Neighbour] = [], later: [Int] = []
        if k > 0, k - 1 < section.nodes.count { beside.append(.init(k - 1, section.nodes[k - 1])) }
        var after = k + 1
        while after < section.nodes.count {
            beside.append(.init(after, section.nodes[after]))
            guard pending.contains(after) else { break }
            later.append(after)
            after += 1
        }
        let row = SidebarLayoutChange.RowRef(ws, height: base.resolved(for: o).height(for: content), treeFold: content.treeFold)
        let op = SidebarLayoutChange.Insert(section: .init(section), node: k, workspace: row, nodes: beside, pending: later,
                                            active: o.activeWorkspaceID?.rawValue, keycaps: !o.keycaps.isEmpty)
        guard SidebarLayoutChange(metrics: base, options: o).apply(op, rows: 1 + beside.count, earlier: true, to: &self,
                                                                   content: { $0 == ws.id ? content : nil }) else { return false }
        SidebarPerfCounters.add(.layoutRows)
        return true
    }

    /// Takes `removal`'s workspace row out of this layout, as `make(sections:metrics:options:)` lays out the sections
    /// without it (a close; a move's first half, `insertLoose` its second): the rows after it move up by its slot and
    /// the section's later rows count one node fewer before them. False (unchanged) when the row cannot be taken out
    /// and the list must be laid out again: the same cases as `insertLoose`, a section left with no row, or a row that
    /// is not its node's own row at the top level of the section in node order.
    mutating func removeLoose(_ removal: SidebarRowRemoval, metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> Bool {
        // A close ends no layout pass, so the row's content leaves the cache here; a move's row comes back and keeps it.
        if removal.insertion == nil { o.rowContents.forget(removal.workspace.id) }
        let op = SidebarLayoutChange.Remove(section: .init(removal.section), node: removal.node, workspace: .init(removal.workspace),
                                            active: o.activeWorkspaceID?.rawValue, keycaps: !o.keycaps.isEmpty)
        guard SidebarLayoutChange(metrics: base, options: o).apply(op, rows: 1, earlier: true, to: &self, content: { _ in nil }) else { return false }
        SidebarPerfCounters.add(.layoutRows)
        return true
    }
}
