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

    /// Move to… lists none of the first Cloud's machines while v1 is off: this Mac and SSH machines stay.
    @Test func moveToOffersNoV1MachineWhileV1IsOff() {
        let targets = [
            AgentPaneMoveTarget(id: "m1", label: "machine one", status: "running", kind: "cloud"),
            AgentPaneMoveTarget(id: AgentPaneMoveTarget.localID, label: "", kind: "local"),
            AgentPaneMoveTarget(id: "ssh:box", label: "box", kind: "ssh"),
        ]
        #expect(AgentPaneMoveTarget.withoutV1Machines(targets, off: true).map(\.id) == [AgentPaneMoveTarget.localID, "ssh:box"])
        #expect(AgentPaneMoveTarget.withoutV1Machines(targets, off: false) == targets)
        #expect(AgentPaneMoveTarget.withoutV1Machines(targets) == targets)
    }

    /// The tests of the kept start run it: the guard is off in a test process.
    @Test func theGuardIsOffInATestProcess() {
        #expect(!AgentPaneHandOff.cloudV1Off)
        #expect(AgentPaneHandOff.v1Refusal() == nil)
        #expect(AgentPaneHandOff.v1Refusal(off: false) == nil)
    }
}
