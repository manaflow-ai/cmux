import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Wording the I35 agent chat audit found wrong in shipping code: the paused queue's note
/// printed the agent's raw error, and a failed edit read "Edited".
@MainActor
@Suite struct ChatAuditCopyTests {
    final class Silent: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// A failed turn holding two queued prompts, as the gallery's queue-paused state.
    private func pausedAfter(_ error: String?) -> AgentChatStore {
        let store = AgentChatStore(source: Silent())
        store.apply(.userMessage(text: "Fix the reconnect delay.", promptId: "p1", turnId: "t1", attachments: [], at: Date()))
        store.apply(.turnStarted(turnId: "t1", at: Date()))
        store.apply(.turnResult(turnId: "t1", status: .failed, errorText: error, at: Date()))
        store.apply(.queued(text: "Then run the tests.", promptId: "q1", position: 1))
        store.apply(.queuePaused(true, reason: nil))
        return store
    }

    @Test func thePausedQueueSaysWhyInPlainWords() {
        let store = pausedAfter(#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        #expect(store.queuePausedNote == "Paused after an error: Claude is rate limited or out of capacity.")
        #expect(!store.queuePausedNote.contains("{") && !store.queuePausedNote.contains("API Error"))
        store.apply(.queuePaused(true, reason: "stop"))
        #expect(store.queuePausedNote == "Paused after Stop")
    }

    /// Prompts queued before the update that records who sent them wait for the person
    /// (acpmux `queue_paused` `sender_unknown`): no error paused them, so the note names none.
    @Test func promptsHeldAtTheUpdateSayTheyWaitForThePerson() {
        let store = AgentChatStore(source: Silent())
        store.apply(.queued(text: "Then run the tests.", promptId: "q1", position: 1))
        store.apply(.queuePaused(true, reason: "sender_unknown"))
        #expect(store.queuePausedNote == "Waiting for you after the update: Resume or Send now to run it.")
        store.apply(.queuePaused(true, reason: "a-reason-from-a-newer-mac"))
        #expect(store.queuePausedNote == "Paused after an error")
    }

    /// An error with no words to show (only a URL, or no text) leaves the note at its plain line.
    @Test func thePausedQueueNeverShowsAURL() {
        #expect(pausedAfter("see https://example.com/status/1 for details").queuePausedNote == "Paused after an error")
        #expect(pausedAfter(nil).queuePausedNote == "Paused after an error")
        let dropped = pausedAfter("stream disconnected before completion: error sending request for url (https://chatgpt.com/backend-api/codex/responses)")
        #expect(dropped.queuePausedNote == "Paused after an error: Claude could not reach its server.")
    }

    @Test func aFailedEditNeverReadsEdited() {
        let path = "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs"
        let failed = ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .edit, status: .failed, locations: [.init(path: path)])
        #expect(ToolWording().verb(failed).verb == "Couldn't edit")
        #expect(ToolWording().verb(failed).object == "dial.rs")
        let done = ACPToolCall(id: "e2", title: "Edit dial.rs", kind: .edit, status: .completed, locations: [.init(path: path)])
        #expect(ToolWording().verb(done).verb == "Edited")
        let running = ACPToolCall(id: "e3", title: "Edit dial.rs", kind: .edit, status: .inProgress, locations: [.init(path: path)])
        #expect(ToolWording().verb(running).verb == "Editing")
    }

    /// A failed edit keeps the diff it proposed, but nothing was edited: it stays a tool row with
    /// its red "Couldn't edit", never a diff snippet, and the run's summary counts it as a tool.
    @Test func aFailedEditWithADiffStaysAToolRow() {
        let diff: [ACPToolCall.Content] = [.diff(path: "dial.rs", oldText: "a", newText: "b")]
        let failed = ACPToolCall(id: "e1", title: "Edit dial.rs", kind: .edit, status: .failed, content: diff)
        let done = ACPToolCall(id: "e2", title: "Edit dial.rs", kind: .edit, status: .completed, content: diff)
        let lone = TurnRowBuilder.rows([.tool(failed)], hidden: [], permissionTools: []).rows
        #expect(lone.map(\.id) == ["c-e1"], "a lone failed edit is a tool row, not a diff: \(lone.map(\.id))")
        // Two edits in a row are one group, failed or not, as the Mac's `toolGroups` gathers them (I55).
        let rows = TurnRowBuilder.rows([.tool(failed), .tool(done)], hidden: [], permissionTools: []).rows
        #expect(rows.map(\.id) == ["c-e1"], "the two edits are one group: \(rows.map(\.id))")
        let read = ACPToolCall(id: "r1", title: "Read a.swift", kind: .read, status: .completed)
        #expect(ToolWording().summary([read, failed]) == ToolWording().summary([read, ACPToolCall(id: "t1", title: "x", kind: .other, status: .completed)]))
        #expect(!ToolWording().summary([read, failed]).localizedCaseInsensitiveContains("edit"))
    }

    @Test func noFailedCallReadsAsDone() {
        let cases: [(ACPToolCall.Kind, String)] = [(.read, "Couldn't read"), (.delete, "Couldn't delete"), (.move, "Couldn't move"),
                                              (.search, "Couldn't search for"), (.fetch, "Couldn't fetch"), (.fileChange, "Couldn't edit")]
        for (kind, verb) in cases {
            let call = ACPToolCall(id: "c", title: "x", kind: kind, status: .failed)
            #expect(ToolWording().verb(call).verb == verb, "\(kind)")
        }
    }
}
