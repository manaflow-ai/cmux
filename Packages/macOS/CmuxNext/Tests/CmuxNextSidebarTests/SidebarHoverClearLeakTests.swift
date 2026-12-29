import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// When a hovered workspace row leaves the sidebar (removed in layout, folded under a group, lifted for
/// drag, or recycled), `SidebarListView` must clear downstream hover-prefetch callbacks (`onHoverWorkspace(nil)`
/// and `onHoverTab(nil)`) and cancel any pending scroll-settle forward so stale prewarm timers never fire.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarHoverClearLeakTests {
    private static func makeWorkspace(_ id: String, title: String, focusedTab: String) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: WorkspaceID(id), title: title)
        ws.focusedTab = TabID(focusedTab)
        return ws
    }

    private static func makeList(grouped: Bool = false) -> (SidebarListView, SidebarModel, NSWindow) {
        let ws1 = makeWorkspace("ws-1", title: "One", focusedTab: "tab-1")
        let ws2 = makeWorkspace("ws-2", title: "Two", focusedTab: "tab-2")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes: [SidebarNode] = grouped
            ? [.group(SidebarGroup(id: GroupID("grp-1"), name: "Group", workspaces: [ws1, ws2]))]
            : [.workspace(ws1), .workspace(ws2)]
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        list.reload(animated: false)
        return (list, model, window)
    }

    @Test func removingHoveredWorkspaceRowClearsHoverPrefetch() throws {
        let (list, model, window) = Self.makeList()
        defer { window.close() }
        var workspaces: [WorkspaceID?] = []
        var tabs: [TabID?] = []
        list.onHoverWorkspace = { workspaces.append($0) }
        list.onHoverTab = { tabs.append($0) }

        list.setHovered(.workspace(WorkspaceID("ws-1")))
        #expect(workspaces.last == WorkspaceID("ws-1"))
        #expect(tabs.last == TabID("tab-1"))

        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ws2 = Self.makeWorkspace("ws-2", title: "Two", focusedTab: "tab-2")
        model.sections = [SidebarSection(kind: .machine(machine), nodes: [.workspace(ws2)])]
        list.reload(animated: false)

        #expect(list.hoveredKey == nil)
        #expect((workspaces.last ?? nil) == nil)
        #expect((tabs.last ?? nil) == nil)
    }

    @Test func foldingGroupWithHoveredWorkspaceRowClearsHoverPrefetch() throws {
        let (list, model, window) = Self.makeList(grouped: true)
        defer { window.close() }
        var workspaces: [WorkspaceID?] = []
        var tabs: [TabID?] = []
        list.onHoverWorkspace = { workspaces.append($0) }
        list.onHoverTab = { tabs.append($0) }

        list.setHovered(.workspace(WorkspaceID("ws-1")))
        #expect(workspaces.last == WorkspaceID("ws-1"))
        #expect(tabs.last == TabID("tab-1"))

        _ = model.setGroupCollapsed(GroupID("grp-1"), true)
        list.reload(animated: false)

        #expect(list.hoveredKey == nil)
        #expect((workspaces.last ?? nil) == nil)
        #expect((tabs.last ?? nil) == nil)
    }

    @Test func liftingHoveredWorkspaceRowClearsHoverPrefetch() throws {
        let (list, _, window) = Self.makeList()
        defer { window.close() }
        var workspaces: [WorkspaceID?] = []
        var tabs: [TabID?] = []
        list.onHoverWorkspace = { workspaces.append($0) }
        list.onHoverTab = { tabs.append($0) }

        let row = try #require(list.displayed.rows.first { $0.key == .workspace(WorkspaceID("ws-1")) })
        list.setHovered(row.key)
        #expect(workspaces.last == WorkspaceID("ws-1"))
        #expect(tabs.last == TabID("tab-1"))

        let lent = list.lendRowView(row)
        #expect(lent != nil)
        #expect(list.hoveredKey == nil)
        #expect((workspaces.last ?? nil) == nil)
        #expect((tabs.last ?? nil) == nil)
    }
}
