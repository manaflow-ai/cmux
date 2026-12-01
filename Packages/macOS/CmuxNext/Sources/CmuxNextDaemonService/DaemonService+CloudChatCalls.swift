public import CmuxNextAgentPane
public import CmuxNextDaemon
import Foundation

extension DaemonService {
    /// Runs the calls a Cloud chat's agent may make on this Mac (``CloudCallerPolicy``, cmux#66086) on the workspace
    /// and tab that show that chat here: tab `id` as this daemon's store lists it at each call. The policy already
    /// refused everything else; nothing here takes an id, a folder or a command from the call.
    public func cloudChatCalls(tab id: String) -> RemoteAcpmuxWire.HostCall {
        { [weak self] action in
            guard let self else { throw Self.noPlace }
            return try await self.runCloudChatCall(action, tab: id)
        }
    }

    nonisolated static var noPlace: AgentSessionRemoteError {
        AgentSessionRemoteError(code: "cloud_policy.no_place", message: "this chat's tab is not open in cmux now")
    }

    func runCloudChatCall(_ action: CloudCallerPolicy.Action, tab id: String) async throws -> [String: String] {
        guard let tab = store.tab(idOrResource: id), let pane = store.pane(holding: tab),
              let workspace = store.workspace(containing: pane.handle) else { throw Self.noPlace }
        guard let connection else {
            throw AgentSessionRemoteError(code: "cloud_policy.unavailable", message: "cmux is not connected to the workspace that shows this chat")
        }
        var place = ["workspace": workspace.resourceID?.rawValue ?? workspace.id, "workspace_name": workspace.displayName,
                     "tab": tab.resourceID?.rawValue ?? tab.id]
        if let name = tab.name { place["tab_name"] = name }
        let store = store
        let resource = { () throws -> ResourceID in
            guard let key = workspace.key, let resource = store.stateResourceID(workspace: key) else {
                throw AgentSessionRemoteError(code: "cloud_policy.unavailable", message: "this workspace's daemon does not keep workspace status")
            }
            return resource
        }
        do {
            switch action {
            case .readPlace:
                break
            case .renameWorkspace(let name):
                guard let key = workspace.key else {
                    throw AgentSessionRemoteError(code: "cloud_policy.unavailable", message: "this workspace cannot be renamed now")
                }
                _ = try await connection.renameWorkspace(key, to: name)
                place["workspace_name"] = name
            case .renameTab(let name):
                try await connection.renameTab(tab.surface, to: name)
                place["tab_name"] = name
            case .notify(let title, let body):
                _ = try await connection.notify(title: title, body: body, surface: tab.surface, source: "cli")
            case .setStatus(let key, let text, let icon, let color):
                try await connection.state.setWorkspaceStatus(try resource(), key: key, text: text, icon: icon, color: color)
            case .clearStatus(let key):
                try await connection.state.clearWorkspaceStatus(try resource(), key: key)
            case .setProgress(let value, let label):
                try await connection.state.setWorkspaceProgress(try resource(), value: value, label: label)
            case .clearProgress:
                try await connection.state.clearWorkspaceProgress(try resource())
            case .log(let text, let level):
                try await connection.state.appendWorkspaceLog(try resource(), text: text, level: level)
            }
        } catch let error as AgentSessionRemoteError {
            throw error
        } catch {
            throw AgentSessionRemoteError(code: "cloud_policy.failed", message: String(describing: error))
        }
        return place
    }
}
