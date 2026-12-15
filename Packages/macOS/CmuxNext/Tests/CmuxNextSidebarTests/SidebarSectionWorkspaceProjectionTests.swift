@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarSectionWorkspaceProjectionTests {
    private func workspace(_ id: String, title: String? = nil) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), title: title ?? id)
    }

    private func group(_ members: [SidebarWorkspace]) -> SidebarNode {
        .group(SidebarGroup(id: GroupID("g"), name: "Group", workspaces: members))
    }

    @Test func singleAndMultipleNodesKeepWorkspaceOrder() {
        let a = workspace("a"), b = workspace("b"), duplicate = workspace("a", title: "Second a")
        let item = SidebarNode.item(SidebarListItem(id: "b", ref: .url("https://example.com"), title: "Link"))
        let nodes: [SidebarNode] = [.workspace(a), group([b, duplicate]), item, group([])]
        for list in [[], [.workspace(a)], [group([])], [group([a, b, duplicate])], [item], nodes, nodes + nodes] {
            let section = SidebarSection(kind: .pinned, nodes: list)
            #expect(section.workspaces == list.flatMap(\.workspaces))
        }
    }

    @Test func modifyingReturnedRowsLeavesTheSectionUnchanged() {
        let originals = [workspace("a"), workspace("b"), workspace("a", title: "Second a")]
        let section = SidebarSection(kind: .pinned, nodes: [group(originals)])
        var returned = section.workspaces
        returned[0].title = "Updated"
        returned.removeLast()
        returned.append(workspace("new"))
        #expect(section.workspaces == originals)
        #expect(returned.map(\.id.rawValue) == ["a", "b", "new"])
        #expect(returned[0].title == "Updated")
    }
}
