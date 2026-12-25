@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarListsOnceTests {
    private func workspace(_ id: String) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), title: id)
    }

    private func group(_ ids: [String]) -> SidebarNode {
        .group(SidebarGroup(id: GroupID("g"), name: "Group", workspaces: ids.map(workspace)))
    }

    @Test func duplicateListingsAcrossAndWithinGroups() {
        let target = WorkspaceID("a")
        let item = SidebarNode.item(SidebarListItem(id: "a", ref: .url("https://example.com"), title: "Link"))
        let fixtures: [([SidebarSection], Bool)] = [
            ([], false),
            ([SidebarSection(kind: .pinned, nodes: [item, group([])])], false),
            ([SidebarSection(kind: .pinned, nodes: [group(["b", "a", "c"])])], true),
            ([SidebarSection(kind: .pinned, nodes: [group(["a", "a", "b"])])], false),
            ([SidebarSection(kind: .pinned, nodes: [.workspace(workspace("a")), group(["b", "a"])])], false),
            ([SidebarSection(kind: .pinned, nodes: [group(["a"])]),
              SidebarSection(kind: .pinned, nodes: [group(["b", "a"])])], false),
            ([SidebarSection(kind: .pinned, nodes: [item, group(["b"]), .workspace(workspace("a"))])], true)
        ]
        for (sections, expected) in fixtures {
            #expect(SidebarModel.listsOnce(target, in: sections) == expected)
        }
    }

    @Test func uniquenessMatchesFullCountAcrossSeededLists() {
        var seed: UInt64 = 57189
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        for fixture in 0..<1_000 {
            let sections = (0..<next(7)).map { _ in
                SidebarSection(kind: .pinned, nodes: (0..<next(12)).map { i in
                    switch next(3) {
                    case 0: .workspace(workspace("w\(next(30))"))
                    case 1: group((0..<next(30)).map { _ in "w\(next(30))" })
                    default: .item(SidebarListItem(id: "item-\(i)", ref: .url("https://example.com"), title: "Link"))
                    }
                })
            }
            let target = WorkspaceID("w\(next(40))")
            let expected = sections.flatMap(\.workspaces).filter { $0.id == target }.count == 1
            #expect(SidebarModel.listsOnce(target, in: sections) == expected, "fixture \(fixture)")
        }
    }
}
