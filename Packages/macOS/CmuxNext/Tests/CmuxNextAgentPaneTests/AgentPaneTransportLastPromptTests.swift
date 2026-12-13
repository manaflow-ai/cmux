import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A chat tab reports no agent status, so a file's "Add to chat" finds the chat a person messaged last by
/// the time its page last sent a prompt (`ChatQuoteDelivery.lastPromptedChat`).
struct AgentPaneTransportLastPromptTests {
    /// Red at base: no chat tab had a last prompt, so a comment with no opener never found the chat a person
    /// messaged last and went to Chief.
    @MainActor @Test func aSentPromptIsRecorded() {
        let transport = AgentPaneTransport()
        #expect(transport.lastPromptSentMs == nil)
        let before = UInt64((Date().timeIntervalSince1970 * 1000).rounded(.down))
        transport.noteSent(AgentPaneTransport.Facts(method: "session/prompt", pageID: "1"), relayID: nil)
        #expect((transport.lastPromptSentMs ?? 0) >= before)
    }

    @MainActor @Test func otherFramesRecordNothing() {
        let transport = AgentPaneTransport()
        transport.noteSent(AgentPaneTransport.Facts(method: "session/cancel", pageID: "1"), relayID: nil)
        #expect(transport.lastPromptSentMs == nil)
    }
}
