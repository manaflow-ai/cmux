import CmuxNextControl
import CmuxNextSessionTransfer
import CmuxNextSettings
import Foundation

/// Classic cmux peers: their sessions read from `window.list`, `workspace.list` and `surface.list`.
extension SessionTransferService {
    /// Classic's `workspace.list` covers one window, so walk `window.list`.
    static func discoverClassicItems(path: String) async -> [SessionTransferItem] {
        let windows = (try? await ControlPeerClient.request(path: path, method: "window.list"))?["windows"]?.arrayValue ?? []
        let windowIDs: [String?] = windows.isEmpty ? [nil] : windows.compactMap { $0["id"]?.stringValue }
        var items: [SessionTransferItem] = []
        for windowID in windowIDs {
            let windowParams: [String: TransferJSONValue] = windowID.map { ["window_id": .string($0)] } ?? [:]
            guard let result = try? await ControlPeerClient.request(path: path, method: "workspace.list", params: windowParams),
                  let workspaces = result["workspaces"]?.arrayValue else { continue }
            for workspace in workspaces {
                guard let object = workspace.objectValue,
                      let workspaceID = object["id"]?.stringValue ?? object["ref"]?.stringValue else { continue }
                let fallbackCWD = object["current_directory"]?.stringValue
                var params = windowParams
                params["workspace_id"] = .string(workspaceID)
                guard let result = try? await ControlPeerClient.request(path: path, method: "surface.list", params: params),
                      let surfaces = result["surfaces"]?.arrayValue else { continue }
                for surface in surfaces {
                    guard let item = Self.classicItem(surface, workspace: workspaceID, fallbackCWD: fallbackCWD) else { continue }
                    items.append(item)
                }
            }
        }
        return items
    }

    private static func classicItem(_ value: TransferJSONValue, workspace: String, fallbackCWD: String?) -> SessionTransferItem? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue ?? object["ref"]?.stringValue, !id.isEmpty else { return nil }
        let kind = object["type"]?.stringValue ?? object["kind"]?.stringValue ?? "terminal"
        guard kind == "terminal" || kind == "agent" else { return nil }
        let title = object["title"]?.stringValue ?? ""
        let cwd = object["current_directory"]?.stringValue ?? object["cwd"]?.stringValue ?? fallbackCWD
        return SessionTransferItem(sourceSurface: id, workspace: workspace,
                                   kind: kind == "agent" ? .agent : .terminal, title: title, cwd: cwd,
                                   sshTarget: nil, command: nil,
                                   agentHarness: object["agent_harness"]?.stringValue,
                                   agentSessionID: object["agent_session_id"]?.stringValue)
    }
}
