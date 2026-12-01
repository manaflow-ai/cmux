import CmuxNextAgentPane
import Foundation
import Testing

struct AgentPaneExternalAccessTests {
    @Test func decodesOnlyKnownSettingsKinds() {
        #expect(AgentPaneRequest(body: ["method": "externalAccess.openSettings", "params": ["kind": "files_and_folders"]]) == .externalAccessOpenSettings(.filesAndFolders))
        #expect(AgentPaneRequest(body: ["method": "externalAccess.openSettings", "params": ["kind": "full_disk_access"]]) == .externalAccessOpenSettings(.fullDiskAccess))
        #expect(AgentPaneRequest(body: ["method": "externalAccess.openSettings", "params": ["kind": "screen_recording"]]).description == "unsupported")
        #expect(AgentPaneRequest(body: ["method": "externalAccess.openSettings", "params": ["kind": "files_and_folders", "extra": true]]).description == "unsupported")
    }

}
