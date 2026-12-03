import CmuxDomain

/// One workspace with what the list's order needs from the old value: the Mac's own sidebar
/// place, its pinned tile's place, and how recent it is among all rows.
struct WorkspaceEntry {
    var workspace: Workspace
    /// The Mac's place among the team's Macs.
    var macRank: Int
    var isMacOnline: Bool
    /// The Mac gives its sidebar order (`OldWorkspace.sidebarIndex` on any of its rows).
    var macHasOrder: Bool
    var sidebarIndex: Int?
    var pinIndex: Int?
    var groupID: String?
    /// The row's place by newest activity among every row (0: the newest).
    var recency: Int
}

/// The workspace list's order (`WorkspaceRepository.list(_:)`): the rows that need the person,
/// then the pinned ones, then the rest with each group's rows together, then each not-connected
/// Mac's last known rows, Mac by Mac.
///
/// The old layer keeps workspaces as one unordered array per Mac's list with the Mac's sidebar
/// places on each; the old Workspaces screen ordered them itself. This is that order as a pure
/// rule, so every list (any Mac, any search, either grouping) gets the same one.
enum WorkspaceOrdering {
    static func order(_ entries: [WorkspaceEntry], grouping: WorkspaceQuery.Grouping) -> [Workspace] {
        let online = entries.filter(\.isMacOnline)
        let needsYou = online.filter(\.workspace.needsYou).sorted { $0.recency < $1.recency }
        let pinned = online.filter { !$0.workspace.needsYou && $0.workspace.isPinned }.sorted { a, b in
            if a.macRank != b.macRank { return a.macRank < b.macRank }
            if a.pinIndex != b.pinIndex { return (a.pinIndex ?? .max) < (b.pinIndex ?? .max) }
            return a.recency < b.recency
        }
        let rest = online.filter { !$0.workspace.needsYou && !$0.workspace.isPinned }.sorted(by: inMacOrder)
        // A Mac that is not connected: its last known rows, as that Mac last ordered them.
        let offline = entries.filter { !$0.isMacOnline }.sorted { a, b in
            a.macRank != b.macRank ? a.macRank < b.macRank : inMacOrder(a, b)
        }
        return (needsYou + pinned + together(rest, grouping) + offline).map(\.workspace)
    }

    /// The Macs that give their sidebar order first, Mac by Mac in that order; then the rows of
    /// the Macs that give none, most recent activity first.
    private static func inMacOrder(_ a: WorkspaceEntry, _ b: WorkspaceEntry) -> Bool {
        if a.macHasOrder != b.macHasOrder { return a.macHasOrder }
        guard a.macHasOrder else { return a.recency < b.recency }
        if a.macRank != b.macRank { return a.macRank < b.macRank }
        if a.sidebarIndex != b.sidebarIndex { return (a.sidebarIndex ?? .max) < (b.sidebarIndex ?? .max) }
        return a.recency < b.recency
    }

    /// Keeps the order, with each group's rows (or, grouped by folder, each folder's) right after
    /// the group's first row.
    private static func together(_ rows: [WorkspaceEntry], _ grouping: WorkspaceQuery.Grouping) -> [WorkspaceEntry] {
        func key(_ row: WorkspaceEntry) -> String? {
            switch grouping {
            case .none: row.groupID.map { "\(row.workspace.macID)/\($0)" }
            case .folder: row.workspace.directory.map { "\(row.workspace.macID)/\($0)" }
            }
        }
        var members: [String: [WorkspaceEntry]] = [:]
        for row in rows {
            if let key = key(row) { members[key, default: []].append(row) }
        }
        var ordered: [WorkspaceEntry] = []
        ordered.reserveCapacity(rows.count)
        for row in rows {
            guard let key = key(row) else {
                ordered.append(row)
                continue
            }
            // The group's rows go where its first row is; the later ones were placed with it.
            if let group = members.removeValue(forKey: key) { ordered.append(contentsOf: group) }
        }
        return ordered
    }

    /// Whether a row matches a search: its name, branch, folder, Mac name or an agent tab's title.
    static func matches(_ workspace: Workspace, _ search: String) -> Bool {
        if search.isEmpty { return true }
        if workspace.name.localizedCaseInsensitiveContains(search) || workspace.macName.localizedCaseInsensitiveContains(search) {
            return true
        }
        if workspace.branch?.localizedCaseInsensitiveContains(search) == true { return true }
        if workspace.directory?.localizedCaseInsensitiveContains(search) == true { return true }
        return workspace.tabs.contains { $0.kind == .agentChat && $0.title.localizedCaseInsensitiveContains(search) }
    }
}
