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

extension RoomMembership {
    /// Of `ids`, the ones room `profile` shows; an id no store lists yet shows. One ``WorkspaceLookup`` for the pass.
    @MainActor public func visible(_ ids: [String], in profile: ProfileID, local: DaemonStore,
                                   remotes: @escaping () -> [DaemonStore]) -> [String] {
        var lookup = WorkspaceLookup(local, remotes: remotes)
        return ids.filter { id in
            guard let (workspace, store) = lookup.find(id), let session = store.registryID else { return true }
            return contains(Workspace(workspace, session: session), in: profile)
        }
    }

    /// The spaces a window has (Lawrence 2026-12-03: "each window should have its own space"): `current`, the one it
    /// shows, and each room in `order` one of its own workspaces `ids` is in; a Home is in every space's view, so it
    /// adds none. One ``WorkspaceLookup`` for the pass and one follower set per session, and the walk ends once every
    /// room in `order` is found (field hang 68046daecf: a sidebar pass must not look each workspace up on its own).
    @MainActor public func spaces(of ids: [String], current: ProfileID, order: [ProfileID], local: DaemonStore,
                                  remotes: @escaping () -> [DaemonStore]) -> [ProfileID] {
        var missing = Set(order).subtracting([current]), lookup = WorkspaceLookup(local, remotes: remotes)
        var followed: [String: Set<ProfileID>] = [:]
        for id in ids where !missing.isEmpty {
            guard let (model, store) = lookup.find(id), let session = store.registryID else { continue }
            // A Home is read only for a room not found yet: `isAnyHome` walks the workspace's panes.
            if let pin = pinned(Workspace(model, session: session)) {
                if missing.contains(pin), !model.isAnyHome { missing.remove(pin) }
                continue
            }
            let rooms: Set<ProfileID>
            if let known = followed[session] { rooms = known } else {
                let following = Set(follows.filter { $0.value.contains(session) }.keys)
                rooms = following.isEmpty ? [.defaultProfile] : following
                followed[session] = rooms
            }
            if !rooms.isDisjoint(with: missing), !model.isAnyHome { missing.subtract(rooms) }
        }
        return order.filter { !missing.contains($0) }
    }

    /// The workspaces of `store` that room `profile` shows, each qualified by `store` itself: never looked up again by id
    /// (field hangs 68046daecf, 8037fb8209). A store with no registry id yet shows all of them.
    @MainActor public func listed(_ store: DaemonStore, in profile: ProfileID) -> [WorkspaceModel] {
        guard let session = store.registryID else { return store.workspaces }
        return store.workspaces.filter { contains(Workspace($0, session: session), in: profile) }
    }
}
