import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextSettings
import Testing

@MainActor
struct CloudWorkspacePinRowTests {
    @Test func emitsPinStateAndSidebarFields() {
        let workspace = WorkspaceModel(WorkspaceSnapshot(id: 1, key: nil, name: "Build", screens: []))
        workspace.pinned = true
        let row = workspace.cloudMachineWorkspaceRow(groupID: nil, groupName: nil, sidebarPosition: 2)
        #expect(row["pinned"] == .bool(true))
        #expect(row["group_id"] == .null)
        #expect(row["sidebar_position"] == .number(2))
        workspace.pinned = false
        let grouped = workspace.cloudMachineWorkspaceRow(groupID: "grp_work", groupName: "Work", sidebarPosition: nil)
        #expect(grouped["pinned"] == .bool(false))
        #expect(grouped["group_name"] == .string("Work"))
        #expect(grouped["sidebar_position"] == .null)
    }
}
