import CmuxNextCloud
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

    /// A classic `surface.list` surface as a movable item, nil for one that does not move: cmux-cloud-start-core
    /// `moves::session_transfer::classic_item` (op `cloud_move_transfer_classic_items`). Classic keeps the agent's
    /// session id inside its resume command; only an SSH command is replayed (another launch command may be one-shot).
    private static func classicItem(_ value: TransferJSONValue, workspace: String, fallbackCWD: String?) -> SessionTransferItem? {
        struct Request: Encodable { var surfaces: [TransferJSONValue], workspace: String, fallbackCwd: String? }
        struct Item: Decodable {
            var sourceSurface, workspace, kind, title: String
            var cwd, sshTarget, agentHarness, agentSessionID: String?
        }
        struct Reply: Decodable { var items: [Item] }
        let request = Request(surfaces: [value], workspace: workspace, fallbackCwd: fallbackCWD)
        guard let item = CloudMoveCore().call("transfer_classic_items", request, as: Reply.self)?.items.first else { return nil }
        return SessionTransferItem(sourceSurface: item.sourceSurface, workspace: item.workspace,
                                   kind: item.kind == "agent" ? .agent : .terminal, title: item.title, cwd: item.cwd,
                                   sshTarget: item.sshTarget, command: nil, agentHarness: item.agentHarness, agentSessionID: item.agentSessionID)
    }
}
