public import CmuxNextDaemon
import Foundation

// The create path of a new workspace (Cmd-N): what the app asks the daemon service around it.
extension DaemonService {
    /// Whether the next Cmd-N's workspace may be reserved now (`DaemonStore.reserveWorkspace`): connected, loaded, and
    /// not paused by the chat renderer recycle (memory pressure is the app's check: `MemoryPressureEvents.allowsWarming`).
    public var reservesWorkspace: Bool { connection != nil && store.isLoaded && !store.reservationPaused }

    /// Waits until this daemon's store applied every event before now (a create's reply) and says whether it did
    /// (``DaemonStore/appliedThrough(_:since:)``): false when the connection changed since `epoch`
    /// (``DaemonStore/connectionEpoch`` read before the create was sent). A create that spans a reconnect can be
    /// made on the host while the store, caught up to the new connection's first sequence, does not list it yet.
    public func settled(since epoch: Int) async -> Bool {
        guard store.connectionEpoch == epoch else { return false }
        return await store.appliedThrough(await connection?.eventSequence(), since: epoch)
    }

    /// The check that this daemon's store has applied every event before now (a create's reply): a write barrier
    /// taken without waiting for it.
    public func settledCheck() async -> @MainActor () -> Bool {
        guard let barrier = await connection?.eventSequence() else { return { false } }
        let store = store
        return { store.appliedSequence >= barrier }
    }
}
