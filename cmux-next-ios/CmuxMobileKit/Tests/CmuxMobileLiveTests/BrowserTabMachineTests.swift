import Foundation
import Testing
@testable import CmuxMobileLive

/// RFD 0089: a Mac browser tab that shows one of the owner's Cloud machines lists
/// `browser_machine` (`frontend-browser-machine-v1`), and the phone keeps it on the tab,
/// so its `localhost` pages forward through that machine, not the Mac.
@Suite struct BrowserTabMachineTests {
    static let reply = Data("""
    {"ok":true,"data":{"workspace_revision":3,"workspaces":[
      {"id":1,"key":"ws-1","name":"web","kind":"normal","screens":[
        {"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[
          {"surface":21,"kind":"browser","title":"dev","url":"http://localhost:3000/","browser_machine":"vm_abc-123"},
          {"surface":22,"kind":"browser","title":"mac","url":"http://localhost:3000/"},
          {"surface":23,"kind":"browser","title":"blank","url":"http://localhost:3000/","browser_machine":""}
        ]}]}
      ]}
    ]}}
    """.utf8)

    @Test func aCloudMachineTabKeepsItsMachineAndAMacTabHasNone() throws {
        let tabs = try DaemonTree(reply: Self.reply, macID: "mac").workspaces.flatMap(\.tabs)
        #expect(tabs.map(\.machine) == ["vm_abc-123", nil, nil])
    }
}
