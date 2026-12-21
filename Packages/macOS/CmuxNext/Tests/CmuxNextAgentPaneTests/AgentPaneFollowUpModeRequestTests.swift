import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `pane.setFollowUpMode {mode}` (Return mid-turn Steer or Queue choice): the host writes
/// `agentPane.followUpMode` and ignores anything but the two modes.
struct AgentPaneFollowUpModeRequestTests {
    @Test(arguments: ["steer", "queue"])
    func eachModeWritesTheKey(_ mode: String) {
        let request = AgentPaneRequest(body: ["method": "pane.setFollowUpMode", "params": ["mode": mode]])
        #expect(request == .displaySetting(path: ["agentPane", "followUpMode"], value: .string(mode)))
    }

    @Test func anythingElseIsRefused() {
        for params: [String: Any] in [["mode": "later"], ["mode": "Steer"], ["mode": "Queue"], ["mode": true], ["mode": NSNull()], [:]] {
            let request = AgentPaneRequest(body: ["method": "pane.setFollowUpMode", "params": params])
            #expect(request == .unsupported("pane.setFollowUpMode"))
        }
    }

    @Test func thePageCanCallIt() {
        #expect(AgentPageOps.methods["pane.setFollowUpMode"] == "pane.setFollowUpMode")
    }
}
