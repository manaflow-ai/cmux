import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextSettings
import Foundation

extension CloudAppLinks {
    /// Runs Cloud app ops on `local`'s current connection (``CloudAppOpRunner``).
    static func ops(local: DaemonService) -> CloudAppOp { CloudAppOpRunner { await local.connection }.op }
}

/// Signed-in Cloud chat `chat` showing `session`: its workspace (the platform's workspace id) and the
/// Cloud machine it runs on, or nil.
@MainActor
private func cloudChatPlace(chat: String, session expected: String, services: AppServices)
    -> (workspace: String, workspaceName: String, machine: String, harness: String?)? {
    guard services.cloud.auth.isSignedIn,
          let (tab, pane) = services.locateTab(chat),
          let record = tab.agentSession, record.session == expected else { return nil }
    let daemon = services.machines.daemon(forTab: tab)
    guard let cloud = services.machines.session(daemon.machineID),
          let workspace = services.machines.allWorkspaces.first(where: { workspace, owner in
              owner === daemon && workspace.screens.flatMap(\.panes).contains { $0 === pane }
          })?.0 else { return nil }
    return (workspace.id, workspace.displayName, cloud.machineID, record.harness)
}

extension AppServices {
    /// A Cloud chat's turn checkpoints with this app's setting, chats and Cloud token (the token is
    /// in the app's Keychain, so the app hands it in; the sequence is cmux-cloud-api's).
    var cloudTurnRewindHost: AgentPaneCloudTurnRewindHost {
        AgentPaneCloudTurnRewindHost(
            isOn: { [weak self] in
                self.map { $0.cloud.auth.isSignedIn && CloudNewWorkspaceSetting().turnCheckpoints(in: $0.settings?.snapshot.root ?? .object([:])) } ?? false
            },
            place: { [weak self] chat, session in self.flatMap { cloudChatPlace(chat: chat, session: session, services: $0) }.map { ($0.workspace, $0.machine) } },
            connection: { [weak self] in self?.machines.local.connection },
            credential: { [weak self] in
                guard let cloud = self?.cloud, let access = await cloud.auth.machineRoutesToken(identity: cloud.installIdentity) else { throw CancellationError() } // a cmux access token: the platform refuses the session token (401)
                return .init(api: cloud.auth.configuration.workspaceAPIBaseURL().absoluteString, accessToken: access, team: await cloud.installIdentity.installTeam())
            })
    }
}
