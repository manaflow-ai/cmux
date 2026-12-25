import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// cmux#74479: the phone's chat showed far more thinking than the Mac's acpmux chat. The Mac's
/// default level (Normal, acpmux `chatDetail.ts`, cmux#66574) draws no thought rows, its live line
/// reads "Thinking", and reasoning a model wrote into its reply (`<think>`, `<thought>`) is never
/// the answer (`inlineThoughts.ts`). The phone drew every thought as a row, opened the live one
/// with its last three lines, said "Working", and drew inline reasoning as the reply.
@MainActor
@Suite struct ChatThinkingParityTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    static func read(_ id: String, status: ACPToolCall.Status = .completed) -> AgentSessionEvent {
        .update(.toolCall(ACPToolCall(id: id, title: "Read \(id).swift", kind: .read, status: status,
                                      locations: [.init(path: "Sources/\(id).swift")])))
    }

    static func store(_ events: [AgentSessionEvent]) -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch([
            .userMessage(text: "fix the dialer", promptId: "p1", turnId: "t1", attachments: [], at: at),
            .turnStarted(turnId: "t1", at: at),
        ] + events))
        return store
    }

    static func rows(_ store: AgentChatStore) -> [ChatRow] {
        ChatTranscriptBuilder(diffs: ChatDiffCache())
            .build(turns: store.turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false)
            .flatMap(\.rows)
    }

    static func isThought(_ row: ChatRow) -> Bool {
        if case .thought = row.kind { true } else { false }
    }

    // MARK: Thoughts draw no row

    /// A running turn that is thinking: no thought row and none of its text, only the live line
    /// under the work, reading "Thinking" as the Mac's does.
    @Test func aLiveThoughtShowsOnlyTheThinkingLine() {
        let store = Self.store([
            Self.read("a"),
            .update(.agentThoughtChunk(text: "Line one of the plan.\nLine two of the plan.\nLine three of the plan.\nLine four.")),
        ])
        let rows = Self.rows(store)
        #expect(!rows.contains(where: Self.isThought))
        guard case .working(let label, _)? = rows.last?.kind else {
            Issue.record("the turn ends on its working line: \(rows.map(\.id))")
            return
        }
        #expect(label == "Thinking")
        #expect(!String(reflecting: rows.map(\.kind)).contains("Line one"), "none of the thought's words draw")
    }

    /// A turn that has only thought so far draws its prompt and the Thinking line.
    @Test func aTurnThatOnlyThoughtSoFarDrawsTheThinkingLine() {
        let store = Self.store([.update(.agentThoughtChunk(text: "Where does the dialer retry?"))])
        let ids = Self.rows(store).map(\.id)
        #expect(ids == ["session-start", "u-t1", "w-t1"], "\(ids)")
    }

    // MARK: Reasoning in the reply's text

    /// DeepSeek and Qwen write `<think>` blocks into the reply: the answer row holds only the reply,
    /// and Copy takes only the reply.
    @Test func inlineReasoningIsNeverTheAnswer() throws {
        let store = Self.store([
            .update(.agentMessageChunk(text: "<think>\nThe user wants the retry fixed. Check the backoff.\n</think>\n\nThe retry backs off now.",
                                       messageId: "m1")),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: Self.at),
        ])
        let rows = Self.rows(store)
        // What the rows draw: the actions row carries its whole turn (raw items) but draws none of it.
        let drawn = String(reflecting: rows.filter { !$0.isActions }.map(\.kind))
        #expect(!drawn.contains("<think>"))
        #expect(!drawn.contains("backoff."), "the reasoning draws nowhere")
        #expect(drawn.contains("The retry backs off now."))
        #expect(!rows.contains(where: Self.isThought))
        // The answer keeps the message's own row id, so Find and its actions still name it.
        #expect(rows.contains { $0.id.hasPrefix("m-m1#") })
        #expect(store.turns[0].answerMarkdown == "The retry backs off now.")
        #expect(store.turns[0].lastAnswerMarkdown == "The retry backs off now.")
    }

    /// Gemini's `<thought>` with words after it on its line, and a reply between two blocks: the
    /// replies keep their order, the last one the message's id; the reasoning draws no row.
    @Test func reasoningBetweenRepliesKeepsTheRepliesInOrder() {
        let rows = TurnRowBuilder.rows([
            .message(id: "m", markdown: "<thought>**Planning**\nRead the code.</thought>First look done.\n<think>\nmore\n</think>\nAll fixed."),
        ], hidden: [], permissionTools: []).rows
        #expect(rows == [.message(id: "m:said-1", markdown: "First look done.\n"), .message(id: "m", markdown: "All fixed.")])
    }

    /// Reasoning between two calls splits no run, as a thought splits none.
    @Test func reasoningOnlyMessageSplitsNoRun() {
        let rows = TurnRowBuilder.rows([
            .tool(ACPToolCall(id: "a", title: "Read a.swift", kind: .read, status: .completed, locations: [.init(path: "a.swift")])),
            .message(id: "m", markdown: "<think>\nNow the relay path.\n</think>"),
            .tool(ACPToolCall(id: "b", title: "Read b.swift", kind: .read, status: .completed, locations: [.init(path: "b.swift")])),
        ], hidden: [], permissionTools: []).rows
        #expect(rows.count == 1, "one run of two reads: \(rows.map(\.id))")
    }

    /// A reply still streaming inside its `<think>` block draws no answer yet: the Thinking line.
    @Test func aStreamingThinkBlockDrawsTheThinkingLine() {
        let store = Self.store([.update(.agentMessageChunk(text: "<think>\nStill working out the backoff", messageId: "m1"))])
        let rows = Self.rows(store)
        #expect(!String(reflecting: rows.map(\.kind)).contains("backoff"))
        guard case .working(let label, _)? = rows.last?.kind else {
            Issue.record("the turn ends on its working line: \(rows.map(\.id))")
            return
        }
        #expect(label == "Thinking")
    }

    // MARK: The Mac's reading of tags (acpmux inlineThoughts.test.ts)

    @Test func taggedReasoningSplitsFromTheReplyInOrder() {
        let thought = "**Analyzing the Request**\n\nI need to read the transcript code."
        #expect(InlineThoughts.parts("<thought>\(thought)</thought>Here is the fix.")
            == [.init(thought: true, text: thought), .init(thought: false, text: "Here is the fix.")])
        #expect(InlineThoughts.parts("<think>\nplan it\n</think>\n\nDone.")
            == [.init(thought: true, text: "plan it"), .init(thought: false, text: "Done.")])
        #expect(InlineThoughts.parts("<THINKING>a</THINKING>\nb\n<think>\nc\n</think>\nd")
            == [.init(thought: true, text: "a"), .init(thought: false, text: "b\n"), .init(thought: true, text: "c"), .init(thought: false, text: "d")])
        #expect(InlineThoughts.parts("<think>\r\nplan\r\n</think>\r\n\r\nDone.")
            == [.init(thought: true, text: "plan"), .init(thought: false, text: "Done.")])
    }

    @Test func aBlockStillStreamingIsAllReasoning() {
        #expect(InlineThoughts.parts("<think>\nstill going") == [.init(thought: true, text: "still going")])
        #expect(InlineThoughts.parts("<think>") == [])
    }

    @Test func aLoneClosingTagEndsReasoningTheTemplateOpened() {
        #expect(InlineThoughts.parts("The user wants a fix.\n</think>\n\nFixed it.")
            == [.init(thought: true, text: "The user wants a fix."), .init(thought: false, text: "Fixed it.")])
    }

    @Test func tagsTheModelWritesAboutStayText() {
        #expect(InlineThoughts.parts("Plain reply.") == nil)
        #expect(InlineThoughts.parts("Models emit `<think>` blocks; we strip them.") == nil)
        #expect(InlineThoughts.parts("Wrap it like this:\n```xml\n<think>\nx\n</think>\n```\nThat's all.") == nil)
        #expect(InlineThoughts.parts("a < b and <thought> mid-sentence") == nil)
        #expect(InlineThoughts.reply("Generic `Array<Int>` code.") == "Generic `Array<Int>` code.")
    }
}
