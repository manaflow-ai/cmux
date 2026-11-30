public import CmuxNextDesign

/// One session blocked on you, in the session tree's needs-you tray.
public nonisolated struct SidebarNeedsYouItem: Hashable, Sendable, Identifiable {
    public nonisolated enum Reason: Hashable, Sendable {
        /// A question or a permission waits for you.
        case waiting
        /// Its last turn failed, or its agent is gone.
        case failed
    }

    public let id: WorkspaceID
    public let title: String
    /// The titles of the sessions that started it, top first ("Release week", "Settings pass").
    public let path: [String]
    public let reason: Reason
    /// What a hook said it waits for (a permission, a question, a sign-in), when it said.
    public let kind: StatusBlockedKind?

    public init(id: WorkspaceID, title: String, path: [String], reason: Reason, kind: StatusBlockedKind? = nil) {
        (self.id, self.title, self.path, self.reason, self.kind) = (id, title, path, reason, kind)
    }
}

/// The session tree's needs-you tray (`sidebar.sessionTree`, Leo 2026-10-18): only what is blocked
/// on you (a question or a permission waiting, a failure), in the order the tree draws its rows, with
/// the path to each, and a count of finished sessions you have not read. Running, idle and merely
/// unread sessions never enter the list; a folded parent never hides an item. Empty without the tree.
public nonisolated struct SidebarNeedsYou: Hashable, Sendable {
    public typealias RowPatch = (before: SidebarWorkspace, after: SidebarWorkspace)

    public var items: [SidebarNeedsYouItem] = []
    /// Finished sessions with output you have not read: a count, never an item.
    public var unread = 0
    /// The first of them in drawn order, where the count's click goes.
    public var firstUnread: WorkspaceID?

    public init() {}

    public var isEmpty: Bool { items.isEmpty && unread == 0 }

    /// The tree the tray reads: the drawn one while `sidebar.sessionTree` is on, else none. Lineage nesting (on by
    /// default, #28103) sets the tree for everyone, but the tray stays the session tree's own (router review on
    /// #28103 at 4a493007): nesting alone draws no tray and no bottom inset.
    public static func trayTree(_ drawn: SidebarSessionTreeState?, sessionTree: Bool) -> SidebarSessionTreeState? {
        sessionTree ? drawn : nil
    }

    /// Whether a row patch can change the tray's blocked, failed or finished-unread projection.
    /// Lane transitions arrive through `SidebarSessionTreeState` itself; row patches still carry
    /// unread changes and hook-reported waiting or failure for workspaces without a lane.
    /// Decided by `sidebar_rules` `needs_you_refresh` (cmux-layout-reducer).
    public static func shouldRefresh(for changes: [RowPatch], tree: SidebarSessionTreeState?) -> Bool {
        guard let tree, !changes.isEmpty else { return false }
        struct Side: Encodable {
            let unread: Bool
            let state: String
            let title: String
            let kind: String?
            init(_ ws: SidebarWorkspace, tree: SidebarSessionTreeState) {
                unread = ws.unread.isUnread
                state = SidebarNeedsYou.wire(SidebarAgentState.of(ws, lane: tree.states[ws.id]))
                title = ws.title
                kind = ws.activity.blockedKind?.rawValue
            }
        }
        struct Patch: Encodable { let before: Side; let after: Side }
        struct Request: Encodable { let rule = "needs_you_refresh"; let changes: [Patch] }
        struct Reply: Decodable { let refresh: Bool }
        let request = Request(changes: changes.map { Patch(before: Side($0.before, tree: tree), after: Side($0.after, tree: tree)) })
        return RustSidebarClient.call("sidebar_rules", request, as: Reply.self)?.refresh ?? true
    }

    /// The tray over `sections`, as the tree draws them. Swift walks the rows in drawn order; `sidebar_rules` `needs_you`
    /// picks the items, their paths and the unread count.
    public static func make(_ sections: [SidebarSection], tree: SidebarSessionTreeState?) -> SidebarNeedsYou {
        var result = SidebarNeedsYou()
        guard let tree else { return result }
        var titles: [String: String] = [:]
        for ws in sections.flatMap(\.workspaces) where titles[ws.id.rawValue] == nil { titles[ws.id.rawValue] = ws.title }
        var visited: [SidebarWorkspace] = []
        // Each list as the tree draws it with every fold open: loose rows, and each group's members in its place.
        for section in sections {
            let nodes = section.nodes
            let ids = SidebarLayout.workspaceIDs(nodes)
            for (index, _) in SidebarLayout.treeOrder(ids, parents: tree.parents) {
                switch nodes[index] {
                case let .workspace(ws):
                    visited.append(ws)
                case let .group(group):
                    let members = group.members // computed: read once
                    for (member, _) in SidebarLayout.treeOrder(SidebarLayout.workspaceIDs(members), parents: tree.parents) {
                        if case let .workspace(ws) = members[member] { visited.append(ws) }
                    }
                case .item:
                    break
                }
            }
        }
        guard !visited.isEmpty else { return result }
        struct Row: Encodable { let id: String; let state: String; let placeholder: Bool }
        struct Request: Encodable {
            let rule = "needs_you"
            let rows: [Row]
            let titles: [String: String]
            let parents: [String: String]
        }
        struct Item: Decodable { let row: Int; let reason: String; let path: [String] }
        struct Reply: Decodable { let items: [Item]; let unread: Int; let first_unread: Int? }
        let rows = visited.map {
            Row(id: $0.id.rawValue, state: wire(SidebarAgentState.of($0, lane: tree.states[$0.id])), placeholder: $0.rowState == .placeholder)
        }
        var parents: [String: String] = [:]
        for (child, parent) in tree.parents { parents[child.rawValue] = parent.rawValue }
        let request = Request(rows: rows, titles: titles, parents: parents)
        guard let reply = RustSidebarClient.call("sidebar_rules", request, as: Reply.self) else { return result }
        result.items = reply.items.compactMap { item in
            guard visited.indices.contains(item.row) else { return nil }
            let ws = visited[item.row]
            return SidebarNeedsYouItem(id: ws.id, title: ws.title, path: item.path, reason: item.reason == "failed" ? .failed : .waiting,
                                       kind: ws.activity.blockedKind)
        }
        result.unread = reply.unread
        result.firstUnread = reply.first_unread.flatMap { visited.indices.contains($0) ? visited[$0].id : nil }
        return result
    }

    /// An agent state on the `sidebar_rules` wire.
    static func wire(_ state: SidebarAgentState) -> String {
        switch state {
        case .idle: "idle"
        case .finishedUnread: "finished_unread"
        case .running: "running"
        case .failed: "failed"
        case .blocked: "blocked"
        }
    }
}
