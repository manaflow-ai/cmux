import CmuxNextDesign
import CoreGraphics

/// A list's fold: a group's members, or a section's loose rows, that fold behind one row at the list's end.
public nonisolated struct SidebarDoneFoldID: Hashable, Sendable {
    /// What a fold holds.
    public enum Kind: Hashable, Sendable {
        /// Workspaces marked Done: the "Done (N)" row.
        case done
        /// Settled chats (`sidebar.settleFinished`, ``SidebarLayoutOptions/settled``): the "Settled (N)" row, before the
        /// Done row.
        case settled
        /// Archived workspaces: the "Archived (N)" row, after the Done row (Lawrence 18470, gallery pick V2).
        case archived
        /// The Projects list's own "Show N more" row past its first groups (`SidebarLayout+Recents`).
        case projects
    }

    public var section: SectionID
    /// The group whose members fold; nil for the section's loose rows.
    public var group: GroupID?
    /// What the fold holds; ``Kind/done`` by default.
    public var kind: Kind
    /// Group by Folder's folder whose rows fold (only ``Kind/settled`` folds there); nil for every other list.
    public var folder: String?

    public init(section: SectionID, group: GroupID?, kind: Kind = .done, folder: String? = nil) {
        self.section = section
        self.group = group
        self.kind = kind
        self.folder = folder
    }

    /// The Projects list's "Show N more" row (`SidebarLayout+Recents`); its open state is kept with the other lists'.
    public static let projects = SidebarDoneFoldID(section: .pinned, group: nil, kind: .projects)

    /// The same list's fold of `kind`.
    func of(_ kind: Kind) -> SidebarDoneFoldID { SidebarDoneFoldID(section: section, group: group, kind: kind, folder: folder) }
}

nonisolated extension SidebarLayoutOptions {
    /// Whether `ws` draws behind its list's "Settled (N)" row: a settled chat (``settled``), not the active one, and
    /// not while a filter shows matches where they are or the session tree nests rows.
    func settles(_ ws: SidebarWorkspace) -> Bool {
        !settled.isEmpty && settled.contains(ws.id) && ws.id != activeWorkspaceID && filterMatches == nil
            && (sessionTree == nil || sessionTree?.hidesStarted == true)
    }

    /// Clears every fold a drag or an external drop unfolds: Done, Archived and Settled. Archived rows stay
    /// out of the sidebar (``archiveSection``): a drag never draws them back (cmux#51635).
    mutating func unfoldsAll() {
        (foldsDone, foldsArchived) = (false, false)
        settled = []
    }
}

// The "Done (N)" fold (Leo's sidebar organization): workspaces the person marked Done
// (`SidebarTaskStatus.done`) leave their place and list behind one row at the end of their group or list, in their
// manual order; the row opens them below it. Archived workspaces (`isArchived`, `foldsArchived`) do the same behind an
// "Archived (N)" row after it (Lawrence 18470: "better ui for archived stuff instead of just greying them out"; it
// took a dimmed row each). The model's order never changes: only the drawn order does.
nonisolated extension SidebarLayout {
    /// The index `foldingDone` gives the "Done (N)" row's entry (its depth is the fold's count).
    static let doneFoldIndex = -1
    /// The index `foldingDone` gives the "Show N more" row's entry (its depth is the count; 0 once opened: "Show fewer").
    static let showMoreIndex = -2
    /// The index `foldingDone` gives the "Archived (N)" row's entry (its depth is the fold's count).
    static let archivedFoldIndex = -3
    /// The index `foldingDone` gives the "Settled (N)" row's entry (its depth is the fold's count).
    static let settledFoldIndex = -4

<<<<<<< Updated upstream
    /// `drawn` with its folds: Rust `sidebar_list_rules` rule `fold` (Done, Settled, Archived and "Show N more" entries
    /// at the list's end). `limits` names the entries the row limit counts and may hide.
    static func foldingDone(_ drawn: [(index: Int, depth: Int)], workspace: (Int) -> SidebarWorkspace?, fold id: SidebarDoneFoldID,
                            limits: (Int) -> Bool = { _ in true }, options o: SidebarLayoutOptions) -> [(index: Int, depth: Int)] {
        guard o.filterMatches == nil else { return drawn }
        let indices = 0..<((drawn.map { $0.index }.max() ?? -1) + 1)
        let rule = ListRule(rule: "fold", drawn: entries(drawn), workspaces: indices.map { workspace($0).map(ListWorkspace.init) },
                            limits: indices.map(limits), options: ListOptions(o, list: id))
        return rules(rule)?.drawn?.map { ($0.index, $0.depth) } ?? drawn
    }

    /// Whether a drag of `dragged` unfolds every list: Rust rule `dragUnfolds`. `workspace` looks up the session tree's
    /// lineage by id.
    static func dragUnfolds(_ dragged: [SidebarWorkspace], workspace: (WorkspaceID) -> SidebarWorkspace? = { _ in nil },
                            options o: SidebarLayoutOptions) -> Bool {
        guard o.foldsDone || o.foldsArchived || o.archiveSection || !o.settled.isEmpty, o.filterMatches == nil else { return false }
        let lineage = Set((o.sessionTree?.parents ?? [:]).flatMap { [$0.key, $0.value] }).sorted { $0.rawValue < $1.rawValue }
        let rule = ListRule(rule: "dragUnfolds", workspaces: lineage.compactMap { workspace($0).map(ListWorkspace.init) },
                            options: ListOptions(o, list: nil, parents: true), dragged: dragged.map(ListWorkspace.init))
        return rules(rule)?.unfolds ?? true
    }

    /// `gapEntry`'s answer when the gap opens after the list's last drawn entry.
    static let gapAtEnd = Int.min

    /// The `drawn` entry a drop gap opens before in a list whose drawn order is not its model order: Rust rule
    /// `gapEntry`. Nil when the list draws in model order or the gap is elsewhere.
    static func gapEntry(_ drawn: [(index: Int, depth: Int)], gap: DropPosition?, section: SectionID, group: GroupID?, count: Int) -> Int? {
        guard let gap else { return nil }
        let rule = ListRule(rule: "gapEntry", drawn: entries(drawn), gap: ListGap(section: "\(gap.section)", group: gap.group?.rawValue, index: gap.index),
                            section: "\(section)", group: group?.rawValue, count: count)
        guard let reply = rules(rule) else { return nil }
        return reply.atEnd == true ? gapAtEnd : reply.entry
    }

    private static func entries(_ drawn: [(index: Int, depth: Int)]) -> [ListEntry] { drawn.map { ListEntry(index: $0.index, depth: $0.depth) } }
    private static func rules(_ rule: ListRule) -> ListReply? { RustSidebarClient.call("sidebar_list_rules", rule, as: ListReply.self) }

=======
    /// `drawn` with the workspaces marked Done moved behind one fold entry (`doneFoldIndex`) at the end, and after it
    /// when the person opened the fold; then, past `rowLimit`, the rest behind a "Show N more" entry (`limiting`).
    /// Unchanged while filtering (a match shows where it is). With the session tree a top-level row moves with the
    /// rows nested under it (its run): a Done root takes its subtree into the fold, a nested row stays under its parent.
    /// The active workspace keeps its place, and so does a run that holds it.
    /// `limits` names the entries the limit counts and may hide: a section's groups and items always show.
    static func foldingDone(_ drawn: [(index: Int, depth: Int)], workspace: (Int) -> SidebarWorkspace?, fold id: SidebarDoneFoldID,
                            limits: (Int) -> Bool = { _ in true }, options o: SidebarLayoutOptions) -> [(index: Int, depth: Int)] {
        guard o.filterMatches == nil else { return drawn }
        var shown: [[(index: Int, depth: Int)]] = []
        var done: [[(index: Int, depth: Int)]] = []
        var settled: [[(index: Int, depth: Int)]] = []
        var archived: [[(index: Int, depth: Int)]] = []
        for run in runs(drawn) {
            let holdsActive = run.contains { workspace($0.index)?.id == o.activeWorkspaceID }
            let ws = workspace(run[0].index)
            if o.foldsArchived, let ws, ws.isArchived, !holdsActive {
                archived.append(run)
            } else if o.foldsDone, let ws, ws.taskStatus == .done, !holdsActive {
                done.append(run)
            } else if let ws, o.settles(ws), !holdsActive {
                settled.append(run)
            } else {
                shown.append(run)
            }
        }
        var listed = limiting(shown, workspace: workspace, limits: limits, list: id, options: o)
        // Settled chats close the list's working rows: their own row first, then the Done and Archived rows.
        if !settled.isEmpty {
            let folded = Array(settled.joined())
            listed += [(settledFoldIndex, folded.count)] + (o.openDoneFolds.contains(id.of(.settled)) ? folded : [])
        }
        if !done.isEmpty {
            let folded = Array(done.joined())
            listed += [(doneFoldIndex, folded.count)] + (o.openDoneFolds.contains(id.of(.done)) ? folded : [])
        }
        if !archived.isEmpty {
            let folded = Array(archived.joined())
            listed += [(archivedFoldIndex, folded.count)] + (o.openDoneFolds.contains(id.of(.archived)) ? folded : [])
        }
        return listed
    }

    /// `drawn` cut into runs: each top-level entry (depth 0) with the nested entries drawn right after it.
    /// Without the session tree every entry is its own run.
    static func runs(_ drawn: [(index: Int, depth: Int)]) -> [[(index: Int, depth: Int)]] {
        var runs: [[(index: Int, depth: Int)]] = []
        for entry in drawn {
            if entry.depth > 0, !runs.isEmpty { runs[runs.count - 1].append(entry) } else { runs.append([entry]) }
        }
        return runs
    }

    /// `shown` past `rowLimit` rows (`sidebar.groupRowLimit`): the first ones, those that need you and the active one,
    /// then a "Show N more" entry for the rest; opened, every row then a "Show fewer" entry. A list one row over the
    /// limit shows whole: a row that hides one row saves nothing. A run (`runs`) counts, stays or hides as one row.
    private static func limiting(_ shown: [[(index: Int, depth: Int)]], workspace: (Int) -> SidebarWorkspace?, limits: (Int) -> Bool,
                                 list id: SidebarDoneFoldID, options o: SidebarLayoutOptions) -> [(index: Int, depth: Int)] {
        let all = Array(shown.joined())
        let limited = shown.filter { limits($0[0].index) }.count
        guard o.rowLimit > 0, limited > o.rowLimit + 1 else { return all }
        if o.openShowMore.contains(id) { return all + [(showMoreIndex, 0)] }
        var kept: [(index: Int, depth: Int)] = []
        var hidden = 0
        var n = 0
        for run in shown {
            guard limits(run[0].index) else { kept += run; continue }
            let stays = run.contains { entry in
                workspace(entry.index).map { $0.id == o.activeWorkspaceID || $0.agentChip == .needsYou } ?? false
            }
            if n < o.rowLimit || stays { kept += run } else { hidden += run.count }
            n += 1
        }
        return hidden == 0 ? all : kept + [(showMoreIndex, hidden)]
    }

    /// Whether a drag of `dragged` unfolds every list: it carries a row the fold would hide or draw below it (marked
    /// Done, not the active one). Such a row would leave its slot (`displayLayout` slides the dragged rows as one), or
    /// make or drop a "Done (N)" row the drag's base rows lack, so the drag draws as it did before it kept the folds.
    /// A drag of rows that never fold keeps them: it moves no fold row and changes no fold's count. Archived rows
    /// (`foldsArchived`, or the Archive section) and settled chats fold the same way.
    /// With the session tree the fold moves runs (`foldingDone`), so a drag also unfolds when it carries a row under a
    /// folding ancestor (that root's run folds with it, and with the dragged row gone from the base rows a run that held
    /// the active row folds too), or when a folding row sits under a dragged one (the base rows lack its parent, so it
    /// draws as a top-level row the fold takes). `workspace` looks those rows up by id (the model's); the walk
    /// follows `parents` across lists, so it may unfold a drag the fold would not move: that drag draws as it did
    /// before drags kept the folds, never with a moved row.
    static func dragUnfolds(_ dragged: [SidebarWorkspace], workspace: (WorkspaceID) -> SidebarWorkspace? = { _ in nil },
                            options o: SidebarLayoutOptions) -> Bool {
        guard o.foldsDone || o.foldsArchived || o.archiveSection || !o.settled.isEmpty, o.filterMatches == nil else { return false }
        let folds: (SidebarWorkspace) -> Bool = {
            $0.id != o.activeWorkspaceID
                && ((o.foldsDone && $0.taskStatus == .done) || ((o.foldsArchived || o.archiveSection) && $0.isArchived) || o.settles($0))
        }
        if dragged.contains(where: folds) { return true }
        guard let parents = o.sessionTree?.parents, !parents.isEmpty else { return false }
        // `id`'s parent chain, nearest first, cycle-safe.
        func ancestors(of id: WorkspaceID) -> [WorkspaceID] {
            var seen: Set<WorkspaceID> = [id]
            var found: [WorkspaceID] = []
            var next = parents[id]
            while let parent = next, seen.insert(parent).inserted {
                found.append(parent)
                next = parents[parent]
            }
            return found
        }
        let ids = Set(dragged.map(\.id))
        if ids.contains(where: { id in ancestors(of: id).contains { workspace($0).map(folds) ?? false } }) { return true }
        return parents.keys.contains { child in
            !ids.contains(child) && ancestors(of: child).contains(where: ids.contains) && (workspace(child).map(folds) ?? false)
        }
    }

    /// `gapEntry`'s answer when the gap opens after the list's last drawn entry.
    static let gapAtEnd = Int.min

    /// The `drawn` entry a drop gap opens before in a list whose drawn order is not its model order: one that draws a
    /// fold (a drag keeps the folds) or nests rows (the session tree's lineage). The dropped row (never Done, started
    /// by no agent) draws as a top-level row in model order, after every run (`runs`) whose root comes before it, so
    /// the gap opens before the first drawn top-level row whose model index is at or past the gap's, else before the
    /// first fold row, else after the last entry (`gapAtEnd`). A hidden index between two drawn rows, an index nested
    /// under an earlier root (#28103 review: `[parent, other, child]` draws `[parent, child, other]`, and a drop at
    /// child's index lands after `other`), the list's end and, with a fold open, an index of a Done row drawn below
    /// the fold all open the gap where the row will show. Nil when the list draws in model order or the gap is
    /// elsewhere (`openGapIfNeeded` places it by model index, as before).
    static func gapEntry(_ drawn: [(index: Int, depth: Int)], gap: DropPosition?, section: SectionID, group: GroupID?, count: Int) -> Int? {
        guard let gap, gap.section == section, gap.group == group, gap.index <= count,
              drawn.contains(where: { $0.index < 0 || $0.depth > 0 }) else { return nil }
        // Shown runs come first, by their roots' model order, then the fold rows and an open fold's rows (`foldingDone`).
        // A fold entry's `depth` is its count, so it is told apart by its index alone.
        return drawn.first { $0.index < 0 || ($0.depth == 0 && $0.index >= gap.index) }?.index ?? gapAtEnd
    }

>>>>>>> Stashed changes
    /// Appends the row of a `foldingDone` entry (`doneFoldIndex`, `settledFoldIndex`, `archivedFoldIndex` or `showMoreIndex`) at `y`: one
    /// line, as a document item's row.
    static func appendFold(_ entry: Int, _ list: SidebarDoneFoldID, count: Int, parent: Int?, color: GroupColor?, last: Bool,
                           options o: SidebarLayoutOptions, to rows: inout [SidebarRow], y: inout CGFloat, metrics m: SidebarLayoutMetrics) {
        let more = entry == showMoreIndex
        let id = list.of(entry == archivedFoldIndex ? .archived : entry == settledFoldIndex ? .settled : .done)
        let open = more ? o.openShowMore.contains(id) : o.openDoneFolds.contains(id)
        let content = WorkspaceRowContent()
        let h = m.height(for: content)
        rows.append(SidebarRow(
            key: more ? .showMore(id) : .doneFold(id), y: y, height: h, section: id.section, group: id.group, siblingIndex: 0,
            parentIndex: parent, isLastInGroup: last, isCollapsed: !open, childCount: count, groupColor: color, content: content
        ))
        y += h + m.rowSpacing
    }

    /// The groups a filter keeps for the path to a match: Rust rule `pathToMatch`.
    static func pathToMatch(_ section: SidebarSection, visible: (SidebarWorkspace) -> Bool) -> Set<GroupID> {
        let groups = section.nodes.compactMap { node -> ListMatchGroup? in
            guard case let .group(group) = node else { return nil }
            return ListMatchGroup(id: group.id.rawValue, parent: group.parent?.rawValue, visible: group.workspaces.contains(where: visible))
        }
        guard groups.contains(where: \.visible) else { return [] }
        return Set((rules(ListRule(rule: "pathToMatch", groups: groups))?.path ?? []).map(GroupID.init))
    }
}
