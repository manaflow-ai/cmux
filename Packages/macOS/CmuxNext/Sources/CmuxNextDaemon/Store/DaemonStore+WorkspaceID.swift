extension DaemonStore {
    /// The workspace with `WorkspaceModel.id` `id`, in O(1) from the index
    /// the store keeps (StoreIndex). It reads `workspaces` first, so a tracked
    /// caller still hears a workspace come or go.
    public func workspace(id: String) -> WorkspaceModel? {
        _ = workspaces
        return index.workspacesByID[id]
    }

    /// ``workspace(id:)`` without reading ``workspaces``: for a caller that resolves many ids in one pass and read the
    /// list once itself (``MachineRegistry/workspaceLookup()``). Field hang 68046daecf: a sidebar pass asked
    /// `workspace(id:)` per workspace, each one an observation access on the main thread.
    public func workspace(indexedID id: String) -> WorkspaceModel? {
        index.workspacesByID[id]
    }

    /// The ids ``workspace(indexedID:)`` answers, without reading ``workspaces``: for a pass that asks which of
    /// several stores lists each of many ids (`WindowManager.reconcileMembership`) and builds one set instead.
    public var indexedWorkspaceIDs: Dictionary<String, WorkspaceModel>.Keys { index.workspacesByID.keys }

    /// The workspace whose public id is `id`, in O(1) from the index. It reads `workspaces` first,
    /// so a tracked caller (a wait for a reopened workspace) still hears a workspace come or go.
    public func workspace(resourceID id: ResourceID) -> WorkspaceModel? {
        _ = workspaces
        return index.workspacesByResource[id]
    }

    /// The first daemon terminal of workspace `id` (never a provisional stand-in): the terminal the keys typed for a new
    /// workspace go into once the window shows it.
    public func firstTerminalTab(ofWorkspace id: String) -> TabModel? {
        workspace(id: id)?.screens.flatMap(\.panes).flatMap(\.tabs).first { $0.kind == .pty && !ProvisionalTab.isProvisional(surface: $0.surface) }
    }

    /// Whether this store's tree holds `workspace` (by identity), in O(1) from the index. It reads no observable: a
    /// caller that holds the model already re-runs on that model's own changes, and must not re-run on every workspace
    /// made or closed elsewhere (TYPING UNDER LOAD F6: a sidebar row asked `workspace(id:)` and observed every workspace).
    public func holds(_ workspace: WorkspaceModel) -> Bool {
        index.workspacesByID[workspace.id] === workspace
    }

    /// Untracked O(1) parent workspace ID lookup for bus/off-screen subscribers (avoids registering `@Observable` tracking).
    public func workspaceID(containingTab id: String) -> String? {
        guard let tab = index.tabsByID[id] ?? index.tabsByResource[ResourceID(rawValue: id)],
              let pane = index.pane(holding: tab),
              let screen = index.screen(holding: pane),
              let ws = index.workspace(holding: screen) else { return nil }
        return ws.id
    }

    /// Untracked O(1) parent workspace ID lookup for a pane handle.
    public func workspaceID(containingPane handle: PaneID) -> String? {
        guard let pane = index.panesByHandle[handle],
              let screen = index.screen(holding: pane),
              let ws = index.workspace(holding: screen) else { return nil }
        return ws.id
    }

    /// Untracked O(1) workspace IDs owning any tab attached to acpmux `session`.
    public func workspaceIDs(forAgentSession session: String) -> [String] {
        var ids: [String] = []
        for tab in index.tabs(agentSession: session) {
            if let pane = index.pane(holding: tab),
               let screen = index.screen(holding: pane),
               let ws = index.workspace(holding: screen) {
                ids.append(ws.id)
            }
        }
        return ids
    }
}
