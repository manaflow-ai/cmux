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
    /// cut. True once the store caught up; false only when this daemon's link has failed for good and no connection
    /// came again. Event driven (the store's connection state), no clock.
    public func caughtUp() async -> Bool {
        let store = store
        // main-hop-allow: an ObservationStream read of the store's connection per change: each connection's epoch once,
        // which also ends a catch-up that a reconnect cut short (the next connection tries again).
        for await epoch in ObservationStream({ store.isConnected ? store.connectionEpoch : nil }) {
            guard let epoch else { continue }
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
