import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A chat the phone starts itself shows its first message at once, before any session ran it.
/// When the start ends without a session, the message must come back to the composer: before
/// `startWithdrawn`, the store read its shown prompt id as one the Mac ran and kept the draft
/// (fleet run 601dadf46031785ebc0e8871: "Agent stopped", Retry, and an empty composer).
@MainActor
@Suite struct StartWithdrawnTests {
    final class Quiet: AgentSessionSource {
        let summary = AgentSessionSummary(id: "t1", name: "Chat", harness: "claude", agentName: "Claude", cwd: "/p",
                                          workspaceTitle: "w", macName: "Mac")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    @Test func aWithdrawnStartGivesEveryShownMessageBackAndLeavesNoTurn() {
        let store = AgentChatStore(source: Quiet())
        let at = Date()
        store.apply(.batch([
            .userMessage(text: "one", promptId: "p1", turnId: "start-p1", attachments: [], at: at),
            .turnStarted(turnId: "start-p1", at: at),
            .startState(turnId: "start-p1", label: "Starting Claude…"),
        ]))
        store.apply(.queued(text: "two", promptId: "p2", position: 0))
        #expect(store.startLabels["start-p1"] == "Starting Claude…")
        #expect(store.queue.map(\.id) == ["p2"])

        store.apply(.startWithdrawn(turnId: "start-p1", promptIDs: ["p1", "p2"]))
        store.apply(.promptNotSent(text: "one", attachments: [], promptID: "p1", reason: "Not sent: no"))
        store.apply(.promptNotSent(text: "two", attachments: [], promptID: "p2", reason: "Not sent: no"))
        #expect(store.turns.isEmpty)
        #expect(store.queue.isEmpty)
        #expect(store.startLabels.isEmpty)
        #expect(store.returnedDraft?.text == "one\n\ntwo")
        #expect(store.clientError == "Not sent: no")
    }

    /// Without the withdrawal, a not-sent record for a prompt the transcript showed run is a lost
    /// reply, not a draft (the store's existing rule, kept).
    @Test func aShownPromptStillReadsAsRunWithoutTheWithdrawal() {
        let store = AgentChatStore(source: Quiet())
        store.apply(.userMessage(text: "one", promptId: "p1", turnId: "t-1", attachments: [], at: Date()))
        store.apply(.promptNotSent(text: "one", attachments: [], promptID: "p1", reason: "lost"))
        #expect(store.returnedDraft == nil)
    }
}
