package import CmuxNextDaemon
package import CmuxNextSettings

package extension WorkspaceModel {
    /// This workspace in its Cloud machine's row of `cloud.machines`: its durable id (`workspace_id`
    /// in `cloud new-workspace`'s answer), its name and its `ws_…` id on registry daemons;
    /// `cmux workspace list` and MCP `workspace_list` list them.
    func cloudMachineWorkspaceRow(groupID: String?, groupName: String?, sidebarPosition: Int?) -> CmuxNextSettings.JSONValue {
        .object(["id": .string(id), "name": .string(displayName),
                 "resource_id": resourceID.map { .string($0.rawValue) } ?? .null,
                 "pinned": .bool(pinned), "group_id": groupID.map { .string($0) } ?? .null,
                 "group_name": groupName.map { .string($0) } ?? .null,
                 "sidebar_position": sidebarPosition.map { .number(Double($0)) } ?? .null])
    }
}

package extension DaemonStore {
    var cloudMachineWorkspaceRows: [CmuxNextSettings.JSONValue] {
        let placements: [String: PersonalWorkspace] = registryID.map { personal.workspaces(session: $0) } ?? [:]
        let names = Dictionary((personal.groups + groups).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return workspaces.map { workspace in
            let place = placements[workspace.id]
            let group = workspace.pinned ? nil : (place?.group ?? workspace.group)
            return workspace.cloudMachineWorkspaceRow(groupID: group?.rawValue, groupName: group.flatMap { names[$0] }, sidebarPosition: place?.index)
        }
    }
}
