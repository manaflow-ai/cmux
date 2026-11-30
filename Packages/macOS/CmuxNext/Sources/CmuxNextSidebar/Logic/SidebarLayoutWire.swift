import CmuxNextDesign
import CoreGraphics
import Foundation

/// The wire of the layout ops (`cmux_layout_reducer::sidebar_layout_engine` and `sidebar_layout_fold`) as plain Codable
/// structs: the sections, metrics, options and layout as Rust reads them (camelCase fields, snake_case tags, serde's
/// externally tagged enums). A workspace carries its row's height (`metrics.height(for: options.rowContent(ws,
/// machine:))`): the row content rules stay with `WorkspaceRowContent`, so Rust only places rows. A reply's rows come
/// back with what Rust decides of their content (tree depth, chevron, roll-up), and `Layout.sidebarRows(content:)` puts the
/// row content back on them. `Request` is one rule of `sidebar_layout_fold` (`call`: nil when the FFI cannot answer or
/// the rule declines).
nonisolated enum SidebarLayoutWire {
    struct Tag: CodingKey, ExpressibleByStringLiteral {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        init(stringLiteral value: String) { stringValue = value }
    }

    struct Request: Encodable {
        var rule: String, layout: Layout, metrics: SidebarLayoutMetrics, options: Options
        var group: Group? = nil, collapsed: Bool? = nil, section: Section? = nil
        var insertion: Change? = nil, removal: Change? = nil, pending: [Int]? = nil, keycaps: Bool? = nil
    }

    struct Change: Encodable { var section: Section, node: Int, workspace: Workspace? }

    static func call(_ request: Request) -> Layout? {
        RustSidebarClient.call("sidebar_layout_fold", request, as: Layout?.self) ?? nil
    }

    struct Layout: Codable {
        var rows: [Row], totalHeight: CGFloat, gapY: CGFloat?, gapHeight, gapShift, rowSpacing: CGFloat
        var pinnedChatsY, earlierChatsY: CGFloat?

        init(_ l: SidebarLayout, rows: some Collection<SidebarRow>) {
            (self.rows, totalHeight, gapY, gapHeight, gapShift) = (rows.map(Row.init), l.totalHeight, l.gapY, l.gapHeight, l.gapShift)
            (rowSpacing, pinnedChatsY, earlierChatsY) = (l.rowSpacing, l.pinnedChatsY, l.earlierChatsY)
        }

        func sidebarRows(content: (WorkspaceID) -> WorkspaceRowContent?) -> [SidebarRow] { rows.map { $0.row(content) } }
    }

    struct Row: Codable {
        struct Content: Codable { var treeDepth: Int, treeFold: SidebarTreeFold?, rollUp: SidebarTreeRollUp? }
        var key: SidebarRowKey, y, height: CGFloat, section: SectionID, group: String?, siblingIndex: Int, parentIndex: Int?
        var isLastInGroup, isCollapsed: Bool, childCount: Int, groupColor: GroupColor?, titlesProjects: Bool, depth: Int
        var standsForGroup: Bool, content: Content?

        init(_ r: SidebarRow) {
            (key, y, height, section, group, siblingIndex) = (r.key, r.y, r.height, r.section, r.group?.rawValue, r.siblingIndex)
            (parentIndex, isLastInGroup, isCollapsed, childCount, groupColor) = (r.parentIndex, r.isLastInGroup, r.isCollapsed, r.childCount, r.groupColor)
            (titlesProjects, depth, standsForGroup) = (r.titlesProjects, r.depth, r.standsForGroup)
            content = r.content.map { Content(treeDepth: $0.treeDepth, treeFold: $0.treeFold, rollUp: $0.rollUp) }
        }

        func row(_ shown: (WorkspaceID) -> WorkspaceRowContent?) -> SidebarRow {
            let drawn = content.map { c -> WorkspaceRowContent in
                var out = WorkspaceRowContent()
                if case let .workspace(id) = key, let content = shown(id) { out = content }
                (out.treeDepth, out.treeFold, out.rollUp) = (c.treeDepth, c.treeFold, c.rollUp)
                return out
            }
            return SidebarRow(key: key, y: y, height: height, section: section, group: group.map(GroupID.init), siblingIndex: siblingIndex,
                              parentIndex: parentIndex, isLastInGroup: isLastInGroup, isCollapsed: isCollapsed, childCount: childCount,
                              groupColor: groupColor, titlesProjects: titlesProjects, depth: depth, standsForGroup: standsForGroup, content: drawn)
        }
    }

    struct Section: Encodable {
        var section: SidebarSection, nodes: [Node]

        init(_ s: SidebarSection, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) {
            let label = SidebarLayout.machineLabel(s, options: o)
            section = s
            nodes = s.nodes.map { n in
                switch n {
                case let .workspace(ws): Node(workspace: Workspace(ws, machine: label, metrics: m, options: o))
                case let .group(g): Node(group: Group(g, machine: label, metrics: m, options: o))
                case let .item(item): Node(item: Item(id: item.id, archived: item.isArchived))
                }
            }
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Tag.self)
            switch section.kind {
            case .pinned: try c.encode("pinned", forKey: "kind")
            case let .machine(machine): try c.encode(["machine": ["id": machine.id.rawValue, "kind": machine.kind.rawValue]], forKey: "kind")
            case let .custom(custom): try c.encode(["custom": custom.id], forKey: "kind")
            }
            try c.encode(section.isCollapsed, forKey: "isCollapsed")
            try c.encode(section.isHostGroup, forKey: "isHostGroup")
            try c.encode(section.drawsAsGroup, forKey: "drawsAsGroup")
            try c.encode(nodes, forKey: "nodes")
        }
    }

    struct Node: Encodable { var workspace: Workspace?, group: Group?, item: Item? }

    struct Item: Encodable { var id: String, archived: Bool }

    struct Group: Encodable {
        struct Entry: Encodable { var item: Item, after: String? }
        var id, name: String, color: GroupColor, isCollapsed: Bool, workspaces: [Workspace], items: [Entry], parent: String?
        var depth: Int, isArchived: Bool

        init(_ g: SidebarGroup, machine: String?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) {
            (id, name, color, isCollapsed, parent, depth, isArchived) = (g.id.rawValue, g.name, g.color, g.isCollapsed, g.parent?.rawValue, g.depth, g.isArchived)
            workspaces = g.workspaces.map { Workspace($0, machine: machine, metrics: m, options: o) }
            items = g.items.map { Entry(item: Item(id: $0.item.id, archived: $0.item.isArchived), after: $0.after?.rawValue) }
        }
    }

    static let agentStates: [SidebarAgentState: String] = [
        .idle: "idle", .finishedUnread: "finished_unread", .running: "running", .failed: "failed", .blocked: "blocked",
    ]

    /// A Swift case name as Rust's snake_case tag (`ciFailing` -> `ci_failing`).
    static func snake(_ name: String) -> String { name.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) } }

    struct Workspace: Encodable {
        var id, title: String, done, archived, needsYou: Bool, lastActivity: Double?, folder: String?, statusSection, agentState: String
        var height: CGFloat, treeFold: SidebarTreeFold?, machineId: String

        /// `ws` with its row's height under `o` (`m` already resolved for `o`).
        init(_ ws: SidebarWorkspace, machine: String?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) {
            let content = o.rowContent(ws, machine: machine)
            (id, title, done, archived, needsYou) = (ws.id.rawValue, ws.title, ws.taskStatus == .done, ws.isArchived, ws.agentChip == .needsYou)
            (lastActivity, folder, height, treeFold) = (ws.lastActivity?.timeIntervalSince1970, ws.folder, m.height(for: content), content.treeFold)
            statusSection = snake(o.grouping.section(ws).rawValue)
            agentState = agentStates[SidebarAgentState.of(ws, lane: o.sessionTree?.states[ws.id])] ?? "idle"
            machineId = ws.machineID.rawValue
        }
    }

    struct Gap: Encodable { var section: SectionID, index: Int, group: String? }

    struct Options: Encodable {
        struct Grouping: Encodable { var by: String, byStatus: Bool, collapsed: [String] }
        struct Tree: Encodable { var parents: [String: String], collapsed, opened: [String], foldsDeep, hidesStarted: Bool, keeps: [String] }
        struct History: Encodable { var pinned: Int, hasEarlier, earlierFolded: Bool, earlier: Int, hasMore, showsLoading: Bool }
        var excludedWorkspaces: [String], blockHeights: [String: CGFloat], collapsedDocSections, emptyDocSections: [String]
        var showEmptyPinned: Bool, gapHeight: CGFloat, showsSoleMachineHeader, flattensMachines: Bool, revealedWorkspaces: [String: [String]]
        var expanded, workspacesAsTabs, hidesWorkspaces: Bool, grouping: Grouping, foldsDone: Bool, settled: [String]
        var foldsArchived, archiveSection: Bool, openDoneFolds: [SidebarDoneFoldID], rowLimit: Int, openShowMore: [SidebarDoneFoldID]
        var excludedGroup, excludedItem: String?, filterMatches: [String]?, gap: Gap?, activeWorkspaceId: String?
        var sessionTree: Tree?, chatHistory: History?

        init(_ o: SidebarLayoutOptions) {
            func ids(_ set: Set<WorkspaceID>) -> [String] { set.map(\.rawValue) }
            (excludedWorkspaces, blockHeights, collapsedDocSections) = (ids(o.excludedWorkspaces), o.blockHeights, Array(o.collapsedDocSections))
            (emptyDocSections, showEmptyPinned, gapHeight) = (Array(o.emptyDocSections), o.showEmptyPinned, o.gapHeight)
            (showsSoleMachineHeader, flattensMachines, expanded) = (o.showsSoleMachineHeader, o.flattensMachines, o.expanded)
            revealedWorkspaces = Dictionary(uniqueKeysWithValues: o.revealedWorkspaces.map { ($0.key.rawValue, ids($0.value)) })
            (workspacesAsTabs, hidesWorkspaces, foldsDone, settled) = (o.workspacesAsTabs, o.hidesWorkspaces, o.foldsDone, ids(o.settled))
            grouping = Grouping(by: o.grouping.by.rawValue, byStatus: o.grouping.byStatus, collapsed: o.grouping.collapsed.map { snake($0.rawValue) })
            (foldsArchived, archiveSection, openDoneFolds) = (o.foldsArchived, o.archiveSection, Array(o.openDoneFolds))
            (rowLimit, openShowMore, excludedGroup, excludedItem) = (o.rowLimit, Array(o.openShowMore), o.excludedGroup?.rawValue, o.excludedItem)
            (filterMatches, activeWorkspaceId) = (o.filterMatches.map(ids), o.activeWorkspaceID?.rawValue)
            gap = o.gap.map { Gap(section: $0.section, index: $0.index, group: $0.group?.rawValue) }
            sessionTree = o.sessionTree.map { t in
                Tree(parents: Dictionary(uniqueKeysWithValues: t.parents.map { ($0.key.rawValue, $0.value.rawValue) }), collapsed: ids(t.collapsed),
                     opened: ids(t.opened), foldsDeep: t.foldsDeep, hidesStarted: t.hidesStarted, keeps: ids(t.keeps))
            }
            chatHistory = o.chatHistory.map { h in
                History(pinned: h.pinned.count, hasEarlier: h.hasEarlier, earlierFolded: h.earlierFolded, earlier: h.earlier.count,
                        hasMore: h.hasMore, showsLoading: h.showsLoading)
            }
        }
    }
}

/// serde's `SectionId`: `"pinned"`, `{"machine": id}` or `{"custom": id}`.
nonisolated extension SectionID: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if (try? c.decode(String.self)) == "pinned" { self = .pinned; return }
        let tagged = try c.decode([String: String].self)
        if let id = tagged["machine"] { self = .machine(MachineID(id)) } else if let id = tagged["custom"] { self = .custom(id) } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "section id")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .pinned: try c.encode("pinned")
        case let .machine(id): try c.encode(["machine": id.rawValue])
        case let .custom(id): try c.encode(["custom": id])
        }
    }
}

/// serde's `FoldId` (ids as plain strings).
nonisolated extension SidebarDoneFoldID: Codable {
    private enum CodingKeys: String, CodingKey { case section, group, kind, folder }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(section: c.decode(SectionID.self, forKey: .section), group: c.decodeIfPresent(String.self, forKey: .group).map(GroupID.init),
                      kind: c.decode(Kind.self, forKey: .kind), folder: c.decodeIfPresent(String.self, forKey: .folder))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(section, forKey: .section)
        try c.encodeIfPresent(group?.rawValue, forKey: .group)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(folder, forKey: .folder)
    }
}

/// serde's `Key`: one snake_case tag over its body (`{"workspace": id}`, `{"folder": [section, folder]}`).
nonisolated extension SidebarRowKey: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: SidebarLayoutWire.Tag.self)
        guard let tag = c.allKeys.first else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "row key")) }
        func id() throws -> String { try c.decode(String.self, forKey: tag) }
        func section() throws -> SectionID { try c.decode(SectionID.self, forKey: tag) }
        func fold() throws -> SidebarDoneFoldID { try c.decode(SidebarDoneFoldID.self, forKey: tag) }
        switch tag.stringValue {
        case "section": self = try .section(section())
        case "group": self = try .group(GroupID(id()))
        case "workspace": self = try .workspace(WorkspaceID(id()))
        case "empty_section": self = try .emptySection(section())
        case "empty_group": self = try .emptyGroup(GroupID(id()))
        case "folder":
            var pair = try c.nestedUnkeyedContainer(forKey: tag)
            let folderSection = try pair.decode(SectionID.self)
            self = try .folder(folderSection, pair.decode(String.self))
        case "status":
            let name = try id()
            guard let status = SidebarStatusSection.allCases.first(where: { SidebarLayoutWire.snake($0.rawValue) == name }) else {
                throw DecodingError.dataCorruptedError(forKey: tag, in: c, debugDescription: name)
            }
            self = .status(status)
        case "item": self = try .item(id())
        case "block": self = try .block(id())
        case "done_fold": self = try .doneFold(fold())
        case "show_more": self = try .showMore(fold())
        case "list_header": self = try .listHeader(c.decode(SidebarListHeader.self, forKey: tag))
        default: throw DecodingError.dataCorruptedError(forKey: tag, in: c, debugDescription: "row key")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: SidebarLayoutWire.Tag.self)
        switch self {
        case let .section(id): try c.encode(id, forKey: "section")
        case let .group(id): try c.encode(id.rawValue, forKey: "group")
        case let .workspace(id): try c.encode(id.rawValue, forKey: "workspace")
        case let .emptySection(id): try c.encode(id, forKey: "empty_section")
        case let .emptyGroup(id): try c.encode(id.rawValue, forKey: "empty_group")
        case let .folder(id, folder):
            var pair = c.nestedUnkeyedContainer(forKey: "folder")
            try pair.encode(id)
            try pair.encode(folder)
        case let .status(status): try c.encode(SidebarLayoutWire.snake(status.rawValue), forKey: "status")
        case let .item(id): try c.encode(id, forKey: "item")
        case let .block(id): try c.encode(id, forKey: "block")
        case let .doneFold(id): try c.encode(id, forKey: "done_fold")
        case let .showMore(id): try c.encode(id, forKey: "show_more")
        case let .listHeader(header): try c.encode(header, forKey: "list_header")
        }
    }
}
