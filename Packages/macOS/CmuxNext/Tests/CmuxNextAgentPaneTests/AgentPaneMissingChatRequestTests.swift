import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Lawrence, 2026-10-21: "This chat isn't available" showed too often to tell why. The page
/// reports each view (`chat.missing {session, reason}`) and the host logs it, so the views can be
/// counted by chat and reason.
@MainActor
struct AgentPaneMissingChatRequestTests {

    @Test func refusesAReportWithoutASession() {
        #expect(AgentPaneRequest(body: ["method": "chat.missing", "params": ["reason": "notListedAtOpen"]])
            == .unsupported("chat.missing"))
    }
}
