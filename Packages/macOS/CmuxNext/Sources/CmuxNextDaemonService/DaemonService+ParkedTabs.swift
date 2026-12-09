public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Starts the shells of `workspace`'s parked tabs (`park-tabs`,
    /// `relaunch.onShow`): a window calls it when it shows the workspace, so a
    /// terminal the classic migration brought over in the background starts on
    /// its first show. Each tab restarts once (`restart-tab`); a failed one
    /// stays dead with its Restart button (one the daemon refused: `parkedWakesRefused`, until the next show asks again). A kept tab in a protected folder waits here too
    /// (``TabRelaunch/startsOnShow(home:)``, LAUNCH-NO-TCC-PROMPTS).
    public func wakeParkedTabs(in workspace: WorkspaceModel) {
        guard supports(DaemonCapability.tabRestartKeptLayout.rawValue), let connection else { return }
        let surfaces = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
            .filter { $0.kind == .pty && $0.dead && $0.relaunch?.startsOnShow() == true && !wakingParkedTabs.contains($0.surface) }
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
