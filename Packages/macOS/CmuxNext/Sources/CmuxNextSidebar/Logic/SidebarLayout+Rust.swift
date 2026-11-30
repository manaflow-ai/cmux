import CmuxNextDesign
import CoreGraphics
import Foundation

// `SidebarLayout.make` runs in Rust: `sidebar_layout_engine` rule `make_packed` (cmux-tui
// `cmux-layout-reducer/src/sidebar_layout_engine.rs`, packed by `sidebar_layout_pack.rs`). Swift sends the sections with what
// only it knows of each workspace (its row's height, its status section, its agent's state), and reads back one flat array
// of numbers that name each row's key, section and group by its place in the request.

nonisolated extension SidebarLayout {
    /// `make`'s layout from Rust; nil when the reducer refuses the request or its reply does not read.
    static func rustLayout(sections: [SidebarSection], metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> SidebarLayout? {
        var places = RustLayoutPlaces()
        let request = RustLayoutWire.Request(sections: sections, metrics: base, options: o, places: &places)
        guard let json = try? JSONEncoder().encode(request),
              let reply = RustSidebarClient.reply("sidebar_layout_engine", json: json, capacity: RustLayoutPlaces.capacity(places)),
              let packed = try? JSONDecoder().decode(RustLayoutWire.Packed.self, from: reply)
        else { return nil }
        return places.layout(packed)
    }
}

/// Where each id sits in the request, in the order Rust numbers them (`sidebar_layout_pack::Places`), with each
/// workspace's row content to draw.
nonisolated struct RustLayoutPlaces {
    var sections: [SectionID] = []
    var docIDs: [String?] = []
    var workspaces: [WorkspaceID] = []
    var contents: [WorkspaceRowContent?] = []
    var groups: [GroupID] = []
    var items: [String] = []

    /// The first output buffer for a reply of about this many rows (a row is some 60 bytes of numbers).
    static func capacity(_ p: RustLayoutPlaces) -> Int {
        max(RustSidebarClient.initialCapacity, 512 + 96 * (p.sections.count * 2 + p.workspaces.count + p.groups.count * 2 + p.items.count))
    }

    func section(_ place: Int) -> SectionID? {
        if place == -1 { return .pinned }
        return sections.indices.contains(place) ? sections[place] : nil
    }

    func group(_ place: Int) -> GroupID?? {
        if place == -1 { return .some(nil) }
        return groups.indices.contains(place) ? .some(groups[place]) : nil
    }

    func layout(_ p: RustLayoutWire.Packed) -> SidebarLayout? {
        let n = RustLayoutWire.rowFields
        let numbers = p.rows
        func string(_ place: Int) -> String? { p.strings.indices.contains(place) ? p.strings[place] : nil }
        var rows: [SidebarRow] = []
        rows.reserveCapacity(p.rowCount)
        var at = 0
        while at + n <= numbers.count {
            let start = at
            let f = { (i: Int) in Int(numbers[start + i]) }
            let (a, flags) = (f(1), f(11))
            guard let key = key(kind: f(0), a: a, b: f(2), c: f(3), d: f(4), string: string),
                  let section = section(f(7)), let group = group(f(8)) else { return nil }
            at += n
            var content: WorkspaceRowContent?
            if flags & RustLayoutWire.hasContent != 0 {
                var made = WorkspaceRowContent()
                if case .workspace = key, let own = contents[a] { made = own }
                made.treeDepth = f(15)
                made.treeFold = f(16) == 1 ? .expanded : f(16) == 2 ? .collapsed : nil
                made.rollUp = nil
                if flags & RustLayoutWire.hasRollUp != 0 {
                    guard at + 5 <= numbers.count else { return nil }
                    let r = { (i: Int) in Int(numbers[start + n + i]) }
                    made.rollUp = SidebarTreeRollUp(blocked: r(0), failed: r(1), running: r(2), unread: r(3), total: r(4))
                }
                content = made
            }
            if flags & RustLayoutWire.hasRollUp != 0 { at += 5 }
            rows.append(SidebarRow(
                key: key, y: CGFloat(numbers[start + 5]), height: CGFloat(numbers[start + 6]), section: section, group: group,
                siblingIndex: f(9), parentIndex: f(10) < 0 ? nil : f(10), isLastInGroup: flags & 1 != 0,
                isCollapsed: flags & 2 != 0, childCount: f(12), groupColor: string(f(13)).flatMap(GroupColor.init(rawValue:)),
                titlesProjects: flags & 4 != 0, depth: f(14), standsForGroup: flags & 8 != 0, content: content
            ))
        }
        guard at == numbers.count, rows.count == p.rowCount else { return nil }
        var layout = SidebarLayout(rows: rows, totalHeight: CGFloat(p.totalHeight), gapY: p.gapY.map { CGFloat($0) },
                                   gapHeight: CGFloat(p.gapHeight), gapShift: CGFloat(p.gapShift))
        layout.rowSpacing = CGFloat(p.rowSpacing)
        (layout.pinnedChatsY, layout.earlierChatsY) = (p.pinnedChatsY.map { CGFloat($0) }, p.earlierChatsY.map { CGFloat($0) })
        return layout
    }

    private func key(kind: Int, a: Int, b: Int, c: Int, d: Int, string: (Int) -> String?) -> SidebarRowKey? {
        switch kind {
        case 0: return section(a).map(SidebarRowKey.section)
        case 1: return groups.indices.contains(a) ? .group(groups[a]) : nil
        case 2: return workspaces.indices.contains(a) ? .workspace(workspaces[a]) : nil
        case 3: return section(a).map(SidebarRowKey.emptySection)
        case 4: return groups.indices.contains(a) ? .emptyGroup(groups[a]) : nil
        case 5:
            guard let s = section(a), let folder = string(b) else { return nil }
            return .folder(s, folder)
        case 6: return SidebarStatusSection.allCases.indices.contains(a) ? .status(SidebarStatusSection.allCases[a]) : nil
        case 7: return items.indices.contains(a) ? .item(items[a]) : nil
        case 8: return docIDs.indices.contains(a) ? docIDs[a].map(SidebarRowKey.block) : nil
        case 9, 10:
            let kinds: [SidebarDoneFoldID.Kind?] = [.done, .settled, nil, .archived, .projects]
            guard let s = section(a), let g = group(b), kinds.indices.contains(c), let foldKind = kinds[c] else { return nil }
            let id = SidebarDoneFoldID(section: s, group: g, kind: foldKind, folder: d < 0 ? nil : string(d))
            return kind == 9 ? .doneFold(id) : .showMore(id)
        case 11: return a == 0 ? .listHeader(.projects) : a == 1 ? .listHeader(.recents) : nil
        default: return nil
        }
    }
}

/// The wire shapes of `sidebar_layout_engine` (`MakeRequest`, `Packed`).
nonisolated enum RustLayoutWire {
    static let rowFields = 17
    static let hasContent = 16
    static let hasRollUp = 32

    struct Packed: Decodable {
        var totalHeight: Double, gapHeight: Double, gapShift: Double, rowSpacing: Double
        var gapY: Double?, pinnedChatsY: Double?, earlierChatsY: Double?
        var rowCount: Int, strings: [String], rows: [Double]
    }

    struct Request: Encodable {
        var rule = "make_packed"
        var sections: [Section]
        var metrics: Metrics
        var options: Options

        init(sections list: [SidebarSection], metrics base: SidebarLayoutMetrics, options o: SidebarLayoutOptions, places: inout RustLayoutPlaces) {
            let m = base.resolved(for: o)
            sections = list.map { section in
                let label = SidebarLayout.machineLabel(section, options: o)
                places.sections.append(section.id)
                if case let .custom(custom) = section.kind { places.docIDs.append(custom.id) } else { places.docIDs.append(nil) }
                func workspace(_ ws: SidebarWorkspace) -> Workspace {
                    let content = o.visible(ws) && !o.hidesWorkspaces ? o.rowContent(ws, machine: label) : nil
                    places.workspaces.append(ws.id)
                    places.contents.append(content)
                    return Workspace(ws, content: content, metrics: m, options: o)
                }
                let nodes = section.nodes.map { node -> Node in
                    switch node {
                    case let .workspace(ws): return .workspace(workspace(ws))
                    case let .group(group):
                        places.groups.append(group.id)
                        let members = group.workspaces.map(workspace)
                        let items = group.items.map { entry -> GroupItem in
                            places.items.append(entry.item.id)
                            return GroupItem(item: Item(id: entry.item.id, archived: entry.item.isArchived), after: entry.after?.rawValue)
                        }
                        return .group(Group(id: group.id.rawValue, name: group.name, color: group.color.rawValue,
                                            isCollapsed: group.isCollapsed, workspaces: members, items: items,
                                            parent: group.parent?.rawValue, depth: group.depth, isArchived: group.isArchived))
                    case let .item(item):
                        places.items.append(item.id)
                        return .item(Item(id: item.id, archived: item.isArchived))
                    }
                }
                return Section(kind: SectionKind(section.kind), isCollapsed: section.isCollapsed, isHostGroup: section.isHostGroup,
                               drawsAsGroup: section.drawsAsGroup, nodes: nodes)
            }
            metrics = Metrics(base)
            options = Options(o)
        }
    }

    enum SectionID: Encodable {
        case pinned, machine(String), custom(String)
        init(_ id: CmuxNextSidebar.SectionID) {
            switch id {
            case .pinned: self = .pinned
            case let .machine(machine): self = .machine(machine.rawValue)
            case let .custom(custom): self = .custom(custom)
            }
        }
        func encode(to encoder: any Encoder) throws {
            switch self {
            case .pinned:
                var c = encoder.singleValueContainer(); try c.encode("pinned")
            case let .machine(id):
                var c = encoder.singleValueContainer(); try c.encode(["machine": id])
            case let .custom(id):
                var c = encoder.singleValueContainer(); try c.encode(["custom": id])
            }
        }
    }

    enum SectionKind: Encodable {
        struct Machine: Encodable { var id: String, kind: String }
        case pinned, machine(Machine), custom(String)
        init(_ kind: SidebarSection.Kind) {
            switch kind {
            case .pinned: self = .pinned
            case let .machine(machine): self = .machine(Machine(id: machine.id.rawValue, kind: machine.kind.rawValue))
            case let .custom(custom): self = .custom(custom.id)
            }
        }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .pinned: try c.encode("pinned")
            case let .machine(machine): try c.encode(["machine": machine])
            case let .custom(id): try c.encode(["custom": id])
            }
        }
    }

    struct Section: Encodable {
        var kind: SectionKind, isCollapsed: Bool, isHostGroup: Bool, drawsAsGroup: Bool, nodes: [Node]
    }

    enum Node: Encodable {
        case workspace(Workspace), group(Group), item(Item)
        func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case let .workspace(ws): try c.encode(["workspace": ws])
            case let .group(group): try c.encode(["group": group])
            case let .item(item): try c.encode(["item": item])
            }
        }
    }

    struct Workspace: Encodable {
        var id: String, title: String, done: Bool, archived: Bool, needsYou: Bool
        var lastActivity: Double?, folder: String?, statusSection: String, agentState: String, height: Double
        var treeFold: String?, machineId: String

        init(_ ws: SidebarWorkspace, content: WorkspaceRowContent?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) {
            (id, title, done, archived) = (ws.id.rawValue, ws.title, ws.taskStatus == .done, ws.isArchived)
            (needsYou, lastActivity, folder) = (ws.agentChip == .needsYou, ws.lastActivity?.timeIntervalSince1970, ws.folder)
            statusSection = RustLayoutWire.status(o.grouping.section(ws))
            let tree = o.sessionTree
            agentState = RustLayoutWire.agent(SidebarAgentState.of(ws, lane: tree?.laneStates[ws.id] ?? tree?.states[ws.id]))
            height = content.map { Double(m.height(for: $0)) } ?? 0
            treeFold = content?.treeFold.map { $0 == .expanded ? "expanded" : "collapsed" }
            machineId = ws.machineID.rawValue
        }
    }

    struct Item: Encodable { var id: String, archived: Bool }
    struct GroupItem: Encodable { var item: Item, after: String? }

    struct Group: Encodable {
        var id: String, name: String, color: String?, isCollapsed: Bool, workspaces: [Workspace], items: [GroupItem]
        var parent: String?, depth: Int, isArchived: Bool
    }

    struct Metrics: Encodable {
        var topPadding, bottomPadding, sectionHeaderHeight, sectionSpacing, rowHeight, rowHeightWithSubtitle: Double
        var rowSpacing, emptySectionHeight: Double
        var twoLineRows: Bool
        init(_ m: SidebarLayoutMetrics) {
            (topPadding, bottomPadding, sectionHeaderHeight, sectionSpacing) = (m.topPadding, m.bottomPadding, m.sectionHeaderHeight, m.sectionSpacing)
            (rowHeight, rowHeightWithSubtitle, rowSpacing, emptySectionHeight) = (m.rowHeight, m.rowHeightWithSubtitle, m.rowSpacing, m.emptySectionHeight)
            twoLineRows = m.twoLineRows
        }
    }

    struct Gap: Encodable { var section: SectionID, group: String?, index: Int }
    struct Grouping: Encodable { var by: String, folderlessUngrouped: Bool, byStatus: Bool, collapsed: [String] }
    struct SessionTree: Encodable {
        var parents: [String: String], collapsed: [String], opened: [String], foldsDeep: Bool, hidesStarted: Bool, keeps: [String]
    }
    struct ChatHistory: Encodable {
        var pinned: Int, hasEarlier: Bool, earlierFolded: Bool, earlier: Int, hasMore: Bool, showsLoading: Bool
    }
    struct FoldID: Encodable {
        var section: SectionID, group: String?, kind: String, folder: String?
        init(_ id: SidebarDoneFoldID) {
            (section, group, folder) = (SectionID(id.section), id.group?.rawValue, id.folder)
            switch id.kind {
            case .done: kind = "done"
            case .settled: kind = "settled"
            case .archived: kind = "archived"
            case .projects: kind = "projects"
            }
        }
    }

    struct Options: Encodable {
        var excludedWorkspaces: [String], excludedGroup: String?, excludedItem: String?, blockHeights: [String: Double]
        var collapsedDocSections: [String], emptyDocSections: [String], filterMatches: [String]?, showEmptyPinned: Bool
        var gap: Gap?, gapHeight: Double, showsSoleMachineHeader: Bool, flattensMachines: Bool, activeWorkspaceId: String?
        var revealedWorkspaces: [String: [String]], expanded: Bool, workspacesAsTabs: Bool, hidesWorkspaces: Bool
        var grouping: Grouping, sessionTree: SessionTree?, chatHistory: ChatHistory?, foldsDone: Bool, settled: [String]
        var foldsArchived: Bool, archiveSection: Bool, openDoneFolds: [FoldID], rowLimit: Int, openShowMore: [FoldID]

        init(_ o: SidebarLayoutOptions) {
            let ids = { (set: Set<WorkspaceID>) in set.map(\.rawValue) }
            (excludedWorkspaces, excludedGroup, excludedItem) = (ids(o.excludedWorkspaces), o.excludedGroup?.rawValue, o.excludedItem)
            blockHeights = o.blockHeights.mapValues { Double($0) }
            (collapsedDocSections, emptyDocSections) = (Array(o.collapsedDocSections), Array(o.emptyDocSections))
            (filterMatches, showEmptyPinned) = (o.filterMatches.map(ids), o.showEmptyPinned)
            gap = o.gap.map { Gap(section: SectionID($0.section), group: $0.group?.rawValue, index: $0.index) }
            (gapHeight, showsSoleMachineHeader, flattensMachines) = (Double(o.gapHeight), o.showsSoleMachineHeader, o.flattensMachines)
            activeWorkspaceId = o.activeWorkspaceID?.rawValue
            revealedWorkspaces = Dictionary(uniqueKeysWithValues: o.revealedWorkspaces.map { ($0.key.rawValue, ids($0.value)) })
            (expanded, workspacesAsTabs, hidesWorkspaces) = (o.expanded, o.workspacesAsTabs, o.hidesWorkspaces)
            grouping = Grouping(by: o.grouping.by.rawValue, folderlessUngrouped: o.grouping.folderlessUngrouped,
                                byStatus: o.grouping.byStatus, collapsed: o.grouping.collapsed.map(RustLayoutWire.status))
            sessionTree = o.sessionTree.map { t in
                SessionTree(parents: Dictionary(uniqueKeysWithValues: t.parents.map { ($0.key.rawValue, $0.value.rawValue) }),
                            collapsed: ids(t.collapsed), opened: ids(t.opened), foldsDeep: t.foldsDeep, hidesStarted: t.hidesStarted,
                            keeps: ids(t.keeps))
            }
            chatHistory = o.chatHistory.map { h in
                ChatHistory(pinned: h.pinned.count, hasEarlier: h.hasEarlier, earlierFolded: h.earlierFolded, earlier: h.earlier.count,
                            hasMore: h.hasMore, showsLoading: h.showsLoading)
            }
            (foldsDone, settled, foldsArchived, archiveSection) = (o.foldsDone, ids(o.settled), o.foldsArchived, o.archiveSection)
            (openDoneFolds, rowLimit, openShowMore) = (o.openDoneFolds.map(FoldID.init), o.rowLimit, o.openShowMore.map(FoldID.init))
        }
    }

    static func status(_ s: SidebarStatusSection) -> String {
        switch s {
        case .needsYou: "needs_you"
        case .done: "done"
        case .failed: "failed"
        case .ciFailing: "ci_failing"
        case .working: "working"
        case .idle: "idle"
        }
    }

    static func agent(_ s: SidebarAgentState) -> String {
        switch s {
        case .idle: "idle"
        case .finishedUnread: "finished_unread"
        case .running: "running"
        case .failed: "failed"
        case .blocked: "blocked"
        }
    }
}
