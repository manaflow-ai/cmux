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

    /// A finished turn: its thoughts draw nothing, and the calls on either side of one are one
    /// group ("Read 2 files"), as the Mac groups them once its thoughts are gone.
    @Test func aFinishedTurnDrawsNoThoughtAndKeepsItsRunWhole() {
        let store = Self.store([
            .update(.agentThoughtChunk(text: "The dialer keeps one attempt in flight; check how it schedules retries.")),
            Self.read("a"),
            .update(.agentThoughtChunk(text: "Now the relay path.")),
            Self.read("b"),
            .update(.agentMessageChunk(text: "Fixed the retry.", messageId: "m1")),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: Self.at),
        ])
        let rows = Self.rows(store)
        #expect(!rows.contains(where: Self.isThought), "no thought row: \(rows.map(\.id))")
        let groups = rows.compactMap { row -> [String]? in
            if case .toolGroup(let calls, _) = row.kind { return calls.map(\.id) }
            return nil
        }
        #expect(groups == [["a", "b"]], "the two reads are one group: \(rows.map(\.id))")
        #expect(!rows.contains { if case .tool = $0.kind { true } else { false } })
        #expect(store.turns[0].rows.count == 2, "a group and the answer")
        // The thoughts are still kept for a view that shows them.
        #expect(store.turns[0].rows(thoughts: true).filter { if case .thought = $0 { true } else { false } }.count == 2)
    }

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

    /// Gemini's `<thought>` with words after it on its line, and a reply between two blocks.
    @Test func reasoningBetweenRepliesKeepsTheRepliesInOrder() {
        let rows = TurnRowBuilder.rows([
            .message(id: "m", markdown: "<thought>**Planning**\nRead the code.</thought>First look done.\n<think>\nmore\n</think>\nAll fixed."),
        ], hidden: [], permissionTools: [], thoughts: true).rows
        #expect(rows.map(\.id) == ["t-m:thought-0", "m-m:said-1", "t-m:thought-2", "m-m"])
        let quiet = TurnRowBuilder.rows([
            .message(id: "m", markdown: "<thought>**Planning**\nRead the code.</thought>First look done.\n<think>\nmore\n</think>\nAll fixed."),
        ], hidden: [], permissionTools: [], thoughts: false).rows
        #expect(quiet == [.message(id: "m:said-1", markdown: "First look done.\n"), .message(id: "m", markdown: "All fixed.")])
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
