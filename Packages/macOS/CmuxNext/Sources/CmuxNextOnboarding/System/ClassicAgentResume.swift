public import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextHistory
import Foundation
import os

@MainActor
public struct ClassicAgentResume {
    public init() {}
    /// Resume only known local agents, in the shells created for their saved tabs.
    public static func restore(_ tabs: [ClassicSessionTab], to surfaces: [SurfaceID],
                               on daemon: DaemonService, connection: DaemonConnection) async {
        // Do not type into a potentially different tab if the layout changed while it was built.
        guard daemon.isLocal, tabs.count == surfaces.count, daemon.supports("send-expect-foreground-v1") else { return }
        for (tab, surface) in zip(tabs, surfaces) {
            guard tab.url == nil, let agent = tab.agent,
                  agent.harness == "claude" || agent.harness == "codex",
                  UUID(uuidString: agent.sessionID) != nil,
                  let command = AgentResume.command(provider: agent.harness, sessionID: agent.sessionID) else { continue }
            let process = await connection.readProcessInfo(surface, timeout: .seconds(1))
            guard TerminalProcessInfoRequest.atShell(process), let shell = process?.foregroundExecutable else { continue }
            do {
                // Never run commands from the snapshot. The daemon refuses to write if a different program is in front.
                try await connection.send(surface, text: command + "\r", expectForeground: shell)
            } catch {
                daemon.logger.error("classic agent session did not resume in its terminal: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
