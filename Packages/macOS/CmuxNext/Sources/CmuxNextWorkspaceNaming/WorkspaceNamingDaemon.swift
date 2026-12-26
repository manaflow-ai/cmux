public import CmuxNextActions
public import CmuxNextDaemon

/// What automatic workspace naming needs of one machine's daemon connection (the app's `DaemonService`, which
/// conforms as it is): its workspaces, its capabilities and a send that reports failure. It lets the naming
/// package list the shown workspaces and send its own commands, so the App only hands over its daemons.
@MainActor
public protocol WorkspaceNamingDaemon: AnyObject {
    var machineID: String { get }
    var store: DaemonStore { get }
    var identity: DaemonIdentity? { get }
    func supports(_ capability: String) -> Bool
    func send(_ label: String, onFailure: @escaping @MainActor (ActionWorkFailure) -> Void,
              _ body: @escaping @Sendable (isolated DaemonConnection) async throws -> Void)
}

extension WorkspaceAutoNamer {
    /// Variant B's focused-chat naming on every daemon in `daemons` that serves `workspace-name-source-v1`.
    /// `selection` is the tab the window showing a workspace selected in a pane.
    public convenience init(names: WorkspaceAutoNameReader, daemons: @escaping @MainActor () -> [any WorkspaceNamingDaemon],
                            selection: @escaping @MainActor (WorkspaceModel, PaneModel) -> String?) {
        let source = DaemonCapability.workspaceNameSource.rawValue
        self.init(
            names: names,
            workspaces: {
                daemons().flatMap { daemon in
                    let generation = daemon.identity?.generation, supportsNameSource = daemon.supports(source)
                    // The list only: a workspace's name state is read by its own observation.
                    return daemon.store.workspaces.map {
                        Shown(machineID: daemon.machineID, workspace: $0, supportsNameSource: supportsNameSource, daemonGeneration: generation)
                    }
                }
            },
            selection: selection,
            rename: { target, name, maySend, onFailure in
                guard target.supportsNameSource, let key = target.workspace.key,
                      let daemon = daemons().first(where: { $0.machineID == target.machineID }), daemon.supports(source) else { return false }
                daemon.send("auto-rename workspace", onFailure: { _ in onFailure() }) { connection in
                    guard await maySend() else { return }
                    _ = try await connection.renameWorkspace(key, to: name, source: .auto, expectedNameRevision: target.nameRevision)
                }
                return true
            })
    }
}

extension WorkspaceLabelPublisher {
    /// Publishes each row's `label` (the name its sidebar row shows) to every daemon in `daemons` that serves
    /// `workspace-label-v1`.
    public convenience init(daemons: @escaping @MainActor () -> [any WorkspaceNamingDaemon],
                            label: @escaping @MainActor (WorkspaceModel) -> String) {
        let capability = DaemonCapability.workspaceLabel.rawValue
        self.init(
            workspaces: {
                daemons().flatMap { daemon -> [Shown] in
                    guard daemon.supports(capability) else { return [] }
                    let generation = daemon.identity?.generation
                    // The list only: a workspace's name is read by its own observation.
                    return daemon.store.workspaces.map { Shown(machineID: daemon.machineID, workspace: $0, daemonGeneration: generation) }
                }
            },
            label: label,
            send: { shown, publish, onFailure in
                guard let daemon = daemons().first(where: { $0.machineID == shown.machineID }), daemon.supports(capability) else { return false }
                daemon.send("publish workspace label", onFailure: { _ in onFailure() }) { connection in
                    // `set-workspace-label`: in memory on the daemon, no mutation envelope.
                    let request = SetWorkspaceLabelRequest(workspace: .key(publish.key), label: publish.label)
                    _ = try await connection.request(request)
                }
                return true
            })
    }
}
