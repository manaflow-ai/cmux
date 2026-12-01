/// A set of the sections that only adds one loose workspace row (SIDEBAR INSERT 2: Cmd-N's stand-in row at the press,
/// a scripted create): the list splices that one row into the layout it shows (`SidebarLayout.insertLoose`) instead
/// of laying every row out again.
public nonisolated struct SidebarRowInsertion: Sendable {
    /// `SidebarModel.sectionsRevision` before the set and after it: the list splices only onto the layout it built at
    /// `from`, and only for the set that made `to`.
    let from: UInt64
    let to: UInt64
    /// `SidebarModel.contentRevision` after the set: a row patch since (in place, no structural set) changed the rows
    /// `section` holds, so the list lays out in full.
    let content: UInt64
    /// The section that lists the row, as the set left it.
    let section: SidebarSection
    /// The row's node index in `section`.
    let node: Int
    /// The inserted workspace.
    var workspace: SidebarWorkspace? {
        if case let .workspace(ws) = section.nodes[node] { ws } else { nil }
    }
}

nonisolated extension SidebarSection {
    /// Where `new` adds one loose workspace node to `old` with nothing else changed: the same sections in the same
    /// order, every other section equal, and in the one that changed the same shell and the same nodes but the one.
    /// Nil for any other change. One compare per node, no layout.
    static func looseInsertion(_ pair: RustSidebarSections.Pair) -> (section: Int, node: Int)? {
        pair.call("loose_insertion", as: RustSidebarSections.Place.self).map { ($0.section, $0.node) }
    }
}

/// A set of the sections that only takes one loose workspace row out (a close), or only moves one (a notification's
/// move to the top, a keyboard move, a scripted move): the list takes that row out of the layout it shows, and for a
/// move splices it back in at its new place (`SidebarLayout.removeLoose`, then `insertLoose`), instead of laying every
/// row out again (Leo 2026-11-04: interaction cost stays constant as workspaces grow).
public nonisolated struct SidebarRowRemoval: Sendable {
    /// `SidebarModel.sectionsRevision` before the set and after it (as `SidebarRowInsertion`).
    let from: UInt64
    let to: UInt64
    /// `SidebarModel.contentRevision` after the set.
    let content: UInt64
    /// The section that listed the row, as the removal leaves it (without the row).
    let section: SidebarSection
    /// The row's node index in `section` before the removal.
    let node: Int
    /// The workspace whose row goes.
    let workspace: SidebarWorkspace
    /// A move: the same workspace's row added back, onto the sections the removal leaves (its section as the set left it).
    let insertion: SidebarRowInsertion?
}

nonisolated extension SidebarSection {
    /// Where `new` takes one loose workspace node out of `old` with nothing else changed (`looseInsertion` the other
    /// way): its section and node index in `old`. Nil for any other change. One compare per node, no layout.
    static func looseRemoval(_ pair: RustSidebarSections.Pair) -> (section: Int, node: Int)? {
        pair.call("loose_removal", as: RustSidebarSections.Place.self).map { ($0.section, $0.node) }
    }

    /// Where `new` moves one loose workspace node of `old` (in its section or to another), with nothing else changed:
    /// the sections with the node taken out (`middle`), the removal in `old`, and the insertion `middle` to `new`.
    /// Nil for any other change. A few compares per node, no layout.
    static func looseMove(_ pair: RustSidebarSections.Pair)
        -> (middle: [SidebarSection], removal: (section: Int, node: Int), insertion: (section: Int, node: Int))? {
        guard let move = pair.call("loose_move", as: RustSidebarSections.Move.self) else { return nil }
        var middle = pair.old
        middle[move.removal.section].nodes.remove(at: move.removal.node)
        return (middle, (move.removal.section, move.removal.node), (move.insertion.section, move.insertion.node))
    }
}

/// A set of the sections that only adds and takes out loose workspace rows, several at once or across sections (the
/// daemon's batch of sessions started and ended, a row moved to another computer's list): the list takes each gone row
/// out of the layout it shows and splices each new one in (`SidebarLayout.removeLoose`, then `insertLoose`), instead of
/// laying every row out again (cmuxterm-hq#13493: at 10,789 sessions a full layout per change is O(sessions)).
public nonisolated struct SidebarLooseEdits: Sendable {
    /// One changed section: the rows it lost and gained.
    struct Section: Sendable {
        /// The section as the set left it.
        let section: SidebarSection
        /// The node indices, ascending, in the section before the set, of the rows it lost, and their workspaces.
        let removedNodes: [Int]
        let removed: [SidebarWorkspace]
        /// The node indices, ascending, in `section`, of the rows it gained.
        let insertedNodes: [Int]
    }

    /// `SidebarModel.sectionsRevision` before the set and after it (as `SidebarRowInsertion`).
    let from: UInt64
    let to: UInt64
    /// `SidebarModel.contentRevision` after the set.
    let content: UInt64
    let sections: [Section]
}

nonisolated extension SidebarSection {
    /// Where `new` only takes loose workspace nodes out of `old` and adds others, every other node equal and in the
    /// same order: per changed section, the node indices taken out (in `old`) and added (in `new`). A workspace that
    /// leaves one section for another is taken out of one and added to the other. Nil for any other change: a section's
    /// shell, a group, an item, a row's content, an order change inside a section, or a workspace taken out and added
    /// back in the same section. One compare per node of a changed section, no layout.
    static func looseEdits(_ pair: RustSidebarSections.Pair) -> [(section: Int, removed: [Int], inserted: [Int])]? {
        pair.call("loose_edits", as: RustSidebarSections.Edits.self)?.edits.map { ($0.section, $0.removed, $0.inserted) }
    }
}
