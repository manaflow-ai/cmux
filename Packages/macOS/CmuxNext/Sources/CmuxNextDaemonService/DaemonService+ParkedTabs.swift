public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Starts the shells of `workspace`'s parked tabs (`park-tabs`,
    /// `relaunch.onShow`): a window calls it when it shows the workspace, so a
    /// terminal the classic migration brought over in the background starts on
    /// its first show. Each tab restarts once (`restart-tab`); a failed one
    /// stays dead with its Restart button. A kept tab in a protected folder waits here too
    /// (``TabRelaunch/startsOnShow(home:)``, LAUNCH-NO-TCC-PROMPTS).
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
            .filter { $0.kind == .pty && $0.dead && $0.relaunch?.startsOnShow() == true && !wakingParkedTabs.contains($0.surface) }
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
