extension DaemonStore {
    /// The workspace with `WorkspaceModel.id` `id`, in O(1) from the index
    /// the store keeps (StoreIndex). It reads only `id`'s own cell (``IDWaitCells``), not `workspaces`: a tracked
    /// caller hears the workspace come, go or be replaced by another record, and no other workspace's change and
    /// no reorder of the list (a New Workspace in a session of 1,200 wakes no reader of an old workspace).
    public func workspace(id: String) -> WorkspaceModel? {
        index.workspaceIDWaits.read(id)
        return index.workspacesByID[id]
    }

    /// ``workspace(id:)`` without reading ``workspaces``: for a caller that resolves many ids in one pass and read the
    /// list once itself (``MachineRegistry/workspaceLookup()``). Field hang 68046daecf: a sidebar pass asked
    /// `workspace(id:)` per workspace, each one an observation access on the main thread.
    public func workspace(indexedID id: String) -> WorkspaceModel? {
        index.workspacesByID[id]
    }

    /// The home workspace's id (kind `home`), in O(1) from the index, reading no observable: no walk of the list.
    public var homeWorkspaceID: String? { index.homeWorkspace?.id }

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
}
