import CmuxNextCompat
public import CmuxNextDaemon

extension WorkspaceAutoNamer {
    private nonisolated struct Membership: Equatable, Sendable {
        let generation: DaemonGeneration
        let revision: UInt64
    }

    /// Follows machine topology separately from membership so a change on one
    /// machine does not read other stores. A reorder keeps the same membership.
    public static func follow(
        names: WorkspaceAutoNameReader,
        sources: @escaping @MainActor @Sendable () -> [Source],
        selection: @escaping @MainActor (WorkspaceModel, PaneModel) -> String?,
        rename: @escaping @MainActor (DaemonStore, Target, String, @escaping @MainActor @Sendable () -> Bool,
                                      @escaping @MainActor @Sendable () -> Void) -> Bool
    ) async {
        var watches: [ObjectIdentifier: Task<Void, Never>] = [:]
        defer { for watch in watches.values { watch.cancel() } }
        for await sources in ObservationStream(sources) {
            let listed = Set(sources.map { ObjectIdentifier($0.store) })
            for id in watches.keys where !listed.contains(id) {
                watches.removeValue(forKey: id)?.cancel()
            }
            for source in sources {
                let id = ObjectIdentifier(source.store)
                guard watches[id] == nil else { continue }
                watches[id] = Task { // task-owner: cancelled when this store leaves sources or the follower ends
                    let store = source.store
                    let workspaces: @MainActor () -> [Shown] = {
                        guard let generation = nameSourceGeneration(in: store) else { return [] }
                        return store.workspaces.compactMap { workspace in
                            guard !workspace.isProvisional else { return nil }
                            return Shown(machineID: source.machineID, workspace: workspace, supportsNameSource: true,
                                         daemonGeneration: generation)
                        }
                    }
                    let namer = WorkspaceAutoNamer(names: names, workspaces: workspaces,
                                                   selection: selection, rename: { target, name, maySend, onFailure in
                        let workspace = target.workspace
                        guard let key = workspace.key, let generation = target.daemonGeneration else { return false }
                        return rename(store, target, name, {
                            // A queued command can run before the membership observation catches up.
                            nameSourceGeneration(in: store) == generation && store.holds(workspace)
                                && !workspace.isProvisional && workspace.key == key && maySend()
                        }, onFailure)
                    })
                    await namer.run(updates: ObservationStream {
                        nameSourceGeneration(in: store).map { Membership(generation: $0, revision: store.workspaceSetRevision) }
                    }) { _ in workspaces() }
                }
            }
        }
    }

    /// A handshake can arrive while the previous daemon's tree is still in the store.
    static func nameSourceGeneration(in store: DaemonStore) -> DaemonGeneration? {
        guard let identity = store.identity, identity.supports(DaemonCapability.workspaceNameSource.rawValue),
              store.isLoaded, store.generation == identity.generation else { return nil }
        return identity.generation
    }

}
