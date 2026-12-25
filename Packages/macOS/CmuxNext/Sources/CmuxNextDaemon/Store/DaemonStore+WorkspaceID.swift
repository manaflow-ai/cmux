extension DaemonStore {
    /// The workspace with `WorkspaceModel.id` `id`, in O(1) from the index
    /// the store keeps (StoreIndex). It reads `workspaces` first, so a tracked
    /// caller still hears a workspace come or go.
    public func workspace(id: String) -> WorkspaceModel? {
        #if DEBUG
        workspaceLookupCount &+= 1
        #endif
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
    public func workspace(idOrResource id: String) -> WorkspaceModel? { workspace(id: id) ?? workspace(resourceID: ResourceID(rawValue: id)) }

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
    public func pane(id: String) -> PaneModel? { index.pane(id: id) }
    public func pane(resourceID id: ResourceID) -> PaneModel? { index.panesByResource[id] }
    public func workspace(containingPaneID id: String) -> WorkspaceModel? { index.pane(id: id).flatMap(index.screen(holding:)).flatMap(index.workspace(holding:)) }
}
