import CmuxNextControl
import CmuxNextDaemon

extension AppControl {
    /// `after: "sync"` (plans/cmux-next/state-ownership.md 4.3): one round
    /// trip to the local daemon, then the event sequence routed before its
    /// reply. The daemon replies to a mutation only after committing it and
    /// emits its events before later replies on this connection, so the
    /// snapshot that reflects this sequence includes every write another
    /// client (the CLI talking to the daemon) finished before the request.
    func registerSyncBarrier(_ router: ControlRouter, daemon: DaemonService) {
        let offline = MiscHandlerStrings.daemonOffline
        router.registerSyncBarrier { [weak daemon] in
            // Read the connection through its nonisolated slot. Sparkle's installer can
            // temporarily occupy the app actor while the daemon stays healthy. Waiting for
            // that actor here made every mutation using `after: "sync"` appear unavailable.
            guard let connection = daemon?.connectionSlot.value,
                  let sequence = try await connection.syncBarrierSequence() // DaemonConnection+SyncBarrier
            else { throw ControlError(code: "unavailable", message: offline) }
            return sequence
        }
    }
}
