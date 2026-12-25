import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Projects and Recents (`sidebar.groupBy` = recents): every group under one "Projects" header, the first five then
/// "Show N more", and every workspace in no group under one "Recents" header, in the model's order (#80655) (Lawrence
/// 2026-11-05: "similar thing in sidebar as chatgpt app ... projects/groups at the top, and show more, and you have
/// recents as well").
@MainActor @Suite(.serialized) struct SidebarRecentsLayoutTests {
    static let local = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let builder = SidebarMachine(id: MachineID("builder"), name: "Builder", kind: .ssh)
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func ws(_ id: String, minutesAgo: Double? = nil) -> SidebarWorkspace {
        var row = SidebarWorkspace(id: WorkspaceID(id), title: id)
        row.lastActivity = minutesAgo.map { t0.addingTimeInterval(-$0 * 60) }
        return row
    }

    static func group(_ id: String, _ members: [SidebarWorkspace], parent: String? = nil) -> SidebarNode {
        var group = SidebarGroup(id: GroupID(id), name: id.uppercased(), color: .green, workspaces: members)
        if let parent {
            group.parent = GroupID(parent)
            group.depth = 1
        }
        return .group(group)
    }

    /// Loose a (10 min ago), b (never), c (1 min ago); group g: g1.
    static func sections() -> [SidebarSection] {
        [SidebarSection(kind: .machine(local), nodes: [
            .workspace(ws("a", minutesAgo: 10)), group("g", [ws("g1")]), .workspace(ws("b")), .workspace(ws("c", minutesAgo: 1)),
        ])]
    }

    static func options(_ by: SidebarGroupBy = .recents, active: String? = nil, openProjects: Bool = false) -> SidebarLayoutOptions {
        var o = SidebarLayoutOptions()
        o.grouping.by = by
        o.activeWorkspaceID = active.map(WorkspaceID.init)
        if openProjects { o.openShowMore = [.projects] }
        return o
    }

    static func keys(_ o: SidebarLayoutOptions, _ sections: [SidebarSection] = sections()) -> [SidebarRowKey] {
        SidebarLayout.make(sections: sections, metrics: .standard, options: o).rows.map(\.key)
            .filter { if case .section = $0 { false } else { true } }
    }

    static func w(_ id: String) -> SidebarRowKey { .workspace(WorkspaceID(id)) }
    static func g(_ id: String) -> SidebarRowKey { .group(GroupID(id)) }

    /// Seven groups g0...g6 of one member each, then loose x.
    static func manyGroups(_ count: Int = 7) -> [SidebarSection] {
        [SidebarSection(kind: .machine(local), nodes: (0..<count).map { group("g\($0)", [ws("m\($0)")]) } + [.workspace(ws("x"))])]
    }

    /// Recents keeps the model's order (#80655): c is the newest and still lists last, and new activity in any row
    /// moves none of them.
    @Test func groupsListUnderProjectsThenLooseRowsUnderRecentsInTheModelsOrder() {
        let order: [SidebarRowKey] = [
            .listHeader(.projects), Self.g("g"), Self.w("g1"),
            .listHeader(.recents), Self.w("a"), Self.w("b"), Self.w("c"),
        ]
        #expect(Self.keys(Self.options()) == order)
        for active in ["a", "b", "c"] {
            let nodes: [SidebarNode] = [.workspace(Self.ws("a", minutesAgo: active == "a" ? 0 : 10)), Self.group("g", [Self.ws("g1")]),
                                        .workspace(Self.ws("b", minutesAgo: active == "b" ? 0 : nil)),
                                        .workspace(Self.ws("c", minutesAgo: active == "c" ? 0 : 1))]
            #expect(Self.keys(Self.options(), [SidebarSection(kind: .machine(Self.local), nodes: nodes)]) == order,
                    "new activity in \(active) moved a row")
        }
    }

    @Test func theHeadersCountTheirLists() throws {
        let layout = SidebarLayout.make(sections: Self.sections(), metrics: .standard, options: Self.options())
        #expect(try #require(layout.row(for: .listHeader(.projects))).childCount == 1)
        #expect(try #require(layout.row(for: .listHeader(.recents))).childCount == 3)
    }

    @Test func pastFiveGroupsTheRestFoldBehindShowMore() throws {
        let keys = Self.keys(Self.options(), Self.manyGroups())
        #expect(keys.filter { if case .group = $0 { true } else { false } } == (0..<5).map { Self.g("g\($0)") })
        let layout = SidebarLayout.make(sections: Self.manyGroups(), metrics: .standard, options: Self.options())
        let more = try #require(layout.row(for: .showMore(.projects)))
        #expect(more.isCollapsed)
        #expect(more.childCount == 2)
        // The Show more row ends Projects: Recents follows it.
        let recents = try #require(layout.row(for: .listHeader(.recents)))
        #expect(more.y < recents.y)
    }

    @Test func openedProjectsListEveryGroupAndShowFewer() throws {
        let layout = SidebarLayout.make(sections: Self.manyGroups(), metrics: .standard, options: Self.options(openProjects: true))
        #expect(layout.rows.filter { if case .group = $0.key { true } else { false } }.count == 7)
        #expect(try #require(layout.row(for: .showMore(.projects))).isCollapsed == false)
    }

    @Test func oneGroupOverTheLimitShowsWhole() {
        let keys = Self.keys(Self.options(), Self.manyGroups(6))
        #expect(keys.filter { if case .group = $0 { true } else { false } }.count == 6)
        #expect(!keys.contains(.showMore(.projects)))
    }

    @Test func theActiveWorkspacesGroupStaysListed() {
        let keys = Self.keys(Self.options(active: "m6"), Self.manyGroups())
        #expect(keys.contains(Self.g("g6")) && keys.contains(Self.w("m6")))
    }

    @Test func aHiddenGroupsSubgroupsHideWithIt() {
        let nodes = (0..<7).map { Self.group("g\($0)", [Self.ws("m\($0)")]) } + [Self.group("sub", [Self.ws("s1")], parent: "g6")]
        let keys = Self.keys(Self.options(), [SidebarSection(kind: .machine(Self.local), nodes: nodes)])
        #expect(!keys.contains(Self.g("sub")) && !keys.contains(Self.w("s1")))
    }

    @Test func twoComputersShareOneProjectsAndOneRecents() {
        let sections = [
            SidebarSection(kind: .machine(Self.local), nodes: [.workspace(Self.ws("a", minutesAgo: 5)), Self.group("g", [Self.ws("g1")])]),
            SidebarSection(kind: .machine(Self.builder), nodes: [.workspace(Self.ws("x", minutesAgo: 1)), Self.group("h", [Self.ws("h1")])]),
        ]
        var o = Self.options()
        o.flattensMachines = true
        #expect(Self.keys(o, sections) == [
            .listHeader(.projects), Self.g("g"), Self.w("g1"), Self.g("h"), Self.w("h1"),
            .listHeader(.recents), Self.w("a"), Self.w("x"),
        ])
    }

    @Test func noGroupsDrawsNoProjectsHeader() {
        let sections = [SidebarSection(kind: .machine(Self.local), nodes: [.workspace(Self.ws("a")), .workspace(Self.ws("b"))])]
        #expect(Self.keys(Self.options(), sections) == [.listHeader(.recents), Self.w("a"), Self.w("b")])
    }

    @Test func aFilterListsMatchesInPlace() {
        var o = Self.options()
        o.filterMatches = [WorkspaceID("a"), WorkspaceID("g1")]
        let keys = Self.keys(o)
        #expect(!keys.contains(.listHeader(.projects)) && !keys.contains(.listHeader(.recents)))
        #expect(keys.contains(Self.w("a")) && keys.contains(Self.w("g1")))
    }

    @Test func offDrawsTheListAsBefore() {
        let keys = Self.keys(Self.options(.none))
        #expect(!keys.contains(.listHeader(.projects)) && !keys.contains(.listHeader(.recents)))
        #expect(keys == [Self.w("a"), Self.g("g"), Self.w("g1"), Self.w("b"), Self.w("c")])
    }

    @Test func groupByStatusWinsOverRecents() {
        var o = Self.options()
        o.grouping.setByStatus(true)
        #expect(!Self.keys(o).contains(.listHeader(.recents)))
    }

    @Test func everyRowKeyAppearsOnce() {
        let keys = Self.keys(Self.options(openProjects: true), Self.manyGroups())
        #expect(Set(keys).count == keys.count)
    }
    /// With the Archive section on, archived groups leave the sidebar (cmux#51635): Recents draws none of them, and they add no Show more.
    @Test func archivedGroupsLeaveTheSidebar() {
        let archived: [SidebarNode] = (0..<7).map { index in
            var member = Self.ws("a\(index)")
            member.isArchived = true
            var group = SidebarGroup(id: GroupID("z\(index)"), name: "Z\(index)", color: .green, workspaces: [member])
            group.isArchived = true
            return .group(group)
        }
        var o = Self.options()
        o.foldsDone = true
        o.archiveSection = true // off by default since `sinksArchived`
        let keys = Self.keys(o, [SidebarSection(kind: .machine(Self.local), nodes: [.workspace(Self.ws("x"))] + archived)])
        #expect(!keys.contains { if case .group = $0 { true } else { false } })
        #expect(keys.contains(Self.w("x")))
        #expect(!keys.contains(.showMore(.projects)))
    }
    /// A project past the first five whose workspace needs you lists, as a row past the row limit does.
    @Test func aProjectThatNeedsYouListsPastFive() {
        var sections = Self.manyGroups()
        guard case var .group(sixth) = sections[0].nodes[6] else { Issue.record("no seventh group"); return }
        sixth.workspaces[0].agentChip = .needsYou
        sections[0].nodes[6] = .group(sixth)
        let keys = Self.keys(Self.options(), sections)
        #expect(keys.contains(Self.g("g6")) && !keys.contains(Self.g("g5")))
    }
}
