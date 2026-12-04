import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A new chat opened from the paged strip before its Mac made it (+NewTabNow). I17 (Aziz,
/// 2026-12-03, "I found the app hanging here"): the Mac refused the chat and a prompt sent
/// meanwhile stayed in the queue for good. Now it comes back to the composer with the Mac's
/// reason, as a failed start on the Mac's New Tab page keeps its draft, and Send asks again.
@MainActor
@Suite struct PendingTabAgentSourceTests {
    static func source() -> PendingTabAgentSource {
        PendingTabAgentSource(summary: AgentSessionSummary(
            id: "pending-1", name: "New session", harness: "claude", agentName: "Claude", cwd: "~",
            workspaceTitle: "w", macName: "Mac"))
    }

    /// Waits for the store to read what the source sent (its own task reads the stream).
    static func until(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aPromptSentBeforeARefusalComesBackToTheComposer() async {
        let source = Self.source()
        var handed: [String] = []
        source.onPrompt = { text, _ in handed.append(text) }
        let store = AgentChatStore(source: source)
        store.send(prompt: "fix the failing test")
        #expect(handed == ["fix the failing test"])
        await Self.until { store.queue.count == 1 }
        #expect(store.queue.map(\.text) == ["fix the failing test"])

        source.giveBack(reason: "The Mac is busy.")
        await Self.until { store.returnedDraft != nil }
        #expect(store.queue.isEmpty, "nothing waits for a chat that won't come")
        #expect(store.returnedDraft?.text == "fix the failing test")
        #expect(store.clientError == "The Mac is busy.")

        // The composer took it; Send asks again.
        store.returnedDraft = nil
        store.send(prompt: "fix the failing test")
        #expect(handed == ["fix the failing test", "fix the failing test"])
        await Self.until { store.queue.count == 1 }
        #expect(store.clientError == nil)
    }

    @Test func everyWaitingPromptComesBackInOrder() async {
        let source = Self.source()
        let store = AgentChatStore(source: source)
        store.send(prompt: "first")
        store.send(prompt: "second")
        await Self.until { store.queue.count == 2 }
        source.giveBack(reason: "The Mac is busy.")
        await Self.until { store.queue.isEmpty && store.returnedDraft?.text.contains("second") == true }
        #expect(store.returnedDraft?.text == "first\n\nsecond")
        #expect(store.queue.isEmpty)
    }

    @Test func nothingWaitingGivesNothingBack() async {
        let source = Self.source()
        let store = AgentChatStore(source: source)
        source.giveBack(reason: "The Mac is busy.")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.returnedDraft == nil)
        #expect(store.clientError == nil)
    }
}
