public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Starts any kept tab that still needs its workspace's first show. Legacy parked
    /// tabs normally restart in the background at connect; a foreground show remains
    /// the retry path for a refused background restart. Protected folders always wait
    /// here (LAUNCH-NO-TCC-PROMPTS). Each tab restarts once (`restart-tab`); a failed
    /// one stays dead with its Restart button.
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
