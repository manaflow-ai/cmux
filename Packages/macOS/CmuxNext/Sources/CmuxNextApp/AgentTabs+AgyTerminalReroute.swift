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
        guard let (initialTab, initialPane) = services.locateTab(key.key, onMachine: key.machine),
              let initialController = services.paneController(for: initialPane),
              initialController.daemon.isLocal,
              initialController.daemon.connection != nil else { return false }
        let initialDaemon = initialController.daemon
        let sessionCwd = services.agentTabs.session(of: initialTab.id, machine: key.machine).flatMap {
            services.agentTabs.existingView(initialTab.id, machine: key.machine)?.model.transport.sessions.folder(of: $0)
        }
        let cwd = validatedDirectory(request.cwd)
            ?? validatedDirectory(sessionCwd)
            ?? validatedDirectory(initialTab.cwd)
            ?? NewTerminalStart.folder(of: initialTab, services: services)
        let prepared: AgyTerminalRerouteBuilder.PreparedCommand
        do {
            // task-owner: awaited directly before returning; stages attached files off the main actor
            prepared = try await Task.detached(priority: .userInitiated) {
                try AgyTerminalRerouteBuilder.prepare(request, cwd: cwd)
            }.value
        } catch {
            initialDaemon.logger.error("agy terminal reroute failed to prepare prompt: \(String(describing: error), privacy: .public)")
            return false
        }
        // Re-locate after staging I/O so a closed tab/pane or dropped daemon connection never acts on stale handles.
        guard let (tab, pane) = services.locateTab(key.key, onMachine: key.machine),
              let controller = services.paneController(for: pane),
              controller.daemon.isLocal,
              controller.daemon.connection != nil else { return false }
        let daemon = controller.daemon
        let line = prepared.shellCommand + "\r"
        let placed: (@MainActor (SurfaceID) -> Void)? = NewTabSlot.placing(after: tab, services: services, then: nil)
        let work = services.registry.capturingWork {
            controller.newTerminalTab(cwd: cwd, typing: line, placementOwner: placed != nil, then: placed)
        }
        guard !work.isEmpty else { return false }
        for task in work {
            if await task.value != nil { return false }
        }
        let surface = tab.surface
        let title = AgentPaneAgyTerminalRerouteRequest.unusedTabTitle
        _ = await daemon.intend("rename-surface", .renameTab(surface: surface, name: title)) { connection in
            try await connection.renameTab(surface, to: title)
        }
        return true
    }

    private static func validatedDirectory(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, !raw.contains("\0") else { return nil }
        let expanded = raw == "~" || raw.hasPrefix("~/") ? NSHomeDirectory() + raw.dropFirst() : raw
        guard expanded.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        return WorkingURL.isDirectory(standardized) ? standardized : nil
    }
}
