import CmuxNextDaemon
import CmuxNextWakeups

/// A workspace a failed or cut-off import left half made on `daemon`. The person may already work in it.
@MainActor
public struct HalfMadeWorkspace {
    private let id: String
    private let daemon: DaemonService

    public init(_ id: String, on daemon: DaemonService) {
        self.id = id
        self.daemon = daemon
    }

    /// Closes it with its terminals, unless a command or an agent runs in one of them.
    ///
    /// The store may not show yet what was started a moment ago, or while the connection was down, so it first catches
    /// up with the daemon. When it cannot within five seconds the workspace stays open: a spare workspace is better
    /// than a lost command, and the import makes the workspace again beside it.
    public func closeUnlessUsed() async {
        let caughtUp = FirstOutcome<Bool>()
        let daemon = daemon
        let catchUp = Task { caughtUp.resolve((try? await daemon.appliedThroughSyncBarrier()) != nil) }
        let bound = DemandTimer(owner: "HalfMadeWorkspace.catchUp")
        bound.schedule(after: .seconds(5)) { caughtUp.resolve(false) }
        let current = await caughtUp.value()
        bound.cancel()
        catchUp.cancel()
        guard current, daemon.store.session.hasCurrentSnapshot, let connection = daemon.connection,
              let workspace = daemon.store.workspace(id: id), let key = workspace.key, !workspace.runsCommandOrAgent else { return }
        _ = try? await connection.closeWorkspace(key, endTerminals: true)
    }
}
