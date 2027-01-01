@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarHostGroupWrappingTests {
    private let machine = SidebarMachine(id: MachineID("remote"), name: "Remote", kind: .ssh)

    private func workspace(_ id: String, title: String? = nil) -> SidebarNode {
        .workspace(SidebarWorkspace(id: WorkspaceID(id), title: title ?? id))
    }

    private func item(_ id: String) -> SidebarNode {
        .item(SidebarListItem(id: id, ref: .url("https://example.com"), title: id))
    }

    private func group(_ id: String, nested: Bool = false) -> SidebarNode {
        var group = SidebarGroup(id: GroupID(id), name: id, workspaces: [])
        if nested { group.parent = GroupID("existing-parent"); group.depth = 2 }
        return .group(group)
    }

    private func baseline(_ section: SidebarSection, look: SidebarHostGroupLook) -> SidebarSection {
        guard section.isHostGroup, case let .machine(machine) = section.kind, machine.kind != .local else { return section }
        let id = SidebarGroup.hostGroupID(machine.id)
        var host = SidebarGroup(id: id, name: machine.name, color: .grey, isCollapsed: section.isCollapsed, workspaces: [])
        host.tint = .none
        host.machine = machine
        host.hostLook = look
        var members: [SidebarGroupMember] = [], groups: [SidebarNode] = []
        for node in section.nodes {
            switch node {
            case let .workspace(row): members.append(.workspace(row))
            case let .item(item): members.append(.item(item))
            case var .group(group):
                if group.parent == nil { group.parent = id }
                group.depth += 1
                groups.append(.group(group))
            }
        }
        host.setMembers(members)
        var result = section
        result.nodes = [.group(host)] + groups
        result.isCollapsed = false
        result.drawsAsGroup = true
        return result
    }

    @Test func anchorsAndNestedGroupsArePreserved() throws {
        var section = SidebarSection(kind: .machine(machine), isCollapsed: true,
            nodes: [item("lead"), workspace("a"), group("g"), item("after-a"),
                    workspace("a", title: "Repeated"), group("nested", nested: true), item("repeat-anchor")])
        section.isHostGroup = true
        let wrapped = section.wrappedAsHostGroup(look: .dotOnly)
        #expect(wrapped == baseline(section, look: .dotOnly))
        guard case let .group(host)? = wrapped.nodes.first else { Issue.record("missing host group"); return }
        #expect(host.items.map(\.after) == [nil, WorkspaceID("a"), WorkspaceID("a")])
        #expect(host.workspaces.map(\.id) == [WorkspaceID("a"), WorkspaceID("a")])
        #expect(host.isCollapsed && !wrapped.isCollapsed && wrapped.drawsAsGroup)
        try #require(wrapped.nodes.count == 3)
        guard case let .group(child) = wrapped.nodes[1], case let .group(nested) = wrapped.nodes[2] else {
            Issue.record("missing nested groups"); return
        }
        #expect(child.parent == host.id && child.depth == 1)
        #expect(nested.parent == GroupID("existing-parent") && nested.depth == 3)
    }

    @Test func wrappingMatchesPreviousAssemblyAcrossSeededSections() {
        var seed: UInt64 = 74
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        for fixture in 0..<1_000 {
            let kind: SidebarSection.Kind = fixture % 5 == 0 ? .pinned : fixture % 7 == 0
                ? .machine(SidebarMachine(id: .local, name: "Local", kind: .local)) : .machine(machine)
            let nodes = (0..<next(40)).map { i in
                switch next(3) {
                case 0: workspace("w\(next(20))", title: "Row \(i)")
                case 1: item("i\(i)")
                default: group("g\(i)", nested: next(2) == 0)
                }
            }
            var section = SidebarSection(kind: kind, isCollapsed: fixture % 3 == 0, nodes: nodes)
            section.isHostGroup = fixture % 4 != 0
            let look = SidebarHostGroupLook.allCases[next(SidebarHostGroupLook.allCases.count)]
            #expect(section.wrappedAsHostGroup(look: look) == baseline(section, look: look), "fixture \(fixture)")
        }
    }
}
