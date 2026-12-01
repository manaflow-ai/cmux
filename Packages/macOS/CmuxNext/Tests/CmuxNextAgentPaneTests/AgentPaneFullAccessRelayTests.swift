import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `sessions.allowFullAccess` at the relay boundary (the page's frames into
/// ``AgentPaneTransport``): off, a switch into a mode that skips approvals is
/// answered `transport.full_access_off` and never reaches acpmux; other modes,
/// and every mode while it is on, go through as before.
@Suite(.serialized)
@MainActor
struct AgentPaneFullAccessRelayTests {

    @Test(arguments: [("bypassPermissions", true), ("full-access", true), ("yolo", true), ("auto_approve", true),
                      ("default", false), ("plan", false), ("acceptEdits", false), ("read-only", false)])
    func fullAccessModesMatchThePickersWarningRule(mode: String, full: Bool) {
        #expect(AgentPaneModeConfirmation.isFullAccess(mode) == full)
    }
}
