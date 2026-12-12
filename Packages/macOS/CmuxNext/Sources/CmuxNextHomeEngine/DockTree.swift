import CmuxNextDaemon

/// The slice of the workspace tree the Rust dock ops read (`dock/tree.rs` in cmux-home-rules; the types are
/// generated from it, home_rules.json): built from the live models on the main actor, then sent as JSON.
extension DockWorkspace {
    @MainActor init(_ workspace: WorkspaceModel) {
        self.init(kind: workspace.kind, screens: workspace.screens.map(DockScreen.init))
    }
}

extension DockWorkspace.DockScreen {
    @MainActor init(_ screen: ScreenModel) {
        self.init(resourceID: screen.resourceID?.rawValue,
                  columns: screen.columns.map(DockWorkspace.DockColumn.init),
                  panes: screen.panes.map(DockWorkspace.DockPane.init))
    }
}

extension DockWorkspace.DockColumn {
    @MainActor init(_ column: ColumnSnapshot) {
        // The rules name the agent chat role `agentChat` (the Swift case name).
        let dock = column.dock.map { dock in
            DockWorkspace.DockEnd(edge: dock.edge.rawValue, role: dock.role == .agentChat ? "agentChat" : "",
                                  isPinned: dock.isPinned, allowsTabs: dock.allowsTabs)
        }
        self.init(paneIDs: column.layout.paneIDs.map(\.rawValue), dock: dock)
    }
}

extension DockWorkspace.DockPane {
    @MainActor init(_ pane: PaneModel) {
        self.init(handle: pane.handle.rawValue, resourceID: pane.resourceID?.rawValue, tabs: pane.tabs.map(DockWorkspace.DockTab.init))
    }
}

extension DockWorkspace.DockTab {
    @MainActor init(_ tab: TabModel) {
        self.init(id: tab.id, surface: tab.surface.rawValue, kind: tab.kind.rawValue, page: tab.page,
                  conversation: tab.snapshot.conversation?.conversation, hasAgentSession: tab.agentSession != nil,
                  dead: tab.dead, name: tab.name, hasAgent: tab.agent != nil, commandRunning: tab.runningCommandSinceMs != nil,
                  hasProgramStatus: !tab.programStatus.isEmpty, hasRelaunch: tab.relaunch != nil, isRemote: tab.remote != nil,
                  showsUnread: tab.showsUnread, pinned: tab.pinned, inTabGroup: tab.tabGroup != nil, cwd: tab.cwd,
                  title: tab.titleText)
    }
}
