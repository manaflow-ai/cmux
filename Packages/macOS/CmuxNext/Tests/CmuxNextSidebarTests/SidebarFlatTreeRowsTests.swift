@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarFlatTreeRowsTests {
    private let parent = WorkspaceID("parent")
    private let child = WorkspaceID("child")

    private func nodes() -> [SidebarNode] {
        [.workspace(SidebarWorkspace(id: child, title: "Child")),
         .group(SidebarGroup(id: GroupID("group"), name: "Group", workspaces: [])),
         .workspace(SidebarWorkspace(id: parent, title: "Parent"))]
    }

    private func expectFlat(_ rows: [SidebarLayout.TreeRow], count: Int) {
        #expect(rows.map(\.index) == Array(0..<count))
        #expect(rows.allSatisfy { $0.depth == 0 && $0.fold == nil && $0.rollUp == nil })
    }

    @Test func flatListsKeepEveryEntryWithOrWithoutAnEmptyTree() {
        let fixtures = [[], nodes(), nodes() + nodes()]
        let trees: [SidebarSessionTreeState?] = [nil, .init(),
            .init(states: [child: .blocked], collapsed: [parent], foldsDeep: true, hidesStarted: true, keeps: [child]),
            .init(states: [child: .blocked], collapsed: [parent], foldsDeep: true)]
        for tree in trees {
            for filtering in [false, true] {
                for list in fixtures {
                    expectFlat(SidebarLayout.treeRows(list, tree: tree, filtering: filtering), count: list.count)
                    let ids = SidebarLayout.workspaceIDs(list)
                    var reads = 0
                    let rows = SidebarLayout.treeRows(ids, workspace: { _ in reads += 1; return nil }, tree: tree, filtering: filtering)
                    expectFlat(rows, count: ids.count)
                    #expect(reads == 0)
                }
            }
        }
    }

    @Test func nonemptyTreeStillNestsFoldsAndHidesChildren() {
        let list = nodes()
        let parents = [child: parent]
        let nested = SidebarLayout.treeRows(list, tree: .init(parents: parents), filtering: false)
        #expect(nested.map(\.index) == [1, 2, 0])
        #expect(nested.map(\.depth) == [0, 0, 1])
        let folded = SidebarLayout.treeRows(list, tree: .init(parents: parents, collapsed: [parent]), filtering: false)
        #expect(folded.map(\.index) == [1, 2])
        let hidden = SidebarLayout.treeRows(list, tree: .init(parents: parents, hidesStarted: true), filtering: false)
        #expect(hidden.map(\.index) == [1, 2])
        let kept = SidebarLayout.treeRows(list, tree: .init(parents: parents, hidesStarted: true, keeps: [child]), filtering: false)
        expectFlat(kept, count: list.count)
        let filtered = SidebarLayout.treeRows(list, tree: .init(parents: parents, hidesStarted: true), filtering: true)
        expectFlat(filtered, count: list.count)
    }
}
