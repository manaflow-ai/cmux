import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextTabs
import Foundation

/// Reroutes a GUI agent chat prompt into a new `agy` terminal tab in the same workspace and
/// renames the old GUI chat tab to `UNUSED, moved to agy terminal` (Lawrence, 2026-12-08).
@MainActor
enum AgyTerminalRerouteCoordinator {
    static func reroute(
        _ request: AgentPaneAgyTerminalRerouteRequest,
        from key: AgentTabKey,
        services: AppServices
    ) async -> Bool {
        guard services.settings?.snapshot.agentPaneComposer.reroutePromptsToAgyTerminal == true else { return false }
        guard let (tab, pane) = services.locateTab(key.key, onMachine: key.machine),
              let controller = services.paneController(for: pane) else { return false }
        let daemon = controller.daemon
        let sessionCwd = services.agentTabs.session(of: tab.id).flatMap {
            services.agentTabs.existingView(tab.id)?.model.transport.sessions.folder(of: $0)
        }
        let cwd = request.cwd ?? sessionCwd ?? tab.cwd ?? NewTerminalStart.folder(of: tab, services: services)
        let prepared: AgyTerminalRerouteBuilder.PreparedCommand
        do {
            // task-owner: awaited directly before returning; stages attached files off the main actor
            prepared = try await Task.detached(priority: .userInitiated) {
                try AgyTerminalRerouteBuilder.prepare(request, cwd: cwd)
            }.value
        } catch {
            daemon.logger.error("agy terminal reroute failed to prepare prompt: \(String(describing: error), privacy: .public)")
            return false
        }
        let line = prepared.shellCommand + "\r"
        let placed: (@MainActor (SurfaceID) -> Void)? = NewTabSlot.placing(after: tab, services: services, then: nil)
        controller.newTerminalTab(cwd: cwd, typing: line, then: placed)
        let surface = tab.surface
        let title = AgentPaneAgyTerminalRerouteRequest.unusedTabTitle
        _ = await daemon.intend("rename-surface", .renameTab(surface: surface, name: title)) { connection in
            try await connection.renameTab(surface, to: title)
        }
        return true
    }
}
