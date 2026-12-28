/// Which workspace rows one window's sidebar lists (moved from the App's
/// `SidebarMembership`, which keeps the daemon-order mapping): pure
/// functions over the sections, so the App target stays under its size cap.
nonisolated extension SidebarSection {
    /// `sections` with only `members`' workspaces. A group belongs to the
    /// window that lists its workspaces (#25776, as in cmux classic): it
    /// stays when it, or a group under it, holds a member here, or when none
    /// of its tree holds a workspace at all (an empty group, or one of links
    /// only, belongs to no window, so every window can drop into it). A group
    /// whose workspaces only another window lists leaves with its link
    /// members. Section headers always stay: they carry the machine's "new workspace".
    ///
    /// It runs on every sidebar pass (`SidebarBridge.sections`, on the main thread), so it allocates only what it
    /// drops: a window that lists every workspace it is given (one window, the usual case) gets `sections` back as
    /// they are, no copy, and otherwise only the sections that lose a row are rebuilt. It copied every group and
    /// every node of the tree each pass, and those allocations, through CEF's PartitionAlloc, stalled the main
    /// thread in `madvise` for 3.0-3.6 s on Air-Blue (hang-watch f06f1d232a), and in `memmove` for 2.5-2.7 s (b802606168).
    public static func filter(_ sections: [SidebarSection], members: Set<String>) -> [SidebarSection] {
        guard lists(sections, outside: members) else { return sections }
        var parents: [GroupID: GroupID?] = [:]
        var holdsAny: [GroupID] = []
        var holdsHere: [GroupID] = []
        for section in sections {
            for case let .group(group) in section.nodes {
                if parents.index(forKey: group.id) == nil { parents.updateValue(group.parent, forKey: group.id) }
                guard !group.workspaces.isEmpty else { continue }
                holdsAny.append(group.id)
                if group.workspaces.contains(where: { members.contains($0.id.rawValue) }) { holdsHere.append(group.id) }
            }
        }
        let anywhere = withAncestors(holdsAny, parents)
        let here = withAncestors(holdsHere, parents)
        let keepsGroup = { (group: SidebarGroup) in here.contains(group.id) || !anywhere.contains(group.id) }
        let changes = { (node: SidebarNode) -> Bool in
            switch node {
            case let .workspace(workspace): !members.contains(workspace.id.rawValue)
            case let .group(group): !keepsGroup(group) || group.workspaces.contains { !members.contains($0.id.rawValue) }
            case .item: false
            }
        }
        var result = sections
        for index in result.indices where result[index].nodes.contains(where: changes) {
            let nodes = result[index].nodes
            var kept: [SidebarNode] = []
            kept.reserveCapacity(nodes.count)
            for node in nodes {
                switch node {
                case let .workspace(workspace):
                    if members.contains(workspace.id.rawValue) { kept.append(node) }
                case var .group(group):
                    guard keepsGroup(group) else { continue }
                    if group.workspaces.contains(where: { !members.contains($0.id.rawValue) }) {
                        group.workspaces.removeAll { !members.contains($0.id.rawValue) }
                        kept.append(.group(group))
                    } else {
                        kept.append(node)
                    }
                case .item:
                    kept.append(node)
                }
            }
            result[index].nodes = kept
        }
        return result
    }

    /// Whether `sections` list a workspace that is not in `members`: one walk, no allocation. It reads the rows in
    /// place by index: binding each node and workspace (`for workspace in`) copied the structs, retaining every
    /// field, and cost twice the walk (11,000 rows: 2.7 ms against 1.2 ms, hang-watch b802606168).
    static func lists(_ sections: [SidebarSection], outside members: Set<String>) -> Bool {
        lists(sections) { !members.contains($0) }
    }

    /// Whether `sections` list a workspace whose id `matches`, loose or in a group: the same in-place walk as
    /// `lists(_:outside:)`, so a pass that would drop nothing can return its input without copying it.
    static func lists(_ sections: [SidebarSection], where matches: (String) -> Bool) -> Bool {
        for s in sections.indices {
            for n in sections[s].nodes.indices {
                switch sections[s].nodes[n] {
                case let .workspace(workspace):
                    if matches(workspace.id.rawValue) { return true }
                case let .group(group):
                    for w in group.workspaces.indices where matches(group.workspaces[w].id.rawValue) { return true }
                case .item:
                    break
                }
            }
        }
        return false
    }

    /// `ids` with every group above one (`parents`: each group's parent, the first listing's).
    private static func withAncestors(_ ids: [GroupID], _ parents: [GroupID: GroupID?]) -> Set<GroupID> {
        var result = Set<GroupID>(minimumCapacity: ids.count)
        for start in ids {
            var id: GroupID? = start
            while let current = id, result.insert(current).inserted { id = parents[current] ?? nil }
        }
        return result
    }

    /// `sections` with the `pinned` workspaces (`workspace-pin-v1`) moved,
    /// in sidebar order, into a Pinned section at the top. Groups stay in
    /// their section, even when every member is pinned, so they can still be
    /// renamed and dropped into; a pinned group lists first in its section
    /// (daemons without the sidebar document). No pinned workspace, no Pinned section.
    public static func pinnedFirst(_ sections: [SidebarSection], pinned: Set<String>) -> [SidebarSection] {
        let sections = sections.map(\.pinnedGroupsFirst)
        // Most passes pin nothing in these rows: answer that by an in-place walk, not by flattening every row.
        guard !pinned.isEmpty, lists(sections, where: pinned.contains) else { return sections }
        let moving = sections.flatMap(\.workspaces).filter { pinned.contains($0.id.rawValue) }
        guard !moving.isEmpty else { return sections }
        var result = sections.map { section in
            var section = section
            section.nodes = section.nodes.compactMap { node in
                switch node {
                case let .workspace(workspace):
                    return pinned.contains(workspace.id.rawValue) ? nil : node
                case var .group(group):
                    group.workspaces.removeAll { pinned.contains($0.id.rawValue) }
                    return .group(group)
                case .item:
                    return node
                }
            }
            return section
        }
        let nodes = moving.map(SidebarNode.workspace)
        if let index = result.firstIndex(where: { $0.id == .pinned }) {
            result[index].nodes += nodes
        } else {
            result.insert(SidebarSection(kind: .pinned, nodes: nodes), at: 0)
        }
        return result
    }

    /// This section with its pinned groups first, in their order (the document lists pinned groups first;
    /// pinning-DESIGN.md). Everything else keeps its order.
    var pinnedGroupsFirst: SidebarSection {
        var sawUnpinned = false
        var needsReorder = false
        for i in nodes.indices {
            let isPinned = if case .group(let group) = nodes[i] { group.isPinned } else { false }
            if isPinned {
                if sawUnpinned { needsReorder = true; break }
            } else {
                sawUnpinned = true
            }
        }
        guard needsReorder else { return self }
        var reordered: [SidebarNode] = []
        reordered.reserveCapacity(nodes.count)
        for node in nodes {
            if case .group(let group) = node, group.isPinned { reordered.append(node) }
        }
        for node in nodes {
            if case .group(let group) = node, group.isPinned { continue }
            reordered.append(node)
        }
        var section = self
        section.nodes = reordered
        return section
    }

    /// `sections` without the `hidden` workspaces (those the sidebar's top
    /// region shows as tiles or top rows). Groups stay, like `pinnedFirst`.
    public static func hiding(_ sections: [SidebarSection], workspaces hidden: Set<String>) -> [SidebarSection] {
        // The top region usually hides rows of other windows or none of these: nothing to drop, return the same
        // storage instead of rebuilding every section and group (hang-watch b802606168's regrowth, sibling of `filter`).
        guard !hidden.isEmpty, lists(sections, where: hidden.contains) else { return sections }
        return sections.map { section in
            guard lists([section], where: hidden.contains) else { return section }
            var section = section
            section.nodes = section.nodes.compactMap { node in
                switch node {
                case let .workspace(workspace):
                    return hidden.contains(workspace.id.rawValue) ? nil : node
                case var .group(group):
                    group.workspaces.removeAll { hidden.contains($0.id.rawValue) }
                    return .group(group)
                case .item:
                    return node
                }
            }
            return section
        }
    }

    /// `sections` with every live row marked `.stale` (the daemon's launch
    /// snapshot, before the live tree).
    public static func stale(_ sections: [SidebarSection]) -> [SidebarSection] {
        marking(sections) { $0.rowState = .stale }
    }

    /// `sections` without placeholder rows, which no daemon knows: a new
    /// workspace's slot is resolved against the rows it will sit among.
    public static func withoutPlaceholders(_ sections: [SidebarSection]) -> [SidebarSection] {
        SidebarPerfCounters.add(.slotRows, sections.reduce(0) { $0 + $1.nodes.count })
        func sectionHasPending(_ section: SidebarSection) -> Bool {
            for n in section.nodes.indices {
                switch section.nodes[n] {
                case let .workspace(ws):
                    if ws.rowState.isPending { return true }
                case let .group(group):
                    for w in group.workspaces.indices where group.workspaces[w].rowState.isPending { return true }
                case .item:
                    break
                }
            }
            return false
        }
        var firstPending: Int?
        for s in sections.indices where sectionHasPending(sections[s]) {
            firstPending = s
            break
        }
        guard let firstPending else { return sections }
        var result = sections
        for s in firstPending..<result.count where sectionHasPending(result[s]) {
            var kept: [SidebarNode] = []
            kept.reserveCapacity(result[s].nodes.count)
            for node in result[s].nodes {
                switch node {
                case let .workspace(workspace):
                    if !workspace.rowState.isPending { kept.append(node) }
                case var .group(group):
                    if group.workspaces.contains(where: \.rowState.isPending) {
                        group.workspaces.removeAll(where: \.rowState.isPending)
                        kept.append(.group(group))
                    } else {
                        kept.append(node)
                    }
                case .item:
                    kept.append(node)
                }
            }
            result[s].nodes = kept
        }
        return result
    }

    private static func marking(_ sections: [SidebarSection], _ change: (inout SidebarWorkspace) -> Void) -> [SidebarSection] {
        sections.map { section in
            var section = section
            section.nodes = section.nodes.map { node in
                switch node {
                case var .workspace(ws):
                    change(&ws)
                    return .workspace(ws)
                case var .group(group):
                    for index in group.workspaces.indices { change(&group.workspaces[index]) }
                    return .group(group)
                case .item:
                    return node
                }
            }
            return section
        }
    }
}
