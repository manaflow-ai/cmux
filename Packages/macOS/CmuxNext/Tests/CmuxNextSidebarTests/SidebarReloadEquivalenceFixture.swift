import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation

/// SplitMix64: the one source of every choice `SidebarReloadEquivalenceTests` makes, so a seed gives the same
/// operations on every machine and a failure replays from its seed. Never `SystemRandomNumberGenerator`.
nonisolated struct ReloadEquivRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A number in `0..<bound`; 0 when `bound` is not positive.
    mutating func below(_ bound: Int) -> Int { bound > 0 ? Int(next() % UInt64(bound)) : 0 }

    /// True `percent` times in a hundred.
    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }

    /// One of `items`, or nil of none.
    mutating func pick<T>(_ items: [T]) -> T? { items.isEmpty ? nil : items[below(items.count)] }
}

/// The test's stand-in for the daemon's document: the sections the App's row feed hands `SidebarModel.setSections`.
/// A row's value is kept from one set to the next, so a row no operation touched reaches the model as a copy of the
/// one it holds (one shared storage), as the feed's rows do; only the rows an operation wrote are new values.
///
/// Nested groups list flat, a parent before its subgroups (`SidebarSection.resolvingGroupDepths`). The edits here keep
/// a group's subtree together: a top-level row or group goes only to a place between two top-level nodes
/// (`topLevelSlots`), and a group closes or moves with the subgroups listed under it (`subtree`).
nonisolated struct ReloadEquivDoc {
    /// Where a workspace or a group sits: top-level node `node` of section `section`, or member `member` of the
    /// group at that node.
    nonisolated struct Place: Equatable {
        var section: Int
        var node: Int
        var member: Int?
    }

    static let remoteMachine = MachineID("equiv-remote")
    static let words = ["api", "web", "docs", "infra", "deploy", "bench", "notes", "review"]
    static let folders: [String?] = ["~/src/app", "~/src/site", "~/src/tools", nil]
    static let colors: [GroupColor] = [.blue, .red, .yellow, .green, .pink, .purple, .cyan, .orange, .grey]

    var sections: [SidebarSection] = []
    /// The number the next new workspace or group takes in its id: ids are never used twice.
    private var serial = 0

    /// The benchmark's shape at `rows` workspaces: six groups hold most rows (the last one folded), a chain of groups
    /// nested to depth 3, top-level rows before, between and after the groups, three groups of one member (two named
    /// as their member, whose row then stands for the group; one of those folded), a small folded group, a group of
    /// archived rows only, an empty group, pinned and archived members, archived top-level rows, and a second
    /// computer's section with top-level rows and a group of its own.
    init(rows: Int, random: inout ReloadEquivRandom) {
        let remote = max(4, rows / 40)
        let local = max(80, rows - remote)
        let looseCount = max(6, local / 12)
        // The chain's 12 rows, the three sole members, the small folded group's 5 and the archived group's 2.
        let small = 12 + 3 + 5 + 2
        let grouped = max(12, local - looseCount - small)

        var loose: [SidebarNode] = []
        for index in 0..<looseCount {
            var ws = makeWorkspace(&random, machine: .local)
            if index % 15 == 7 { ws.isArchived = true }
            loose.append(.workspace(ws))
        }

        var big: [SidebarGroup] = []
        let shares = [30, 24, 18, 14, 9, 5]
        var left = grouped
        for (index, share) in shares.enumerated() {
            let count = index == shares.count - 1 ? left : min(left, grouped * share / 100)
            left -= count
            let members = makeWorkspaces(count, &random, machine: .local)
            var group = makeGroup(&random, members: members, collapsed: index == shares.count - 1)
            if index == 1 {
                for member in group.workspaces.indices.prefix(2) { group.workspaces[member].isPinnedInGroup = true }
            }
            if index == 2 {
                for member in group.workspaces.indices.prefix(60) where member % 9 == 4 { group.workspaces[member].isArchived = true }
            }
            big.append(group)
        }

        var chain: [SidebarGroup] = []
        for level in 0..<4 {
            let members = makeWorkspaces(3, &random, machine: .local)
            chain.append(makeGroup(&random, name: "nested \(level)", members: members, parent: chain.last))
        }

        var soles: [SidebarGroup] = []
        for index in 0..<3 {
            let member = makeWorkspace(&random, machine: .local)
            // 0: named as its member, so the member's row stands for the group; 1: named otherwise; 2: as 0, folded.
            soles.append(makeGroup(&random, name: index == 1 ? nil : member.title, members: [member], collapsed: index == 2))
        }

        let foldedMembers = makeWorkspaces(5, &random, machine: .local)
        let folded = makeGroup(&random, members: foldedMembers, collapsed: true)
        var archivedMembers = makeWorkspaces(2, &random, machine: .local)
        for index in archivedMembers.indices { archivedMembers[index].isArchived = true }
        let archived = makeGroup(&random, members: archivedMembers)
        let empty = makeGroup(&random, members: [])

        let third = looseCount / 3
        var nodes: [SidebarNode] = Array(loose[..<third])
        nodes.append(.group(big[0]))
        nodes += chain.map(SidebarNode.group)
        nodes += loose[third..<(2 * third)]
        nodes += [.group(big[1]), .group(soles[0]), .group(big[2]), .group(folded), .group(big[3]), .group(soles[1]),
                  .group(empty), .group(big[4]), .group(archived), .group(soles[2]), .group(big[5])]
        nodes += loose[(2 * third)...]

        let remoteLoose = makeWorkspaces(min(3, remote - 1), &random, machine: Self.remoteMachine)
        let remoteMembers = makeWorkspaces(max(1, remote - 3), &random, machine: Self.remoteMachine)
        let remoteGroup = makeGroup(&random, members: remoteMembers)
        let remoteNodes = remoteLoose.map(SidebarNode.workspace) + [.group(remoteGroup)]

        sections = [
            SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes),
            SidebarSection(kind: .machine(SidebarMachine(id: Self.remoteMachine, name: "Build box", kind: .ssh)), nodes: remoteNodes),
        ]
    }

    // MARK: New rows and groups

    mutating func makeWorkspace(_ random: inout ReloadEquivRandom, machine: MachineID) -> SidebarWorkspace {
        serial += 1
        let word = Self.words[random.below(Self.words.count)]
        var ws = SidebarWorkspace(id: WorkspaceID("eq-\(serial)"), machineID: machine, title: "\(word) \(serial)",
                                  folder: Self.folders[random.below(Self.folders.count)])
        if random.chance(20) { ws.branch = "feat/\(word)" }
        if random.chance(10) { ws.unread = .dot }
        return ws
    }

    mutating func makeWorkspaces(_ count: Int, _ random: inout ReloadEquivRandom, machine: MachineID) -> [SidebarWorkspace] {
        var made: [SidebarWorkspace] = []
        for _ in 0..<max(0, count) { made.append(makeWorkspace(&random, machine: machine)) }
        return made
    }

    /// A new group of `members`; under `parent`, one level deeper than it (the model takes a group's depth from the
    /// parent listed before it).
    mutating func makeGroup(_ random: inout ReloadEquivRandom, name: String? = nil, members: [SidebarWorkspace],
                            parent: SidebarGroup? = nil, collapsed: Bool = false) -> SidebarGroup {
        serial += 1
        var group = SidebarGroup(id: GroupID("eq-g\(serial)"), name: name ?? "group \(serial)",
                                 color: Self.colors[random.below(Self.colors.count)], isCollapsed: collapsed, workspaces: members)
        if let parent { (group.parent, group.depth) = (parent.id, parent.depth + 1) }
        return group
    }

    // MARK: Reading

    var workspaceCount: Int { sections.reduce(0) { $0 + $1.nodes.reduce(0) { $0 + $1.workspaces.count } } }

    /// The machine whose rows section `section` lists.
    func machine(_ section: Int) -> MachineID {
        sections.indices.contains(section) ? sections[section].machine?.id ?? .local : .local
    }

    /// The places of the groups `keep` takes, in listed order.
    func groups(_ keep: (SidebarGroup) -> Bool = { _ in true }) -> [Place] {
        var found: [Place] = []
        for (s, section) in sections.enumerated() {
            for (n, node) in section.nodes.enumerated() {
                if case let .group(group) = node, keep(group) { found.append(Place(section: s, node: n)) }
            }
        }
        return found
    }

    /// The places of the top-level workspace rows, in listed order.
    func looseRows() -> [Place] {
        var found: [Place] = []
        for (s, section) in sections.enumerated() {
            for (n, node) in section.nodes.enumerated() {
                if case .workspace = node { found.append(Place(section: s, node: n)) }
            }
        }
        return found
    }

    /// The group at `place`'s node (its `member` is not read).
    func group(at place: Place) -> SidebarGroup? {
        guard sections.indices.contains(place.section), sections[place.section].nodes.indices.contains(place.node),
              case let .group(group) = sections[place.section].nodes[place.node] else { return nil }
        return group
    }

    func workspace(at place: Place) -> SidebarWorkspace? {
        guard sections.indices.contains(place.section), sections[place.section].nodes.indices.contains(place.node) else { return nil }
        switch sections[place.section].nodes[place.node] {
        case let .workspace(ws): return place.member == nil ? ws : nil
        case let .group(group): return place.member.flatMap { group.workspaces.indices.contains($0) ? group.workspaces[$0] : nil }
        case .item: return nil
        }
    }

    /// The places of the rows `keep` takes, in listed order: one walk of every row.
    func rows(_ keep: (SidebarWorkspace) -> Bool) -> [Place] {
        var found: [Place] = []
        for (s, section) in sections.enumerated() {
            for (n, node) in section.nodes.enumerated() {
                switch node {
                case let .workspace(ws): if keep(ws) { found.append(Place(section: s, node: n)) }
                case let .group(group):
                    for (m, ws) in group.workspaces.enumerated() where keep(ws) { found.append(Place(section: s, node: n, member: m)) }
                case .item: break
                }
            }
        }
        return found
    }

    func places(of ids: Set<WorkspaceID>) -> [Place] { ids.isEmpty ? [] : rows { ids.contains($0.id) } }

    func place(of id: WorkspaceID) -> Place? { rows { $0.id == id }.first }

    /// The nodes of the group at `place` and of the subgroups listed under it.
    func subtree(at place: Place) -> Range<Int> {
        let nodes = sections[place.section].nodes
        guard nodes.indices.contains(place.node), case let .group(root) = nodes[place.node] else { return place.node..<place.node }
        var ids: Set<GroupID> = [root.id]
        var end = place.node + 1
        while end < nodes.count, case let .group(group) = nodes[end], let parent = group.parent, ids.contains(parent) {
            ids.insert(group.id)
            end += 1
        }
        return place.node..<end
    }

    /// The indexes a top-level row or group may take in section `section`: never between a group and a subgroup
    /// listed under it.
    func topLevelSlots(_ section: Int) -> [Int] {
        let nodes = sections[section].nodes
        return (0...nodes.count).filter { index in
            guard index < nodes.count, case let .group(group) = nodes[index] else { return true }
            return group.parent == nil
        }
    }

    // MARK: Writing

    mutating func setWorkspace(_ ws: SidebarWorkspace, at place: Place) {
        if let member = place.member {
            updateGroup(at: place) { group in
                if group.workspaces.indices.contains(member) { group.workspaces[member] = ws }
            }
        } else if sections[place.section].nodes.indices.contains(place.node) {
            sections[place.section].nodes[place.node] = .workspace(ws)
        }
    }

    mutating func updateGroup(at place: Place, _ change: (inout SidebarGroup) -> Void) {
        guard sections.indices.contains(place.section), sections[place.section].nodes.indices.contains(place.node),
              case var .group(group) = sections[place.section].nodes[place.node] else { return }
        change(&group)
        sections[place.section].nodes[place.node] = .group(group)
    }

    /// Takes the workspace at `place` out: a member out of its group, or a top-level row's node out of its section.
    @discardableResult
    mutating func removeWorkspace(at place: Place) -> SidebarWorkspace? {
        if let member = place.member {
            var taken: SidebarWorkspace?
            updateGroup(at: place) { group in
                if group.workspaces.indices.contains(member) { taken = group.workspaces.remove(at: member) }
            }
            return taken
        }
        guard sections.indices.contains(place.section), sections[place.section].nodes.indices.contains(place.node),
              case let .workspace(ws) = sections[place.section].nodes[place.node] else { return nil }
        sections[place.section].nodes.remove(at: place.node)
        return ws
    }
}
