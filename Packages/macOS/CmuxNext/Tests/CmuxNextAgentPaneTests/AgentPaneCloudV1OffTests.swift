import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Cloud v1 is off (Cloud is cloud-ts, 2026-12-04): a `cloud.startChat` that still reaches the pane starts nothing.
@Suite
@MainActor
struct AgentPaneCloudV1OffTests {
    @Test func aCloudStartChatIsRefusedWhileV1IsOff() {
        let refusal = AgentPaneHandOff.v1Refusal(off: true)
        #expect(refusal?["ok"] as? Bool == false)
        #expect((refusal?["error"] as? [String: Any])?["code"] as? String == "unsupported")
    }

    /// The tests of the kept start run it: the guard is off in a test process.
    @Test func theGuardIsOffInATestProcess() {
        #expect(!AgentPaneHandOff.cloudV1Off)
        #expect(AgentPaneHandOff.v1Refusal() == nil)
        #expect(AgentPaneHandOff.v1Refusal(off: false) == nil)
    }
}
