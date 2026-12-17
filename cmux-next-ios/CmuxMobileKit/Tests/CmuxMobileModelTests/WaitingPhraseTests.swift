import Testing
@testable import CmuxMobileModel

/// A waiting agent's line on a workspace row comes from the Model catalog (before: a literal,
/// English on every phone).
@Suite struct WaitingPhraseTests {
    private func tab(_ harness: String, _ waitingFor: WorkspaceTab.WaitingFor?) -> WorkspaceTab {
        WorkspaceTab(id: "t", kind: .terminal, title: "t", harness: harness, agentStatus: .waiting, waitingFor: waitingFor)
    }

    @Test func eachWaitReadsFromTheCatalog() {
        #expect(tab("claude", .permission).waitingPhrase == "Claude is asking permission")
        #expect(tab("codex", .question).waitingPhrase == "Codex has a question")
        #expect(tab("claude", nil).waitingPhrase == "Claude is waiting")
    }
}
