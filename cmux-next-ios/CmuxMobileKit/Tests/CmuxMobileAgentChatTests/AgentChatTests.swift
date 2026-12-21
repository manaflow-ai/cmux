import CmuxAgentQuestion
@testable import CmuxMobileAgentChat
import CmuxMobileDiff
import CmuxMobileMarkdown
import Foundation
import Testing

@Suite struct MarkdownDocumentTests {
    @Test func splitsBlocks() {
        let doc = MarkdownDocument(parsing: """
        ## Title

        Para with `code` and $x^2$.

        | A | B |
        | :-- | --: |
        | 1 | 2 |

        ```swift
        let a = 1
        ```

        - [x] done
        - todo

        $$
        E = mc^2
        $$
        """)
        let kinds = doc.blocks.map(\.kind)
        #expect(kinds.count == 6)
        if case .heading(2, "Title") = kinds[0] {} else { Issue.record("heading") }
        if case .table(let table) = kinds[2] {
            #expect(table.alignments == [.leading, .trailing])
            #expect(table.rows == [["1", "2"]])
        } else { Issue.record("table") }
        if case .code("swift", "let a = 1", true) = kinds[3] {} else { Issue.record("code") }
        if case .list(let list) = kinds[4] { #expect(list.items.map(\.checked) == [true, nil]) } else { Issue.record("list") }
        if case .math("E = mc^2") = kinds[5] {} else { Issue.record("math") }
        #expect(doc.needsWebRenderer)
    }

    @Test func tableInterruptsParagraph() {
        let doc = MarkdownDocument(parsing: """
        **What doesn't**
        | Gap | Now | Target | Owner lane |
        |---|---|---|---|
        | Select to first reply (p50) | 45.4 s | ≤ 3 s | cloud-instant-start-v2 |
        | Machine time spent idle | 26% | ≤ 23% | cloud-machine-lifecycle |
        """)
        let kinds = doc.blocks.map(\.kind)
        #expect(kinds.count == 2)
        if case .paragraph("**What doesn't**") = kinds.first {} else { Issue.record("bold line") }
        if case .table(let table) = kinds.last {
            #expect(table.header == ["Gap", "Now", "Target", "Owner lane"])
            #expect(table.rows.count == 2)
        } else { Issue.record("table") }
    }

    @Test func mismatchedTableHeaderIsText() {
        let kinds = MarkdownDocument(parsing: "para\n| a | b |\n|---|\n| 1 | 2 |").blocks.map(\.kind)
        #expect(kinds.count == 1)
        if case .paragraph = kinds.first {} else { Issue.record("paragraph") }
    }

    @Test func pricesAreNotMath() {
        #expect(!MarkdownDocument(parsing: "It costs $5 and $6 today").needsWebRenderer)
    }

    /// An acpmux notice's command line (Aziz's phone, 2026-12-14): `W=$PWD; F=...; S=$(mktemp -d)` drew from
    /// `PWD;` to `delay_u` as italic math, and sent the whole card to the web renderer.
    @Test func shellLinesAreNotMath() {
        let notice = "it runs as bash -o pipefail -c 'set -uo pipefail; W=$PWD; F=cmux-tui/crates/cmux-wg/src/delay_window.rs; "
            + "S=$(mktemp -d); cp bench-variants/before.rs bench-variants/v2.rs $S/ || exit 5; cmp -s $S/v2.rs $S/before.rs && exit 7"
        #expect(!MarkdownDocument(parsing: notice).needsWebRenderer)
        #expect(!MarkdownDocument(parsing: "export PATH=$HOME/bin:$PATH and $HOME/x$ too").needsWebRenderer)
        #expect(!MarkdownDocument(parsing: "run `echo $a$b` then `x=$y$`").needsWebRenderer)
        #expect(!MarkdownDocument(parsing: "a $x && y$ b").needsWebRenderer)
    }

    @Test func formulasStillAreMath() {
        #expect(MarkdownDocument(parsing: "where $n$ is the count").needsWebRenderer)
        #expect(MarkdownDocument(parsing: "so $a_1 + a_2$ holds").needsWebRenderer)
        #expect(MarkdownDocument(parsing: "and $\\frac{a}{b}$ too").needsWebRenderer)
        #expect(MarkdownDocument(parsing: "the ratio $x/y$ stays").needsWebRenderer)
        // A capital and a subscript, or two capitals, are a formula's (verifier 001, P5).
        #expect(MarkdownDocument(parsing: "let $A_1$ be").needsWebRenderer)
        #expect(MarkdownDocument(parsing: "the series $X_t$ grows").needsWebRenderer)
        #expect(MarkdownDocument(parsing: "the segment $AB$ here").needsWebRenderer)
        #expect(!MarkdownDocument(parsing: "cd $PWD$ now").needsWebRenderer)
    }

    @Test func unclosedDisplayMathStaysSource() {
        let doc = MarkdownDocument(parsing: "$$\nT = \\frac{a")
        if case .code("tex", _, false) = doc.blocks.first?.kind {} else { Issue.record("expected tex source") }
    }
}

@Suite struct DiffModelTests {
    @Test func lineAndWordDiff() {
        let file = DiffFile(path: "a/User.swift", oldText: "a\nlet name = 1\nc\n", newText: "a\nlet title = 1\nc\nd\n")
        #expect(file.additions == 2)
        #expect(file.deletions == 1)
        let removed = file.lines.first { $0.kind == .removed }
        #expect(removed?.changedRanges == [4..<8])
        #expect(file.hunks().count == 1)
    }

    @Test func parsesUnifiedDiff() {
        let files = UnifiedDiffParser().parse("""
        diff --git a/x.txt b/x.txt
        --- a/x.txt
        +++ b/x.txt
        @@ -1,2 +1,2 @@
         keep
        -old
        +new
        """)
        #expect(files.count == 1)
        #expect(files[0].additions == 1 && files[0].deletions == 1)
        #expect(files[0].lines.first?.newNumber == 1)
    }
}

@Suite @MainActor struct AgentChatStoreTests {
    @Test func decodesToolCallUpdate() throws {
        let json = #"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Edit a.swift","kind":"edit","status":"completed","content":[{"type":"diff","path":"a.swift","oldText":"x","newText":"y"}]}"#
        let update = try JSONDecoder().decode(ACPSessionUpdate.self, from: Data(json.utf8))
        guard case .toolCall(let call) = update else { Issue.record("kind"); return }
        #expect(call.diffs.first?.path == "a.swift")
    }

    /// A phone's Allow is refused ("Approve this on your Mac"); the decline
    /// that follows resolves the ask, so the refusal must not stay on screen.
    @Test func answeringAgainClearsTheLastRefusal() async throws {
        let mock = MockAgentSession(
            summary: AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m"),
            sleep: { _ in await Task.yield() }
        )
        mock.chunkSize = 4000
        let store = AgentChatStore(source: mock)
        let waitDeadline142 = ContinuousClock.now + .seconds(60)
        while store.turns.isEmpty, ContinuousClock.now < waitDeadline142 { await Task.yield() }
        if store.turns.isEmpty { Issue.record("timed out after 60 s waiting for: store.turns.isEmpty") }
        store.send(prompt: "go")
        let waitDeadline144 = ContinuousClock.now + .seconds(60)
        while store.pendingPermission == nil, ContinuousClock.now < waitDeadline144 { await Task.yield() }
        if store.pendingPermission == nil { Issue.record("timed out after 60 s waiting for: store.pendingPermission == nil") }
        let permission = try #require(store.pendingPermission)
        store.clientError = "Approve this on your Mac. A phone can only decline."
        store.respond(to: permission.request, option: permission.request.options.last)
        #expect(store.clientError == nil)
    }

    /// A tab the Mac reports as waiting opens on its card, and the replayed
    /// history arrives as one change (no past turn ever shows "Working").
    @Test func waitingMockSessionsOpenOnTheirCard() async throws {
        func session(_ harness: String) -> MockAgentSession {
            let mock = MockAgentSession(
                summary: AgentSessionSummary(id: "t-\(harness)", name: "Resolve merge conflicts", harness: harness, agentName: harness,
                                             cwd: "~", workspaceTitle: "w", macName: "m", status: .waiting),
                sleep: { _ in await Task.yield() }
            )
            mock.chunkSize = 4000
            return mock
        }
        let codex = AgentChatStore(source: session("codex"))
        let waitDeadline164 = ContinuousClock.now + .seconds(60)
        while codex.turns.isEmpty, ContinuousClock.now < waitDeadline164 { await Task.yield() }
        if codex.turns.isEmpty { Issue.record("timed out after 60 s waiting for: codex.turns.isEmpty") }
        // Everything replayed in one step: history done, the waiting turn up, its ask pending.
        #expect(codex.turns.dropLast().allSatisfy { $0.status == .completed })
        #expect(codex.turns.last?.prompt == "Resolve merge conflicts")
        let permission = try #require(codex.pendingPermission)
        codex.respond(to: permission.request, option: permission.request.options.first)
        let waitDeadline170 = ContinuousClock.now + .seconds(60)
        while codex.isRunning, ContinuousClock.now < waitDeadline170 { await Task.yield() }
        if codex.isRunning { Issue.record("timed out after 60 s waiting for: codex.isRunning") }
        #expect(codex.turns.last?.status == .completed)

        let claude = AgentChatStore(source: session("claude"))
        let waitDeadline174 = ContinuousClock.now + .seconds(60)
        while claude.turns.isEmpty, ContinuousClock.now < waitDeadline174 { await Task.yield() }
        if claude.turns.isEmpty { Issue.record("timed out after 60 s waiting for: claude.turns.isEmpty") }
        let question = try #require(claude.pendingQuestion)
        claude.answer(question, with: AgentQuestionAnswer(selections: ["default": .init(optionIDs: ["webrtc"])]))
        let waitDeadline177 = ContinuousClock.now + .seconds(60)
        while claude.isRunning, ContinuousClock.now < waitDeadline177 { await Task.yield() }
        if claude.isRunning { Issue.record("timed out after 60 s waiting for: claude.isRunning") }
        #expect(claude.turns.last?.status == .completed)
    }

    @Test func mockStreamsFullTurn() async throws {
        let mock = MockAgentSession(
            summary: AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m"),
            sleep: { _ in await Task.yield() }
        )
        mock.chunkSize = 4000
        let store = AgentChatStore(source: mock)
        let waitDeadline188 = ContinuousClock.now + .seconds(60)
        while store.turns.isEmpty, ContinuousClock.now < waitDeadline188 { await Task.yield() }
        if store.turns.isEmpty { Issue.record("timed out after 60 s waiting for: store.turns.isEmpty") }
        store.send(prompt: "go")
        let waitDeadline190 = ContinuousClock.now + .seconds(60)
        while store.pendingPermission == nil, ContinuousClock.now < waitDeadline190 { await Task.yield() }
        if store.pendingPermission == nil { Issue.record("timed out after 60 s waiting for: store.pendingPermission == nil") }
        let permission = try #require(store.pendingPermission)
        store.respond(to: permission.request, option: permission.request.options.first)
        let waitDeadline193 = ContinuousClock.now + .seconds(60)
        while store.pendingQuestion == nil, ContinuousClock.now < waitDeadline193 { await Task.yield() }
        if store.pendingQuestion == nil { Issue.record("timed out after 60 s waiting for: store.pendingQuestion == nil") }
        let question = try #require(store.pendingQuestion)
        store.answer(question, with: AgentQuestionAnswer(selections: [
            "default": .init(optionIDs: ["wireguard"]), "surfaces": .init(optionIDs: ["connection"]),
        ]))
        let waitDeadline198 = ContinuousClock.now + .seconds(60)
        while store.isRunning, ContinuousClock.now < waitDeadline198 { await Task.yield() }
        if store.isRunning { Issue.record("timed out after 60 s waiting for: store.isRunning") }
        let turn = try #require(store.turns.last)
        #expect(turn.status == .completed)
        #expect(turn.changeSet?.files.count == 3)
        #expect(turn.rows.contains { if case .toolGroup = $0 { return true }; return false })
        #expect(turn.answerMarkdown.contains("**Built-in** is the default on cellular"))
    }

    @Test func groupSummaryWording() {
        let calls = [
            ACPToolCall(id: "1", title: "", kind: .read, status: .completed, locations: [.init(path: "a")]),
            ACPToolCall(id: "2", title: "", kind: .read, status: .completed, locations: [.init(path: "b")]),
            ACPToolCall(id: "3", title: "", kind: .execute, status: .completed),
        ]
        #expect(ToolWording().summary(calls) == "Read 2 files, ran a command")
    }
}
