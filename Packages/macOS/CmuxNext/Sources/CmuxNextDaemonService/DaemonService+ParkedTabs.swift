public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Starts any kept tab that still needs its workspace's first show. Legacy parked
    /// tabs normally restart in the background at connect; a foreground show remains
    /// the retry path for a refused background restart. Protected folders always wait
    /// here (LAUNCH-NO-TCC-PROMPTS). Each tab restarts once (`restart-tab`); a failed
    /// one stays dead with its Restart button.
    ///
    /// Only a tree of the current connection counts (``DaemonStore/liveTreeEpoch``). Until a reconnect's first tree
    /// lands, the store still shows the last connection's: after a renewed session (`session-renewed`: the host
    /// daemon restarted or updated) its dead tabs are the lost terminals the daemon itself respawns or parks
    /// (`terminal_respawn/lazy.rs`), and the new daemon may number its surfaces anew, so a `restart-tab` from that
    /// tree would start a shell the daemon starts already, or another tab's. The first live tree flips
    /// `isLoaded` (a first connect) or lists the tabs as they are (respawning ones not dead), and the next show
    /// starts the ones still parked.
    public func wakeParkedTabs(in workspace: WorkspaceModel) {
        guard supports(DaemonCapability.tabRestartKeptLayout.rawValue), let connection,
              store.liveTreeEpoch == store.connectionEpoch else { return }
        let surfaces = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
            .filter {
                guard $0.kind == .pty, $0.dead, let relaunch = $0.relaunch,
                      relaunch.startsOnShow(), !wakingParkedTabs.contains($0.surface) else { return false }
                // A parked tab already being restored (or restored successfully) must not
                // receive a duplicate request. Failed background restores are retried on show.
                return relaunch.waitsForWorkspaceShow() || !restartsKeptTab($0)
            }
            .map(\.surface)
        guard !surfaces.isEmpty else { return }
        wakingParkedTabs.formUnion(surfaces)
        let logger = logger
        Task { [weak self] in
            for surface in surfaces {
                do {
                    _ = try await connection.request(RestartTabRequest(surface: surface))
                } catch {
                    logger.error("parked tab did not start: \(String(describing: error), privacy: .public)")
                }
                self?.wakingParkedTabs.remove(surface)
            }
        }
    }
}
