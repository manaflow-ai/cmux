import CmuxNextControl
import CmuxNextDaemon

extension AppControl {
    /// Wait for the subscribed connection's round trip. Writes committed before
    /// the request precede its reply, so their events reach the required snapshot.
    func registerSyncBarrier(_ router: ControlRouter, daemon: DaemonService) {
        let offline = MiscHandlerStrings.daemonOffline
        // Read the same local connection published on attach and cleared on detach. A
        // synchronous updater callback on main must not keep a barrier from reaching it.
        let local = daemon.cloudAPILink
        router.registerSyncBarrier {
            guard let connection = local.connection,
                  let sequence = try await connection.syncBarrierSequence(), local.connection === connection
            else { throw ControlError(code: "unavailable", message: offline) }
            return sequence
        }
    }
}
