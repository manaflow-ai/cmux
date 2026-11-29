/// `DaemonStore.workspace(id:)` over several stores for many ids in one pass (field hangs 68046daecf, 8037fb8209,
/// 7b687e835f: a sidebar pass looked every workspace up on its own, and each lookup was one observation access on
/// `workspaces`, plus, for a remote workspace, one local miss and one new remote-store array, on the main thread).
/// Each store's list is read (tracked, so a workspace coming or going still re-runs the pass) once, the first time a
/// lookup reaches it, and the remote stores are listed once; every id after that is one index lookup.
@MainActor
public struct WorkspaceLookup {
    private let local: DaemonStore
    private let listRemotes: () -> [DaemonStore]
    private var remotes: [DaemonStore]?
    private var read: Set<ObjectIdentifier> = []

    public init(_ local: DaemonStore, remotes: @escaping () -> [DaemonStore]) {
        self.local = local
        self.listRemotes = remotes
        _ = local.workspaces
    }

    /// The workspace whose public id is `id` and the store that lists it: the local store first, then each remote.
    public mutating func find(_ id: String) -> (WorkspaceModel, DaemonStore)? {
        if let workspace = local.workspace(indexedID: id) { return (workspace, local) }
        if remotes == nil { remotes = listRemotes() }
        for store in remotes ?? [] {
            if read.insert(ObjectIdentifier(store)).inserted { _ = store.workspaces }
            if let workspace = store.workspace(indexedID: id) { return (workspace, store) }
        }
        return nil
    }
}
