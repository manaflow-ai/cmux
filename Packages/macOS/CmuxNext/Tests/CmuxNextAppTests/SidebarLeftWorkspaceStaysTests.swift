import AppKit
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Leo 2026-11-30, on Settings… from the profile menu: the click showed the window's Settings tab, which lives in
/// another workspace, and the workspace he was in disappeared from the sidebar. That workspace's chat was started by
/// an agent, and with `sidebar.showAgentSessions` off (the default) such a row drew only while selected: showing
/// any other workspace took it away. Leaving a workspace never hides it now.
@MainActor @Suite(.serialized) struct SidebarLeftWorkspaceStaysTests {
    /// A: the workspace Leo was in (its chat has a lineage parent). B: the one holding the window's Settings tab.
    private static let a = WorkspaceID("ws-a"), b = WorkspaceID("ws-b-settings"), parent = WorkspaceID("ws-parent")
    private static let other = WorkspaceID("ws-other-started")

    private static func model(active: WorkspaceID) -> SidebarModel {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = [a, b, parent, other].map { SidebarNode.workspace(SidebarWorkspace(id: $0, title: $0.rawValue)) }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: active)
        model.selection = [active]
        return model
    }

    private static func withHiddenStarted<T>(_ body: () throws -> T) rethrows -> T {
        let tree = SidebarSessionTree.shared
        let (was, override) = (tree.state, tree.showsStartedOverride)
        tree.showsStartedOverride = false
        tree.state = SidebarSessionTreeState(parents: [a: parent, other: parent])
        defer { (tree.state, tree.showsStartedOverride) = (was, override) }
        return try body()
    }

    /// Open Settings from workspace A while the Settings tab lives in workspace B: the window shows B, and A stays
    /// listed and drawn in the sidebar.
    @Test func openingSettingsFromAKeepsAVisible() {
        Self.withHiddenStarted {
            let model = Self.model(active: Self.a)
            #expect(model.visibleWorkspaceIDs.contains(Self.a.rawValue))
            // SettingsWindowService.revealSettingsTab: the window shows the workspace that holds the Settings tab.
            model.apply(.select(Self.b))
            #expect(model.activeWorkspaceID == Self.b)
            #expect(model.visibleWorkspaceIDs.contains(Self.a.rawValue), "the workspace Settings was opened from left the sidebar")
            #expect(model.visibleWorkspaceIDs.contains(Self.b.rawValue))
            // The list's own layout (what draws), not only the numbering order.
            let list = SidebarListView(model: model)
            let drawn = SidebarLayout.make(sections: model.sections, metrics: .standard, options: list.options(includeGap: false)).rows
            #expect(drawn.contains { $0.key == .workspace(Self.a) }, "the list does not draw A after Settings showed B")
        }
    }

    /// Only a session the person showed keeps its row: another agent-started session stays hidden, as before, and a
    /// closed one is forgotten.
    @Test func onlyShownStartedSessionsStay() {
        Self.withHiddenStarted {
            let model = Self.model(active: Self.a)
            model.apply(.select(Self.b))
            #expect(!model.visibleWorkspaceIDs.contains(Self.other.rawValue))
            #expect(model.keptStartedRows == [Self.a, Self.b])
            model.apply(.close([Self.a]))
            #expect(!model.keptStartedRows.contains(Self.a))
        }
    }
}
