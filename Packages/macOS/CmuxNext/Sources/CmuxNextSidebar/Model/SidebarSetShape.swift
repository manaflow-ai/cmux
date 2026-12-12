/// What one structural set of the sidebar changed, in one word, for the list's count of why a reload laid out every
/// row (`SidebarListView.fullReloadReason`, `reload_full@<reason>` in `debug.sidebar_perf`). It decides nothing: no
/// rule reads it. It is found from the set's changed windows (`RustSidebarSections.Pair.changes`), so it reads the
/// nodes that changed, never every row.
nonisolated struct SidebarSetShape: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// The model published the set as one added top-level row (`SidebarModel.rowInsertion`).
        case oneInsert = "one_insert"
        /// One closed or moved top-level row (`SidebarModel.rowRemoval`).
        case oneRemoval = "one_removal"
        /// Several added and closed top-level rows (`SidebarModel.rowEdits`).
        case edits
        /// One group's members: one more, one fewer, the same ones in another order, more than one added or closed.
        case memberCreate = "member_create"
        case memberClose = "member_close"
        case memberMove = "member_move"
        case memberBatch = "member_batch"
        /// One group's members, each in its place: the content of one changed in a way that moves rows.
        case memberContent = "member_content"
        /// One group's link, tab or app members.
        case memberItems = "member_items"
        /// The members of more than one group, every group and top-level row in its place (a move to another group).
        case memberAcrossGroups = "member_across_groups"
        /// Members and top-level rows, every group in its place (a move between a group and the top level).
        case memberAndTopLevel = "member_and_top_level"
        /// One group's own fields (name, colour, fold, pin), its members as they were.
        case groupShell = "group_shell"
        /// A group added, closed or moved.
        case groupNodes = "group_nodes"
        /// Top-level rows only, in a way no loose-row rule took (the rule answered nothing).
        case topLevel = "top_level_unmatched"
        /// Top-level rows, each in its place: the content of one changed in a way that moves rows.
        case contentMovesRow = "content_moves_row"
        /// Link, tab or app rows at the top level.
        case items
        /// A section's own fields (title, fold), or another number of sections.
        case sectionShell = "section_shell"
        case sectionCount = "section_count"
        /// More than one of the above.
        case mixed
        /// Any set while a filter is on (the rules are off then).
        case filter
    }

    /// The revisions the set took the sections from and to (`SidebarModel.sectionsRevision`).
    var from: UInt64, to: UInt64
    /// `SidebarModel.contentRevision` right after the set: a row patch since moves it on.
    var content: UInt64
    var kind: Kind
}

nonisolated extension SidebarSetShape.Kind {
    /// The kind of a set the model published no row record for.
    static func unmatched(_ pair: RustSidebarSections.Pair) -> SidebarSetShape.Kind {
        guard let changes = pair.changes else { return .sectionCount }
        var found: SidebarSetShape.Kind?
        for (s, change) in changes.enumerated() where !change.isSame {
            let kind = change.sameShell
                ? window(pair.old[s].nodes[change.window.range(in: change.oldCount)],
                         pair.new[s].nodes[change.window.range(in: change.newCount)])
                : SidebarSetShape.Kind.sectionShell
            if let found, found != kind { return .mixed }
            found = kind
        }
        return found ?? .mixed
    }

    /// The kind of one section's changed window: the nodes between the first and the last that differ.
    private static func window(_ old: ArraySlice<SidebarNode>, _ new: ArraySlice<SidebarNode>) -> SidebarSetShape.Kind {
        // Node for node the same rows and groups in the same places: only what is inside them differs.
        if old.count == new.count {
            var groups: [SidebarSetShape.Kind] = [], inPlace = true, items = false
            for (before, after) in zip(old, new) {
                switch (before, after) {
                case let (.workspace(a), .workspace(b)) where a.id == b.id: break
                case let (.group(a), .group(b)) where a.id == b.id: if a != b { groups.append(group(a, b)) }
                case let (.item(a), .item(b)) where a.id == b.id: if a != b { items = true }
                default: inPlace = false
                }
                if !inPlace { break }
            }
            if inPlace {
                if items { return groups.isEmpty ? .items : .mixed }
                guard let first = groups.first else { return .contentMovesRow }
                if groups.count == 1 { return first }
                return groups.allSatisfy(\.isMembers) ? .memberAcrossGroups : .mixed
            }
        }
        // Rows or groups added, closed or moved. With every group still there in its order, only rows moved.
        let (before, after) = (groupIDs(old), groupIDs(new))
        if before.isEmpty, after.isEmpty {
            return old.contains(where: \.isItem) || new.contains(where: \.isItem) ? .items : .topLevel
        }
        return before == after ? .memberAndTopLevel : .groupNodes
    }

    /// The kind of a change inside one group.
    private static func group(_ before: SidebarGroup, _ after: SidebarGroup) -> SidebarSetShape.Kind {
        var (a, b) = (before, after)
        (a.workspaces, b.workspaces, a.items, b.items) = ([], [], [], [])
        guard a == b else { return .groupShell }
        guard before.items == after.items else { return .memberItems }
        switch after.workspaces.count - before.workspaces.count {
        case 1: return .memberCreate
        case -1: return .memberClose
        case 0: return zip(before.workspaces, after.workspaces).allSatisfy { $0.id == $1.id } ? .memberContent : .memberMove
        default: return .memberBatch
        }
    }

    private static func groupIDs(_ nodes: ArraySlice<SidebarNode>) -> [GroupID] {
        nodes.compactMap { if case let .group(group) = $0 { group.id } else { nil } }
    }

    private var isMembers: Bool {
        switch self {
        case .memberCreate, .memberClose, .memberMove, .memberBatch, .memberContent: true
        default: false
        }
    }
}

private nonisolated extension SidebarNode {
    var isItem: Bool { if case .item = self { true } else { false } }
}

extension SidebarSetShape {
    /// The shape of the set that moved `model`'s sections on from revision `from`; nil when it moved nothing (the
    /// store skips an unchanged set). `record`: the row record the model published for the set, when it did.
    @MainActor static func of(_ pair: RustSidebarSections.Pair, from: UInt64, in model: SidebarModel, record: Kind?) -> SidebarSetShape? {
        guard model.sectionsRevision != from else { return nil }
        return SidebarSetShape(from: from, to: model.sectionsRevision, content: model.contentRevision,
                               kind: record ?? (model.filterText.isEmpty ? .unmatched(pair) : .filter))
    }
}
