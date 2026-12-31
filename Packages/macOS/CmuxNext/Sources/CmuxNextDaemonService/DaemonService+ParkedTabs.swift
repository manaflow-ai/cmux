public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Starts any kept tab that still needs its workspace's first show. Legacy parked
    /// tabs normally restart in the background at connect; a foreground show remains
    /// the retry path for a refused background restart. Protected folders always wait
    /// here (LAUNCH-NO-TCC-PROMPTS). Each tab restarts once (`restart-tab`); a failed
    /// one stays dead with its Restart button (one the daemon refused: `parkedWakesRefused`,
    /// until the next show asks again).
    public func wakeParkedTabs(in workspace: WorkspaceModel) {
        guard supports(DaemonCapability.tabRestartKeptLayout.rawValue), let connection else { return }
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
        if !parkedWakesRefused.isDisjoint(with: surfaces) { parkedWakesRefused.subtract(surfaces) }
        let logger = logger
        Task { [weak self] in
            for surface in surfaces {
                do {
                    _ = try await connection.request(RestartTabRequest(surface: surface))
                } catch {
                    logger.error("parked tab did not start: \(String(describing: error), privacy: .public)")
                    // The daemon said no: the tab stays dead. `tab-not-dead` is a start another need made first (its view's attach).
                    if let refusal = error as? DaemonError, case .command(_, _, let code, _, _) = refusal, code != "tab-not-dead" { self?.parkedWakesRefused.insert(surface) }
                }
                self?.wakingParkedTabs.remove(surface)
            }
        }
    }
}
