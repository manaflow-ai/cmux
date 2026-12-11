public import CmuxNextDaemon
import CmuxNextCompat
import Foundation

// The create path of a new workspace (Cmd-N): what the app asks the daemon service around it.
extension DaemonService {
    /// Whether the next Cmd-N's workspace may be reserved now (`DaemonStore.reserveWorkspace`): connected, loaded, and
    /// not paused by the chat renderer recycle (memory pressure is the app's check: `MemoryPressureEvents.allowsWarming`).
    public var reservesWorkspace: Bool { connection != nil && store.isLoaded && !store.reservationPaused }

    /// Waits until this daemon's store applied every event before now (a create's reply,
    /// ``DaemonStore/appliedThrough(_:since:)``), across reconnects: when the connection changes during the wait, it waits for the next connection
    /// and its events (that connection's first snapshot holds every workspace the host still has), never giving up on a
    /// cut; a try the store could not finish (a resync past its budget) runs again on the store's next applied event or
    /// resync. True once the store caught up; false once `present()` turns false (the machine left the app: removed,
    /// signed out). Event driven (the store's connection, applied sequence and resync state), no clock.
    public func caughtUp(while present: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let store = store
        // main-hop-allow: an ObservationStream read of the store's connection, applied sequence and resync need per change:
        // a try per change once connected, which also ends a catch-up that a reconnect cut short (the next connection tries again).
        for await facts in ObservationStream({ (present(), store.isConnected ? store.connectionEpoch : nil, store.appliedSequence, store.needsResync) }) {
            guard facts.0 else { return false }
            guard let epoch = facts.1 else { continue }
            if await store.appliedThrough(await connection?.eventSequence(), since: epoch) { return true }
        }
        return false
    }

    /// The check that this daemon's store has applied every event before now (a create's reply): a write barrier
    /// taken without waiting for it.
    public func settledCheck() async -> @MainActor () -> Bool {
        guard let barrier = await connection?.eventSequence() else { return { false } }
        let store = store
        return { store.appliedSequence >= barrier }
    }
}
