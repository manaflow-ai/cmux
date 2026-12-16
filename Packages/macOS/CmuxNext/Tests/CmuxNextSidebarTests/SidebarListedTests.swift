@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarListedTests {
    private func workspace(_ id: String) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), title: id)
    }

    private func group(_ id: String, _ members: [String]) -> SidebarNode {
        .group(SidebarGroup(id: GroupID(id), name: id, workspaces: members.map(workspace)))
    }

    @Test func matchesLooseAndGroupedIDsWithoutCountingDuplicatesOrItems() {
        let sections = [
            SidebarSection(kind: .pinned, nodes: [.workspace(workspace("a")), group("g1", ["a", "b", "b"]),
                .item(SidebarListItem(id: "missing", ref: .url("https://example.com"), title: "Link"))]),
            SidebarSection(kind: .pinned, nodes: [group("g2", ["c", "a"]), .workspace(workspace("d"))])
        ]
        #expect(SidebarSection.listed([], in: sections).isEmpty)
        #expect(SidebarSection.listed(["a", "b"], in: sections) == ["a", "b"])
        #expect(SidebarSection.listed(["b", "d"], in: sections) == ["b", "d"])
        #expect(SidebarSection.listed(["a", "c", "missing"], in: sections) == ["a", "c"])
        #expect(SidebarSection.listed(["missing"], in: sections).isEmpty)
        #expect(SidebarSection.listed(["a"], in: []).isEmpty)
    }

    @Test func matchesSetIntersectionAcrossSeededLists() {
        var seed: UInt64 = 97
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        for _ in 0..<800 {
            var sections: [SidebarSection] = []
            for s in 0..<next(8) {
                var nodes: [SidebarNode] = []
                for n in 0..<next(12) {
                    if next(2) == 0 {
                        nodes.append(.workspace(workspace("w\(next(30))")))
                    } else {
                        nodes.append(group("g\(s)-\(n)", (0..<next(8)).map { _ in "w\(next(30))" }))
                    }
                }
                sections.append(SidebarSection(kind: .pinned, nodes: nodes))
            }
            let requested = Set((0..<next(12)).map { _ in "w\(next(40))" })
            let oracle = requested.intersection(sections.flatMap(\.workspaces).map(\.id.rawValue))
            #expect(SidebarSection.listed(requested, in: sections) == oracle)
        }
    }
}
