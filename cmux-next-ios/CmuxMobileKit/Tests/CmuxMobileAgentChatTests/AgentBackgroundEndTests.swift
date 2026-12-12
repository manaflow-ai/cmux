import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-06 (parity row "A background command's end in an agent chat"): a background
/// command's end that acpmux brings the agent (`bg-done-<task>`) ran as the agent's turn under
/// acpmux's notice as an incoming card, where the Mac draws one line, "Background task finished:
/// <task>". The reading is the Mac's `bgDoneNotice.test.ts`, case for case; the rows are its
/// `BackgroundTurnLine`: the line in the prompt's place, an acknowledgement under it closed, a
/// failure's or a report's reply in sight.
@MainActor
@Suite struct AgentBackgroundEndTests {
    static let title0 = "Background command finished: build (exit 0)"
    static let title2 = "Background command finished: build (exit 2)"
    static let masked = "Background command finished: build (exit 0; this command's exit may not be its own: last stage is echo)"

    static func provenance(_ notice: [String: JSONValue], description: String? = "build") -> JSONValue {
        var object: [String: JSONValue] = ["kind": .string("notice"), "bgTaskId": .string("bg-773de95780c1"), "notice": .object(notice)]
        if let description { object["bgTaskDescription"] = .string(description) }
        return .object(object)
    }

    static func notice(severity: String, title: String, outcome: String? = nil) -> [String: JSONValue] {
        var notice: [String: JSONValue] = ["sender": .string("acpmux"), "severity": .string(severity), "title": .string(title)]
        if let outcome { notice["outcome"] = .string(outcome) }
        return notice
    }

    static func end(_ notice: [String: JSONValue], description: String? = "build") -> AgentBackgroundEnd? {
        AgentBackgroundEnd.parse(promptID: "bg-done-bg-773de95780c1", provenance: provenance(notice, description: description))
    }

    // MARK: Reading the end (bgDoneNotice.test.ts)

    /// Leo, 2026-12-04: "Background task failed" for a task that exited 0; the warning came only
    /// from a pipe with no pipefail. Failed only for a nonzero exit; unverified otherwise.
    @Test func anExitZeroAPipeMayHaveHiddenSaysFinishedNotVerified() throws {
        for notice in [Self.notice(severity: "warn", title: Self.masked, outcome: "unverified"), Self.notice(severity: "warn", title: Self.masked)] {
            let end = try #require(Self.end(notice))
            #expect(!end.failed)
            #expect(end.unverified)
            #expect(end.text == "Background task finished, exit not verified: build")
        }
    }

    @Test func aNonzeroExitSaysFailedWithItsCodeAndAnExitZeroSaysFinished() throws {
        let failed = try #require(Self.end(Self.notice(severity: "warn", title: Self.title2, outcome: "failed")))
        #expect(failed.failed && failed.exit == 2)
        #expect(failed.text == "Background task failed: build · Exit 2")
        // A notice from before `outcome` reads its title.
        #expect(try #require(Self.end(Self.notice(severity: "warn", title: Self.title2))).failed)
        let stopped = try #require(Self.end(Self.notice(severity: "warn", title: "Background command stopped: build")))
        #expect(stopped.failed && stopped.exit == nil)
        #expect(stopped.text == "Background task failed: build")
        let ok = try #require(Self.end(Self.notice(severity: "info", title: Self.title0, outcome: "finished")))
        #expect(!ok.failed && !ok.unverified)
        #expect(ok.text == "Background task finished: build")
    }

    @Test func aTaskWithoutADescriptionGoesByItsIDAndOtherPromptsAreNoEnd() {
        #expect(Self.end(Self.notice(severity: "info", title: Self.title0), description: nil)?.task == "bg-773de95780c1")
        #expect(Self.end(Self.notice(severity: "info", title: Self.title0), description: "")?.task == "bg-773de95780c1")
        // Another prompt id, another provenance, or none: not a background command's end.
        let notice = Self.provenance(Self.notice(severity: "info", title: Self.title0))
        #expect(AgentBackgroundEnd.parse(promptID: "p-1", provenance: notice) == nil)
        #expect(AgentBackgroundEnd.parse(promptID: "bg-done-x", provenance: nil) == nil)
        #expect(AgentBackgroundEnd.parse(promptID: "bg-done-x", provenance: .object(["kind": .string("agent_message"), "bgTaskId": .string("x")])) == nil)
    }

    /// acpmux's rule for a quiet turn (hub/background_turn.rs `is_quiet`, backgroundTurns.ts).
    @Test func aQuietReplyIsOneShortLineWithNoQuestionOrLink() {
        #expect(AgentBackgroundEnd.isQuietReply(""))
        #expect(AgentBackgroundEnd.isQuietReply("Noted."))
        #expect(AgentBackgroundEnd.isQuietReply("  Bench done: p50 41 ms.  \n"))
        #expect(!AgentBackgroundEnd.isQuietReply("Two tests fail.\nFixing them now."))
        #expect(!AgentBackgroundEnd.isQuietReply("Should I rerun it?"))
        #expect(!AgentBackgroundEnd.isQuietReply("Logs: https://example.com/run/1"))
        #expect(AgentBackgroundEnd.isQuietReply(String(repeating: "a", count: 160)))
        #expect(!AgentBackgroundEnd.isQuietReply(String(repeating: "a", count: 161)))
    }

    // MARK: The transcript

    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    /// The person's turn, then a background command's end that ran as the agent's turn.
    static func store(_ end: AgentBackgroundEnd, reply: String?, ends: Bool = true, steer: String? = nil) -> AgentChatStore {
        let store = AgentChatStore(source: PromptResendTests.Recorder())
        var events: [AgentSessionEvent] = [
            .userMessage(text: "run the build in the background", promptId: "p1", turnId: "t1", attachments: [], at: at),
            .turnStarted(turnId: "t1", at: at),
            .update(.agentMessageChunk(text: "Started it.", messageId: "m1")),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: at),
            .userMessage(text: "[notice from acpmux] Background command finished: build (exit 0)\nTask bg-1: make", promptId: "bg-done-bg-1",
                         turnId: "t2", attachments: [], at: at),
            .backgroundEnd(turnId: "t2", end: end),
            .turnStarted(turnId: "t2", at: at),
        ]
        if let reply { events.append(.update(.agentMessageChunk(text: reply, messageId: "m2"))) }
        if let steer { events.append(.userMessage(text: steer, promptId: "p3", turnId: "t2", attachments: [], at: at)) }
        if ends { events.append(.turnResult(turnId: "t2", status: .completed, errorText: nil, at: at.addingTimeInterval(4))) }
        store.apply(.batch(events))
        return store
    }

    static func rows(_ store: AgentChatStore, open: Set<String> = []) -> [ChatRow] {
        ChatTranscriptBuilder(diffs: ChatDiffCache()).build(turns: store.turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false,
                                                            folds: { open.contains($0) ? true : nil })
            .flatMap(\.rows).filter { $0.turnID == "t2" }
    }

    static func line(_ rows: [ChatRow]) -> ChatRow.BackgroundLine? {
        for case .backgroundLine(let line) in rows.map(\.kind) { return line }
        return nil
    }

    static func words(_ rows: [ChatRow]) -> String {
        rows.compactMap { row -> String? in
            if case .block(_, let block) = row.kind { return AgentChatFind.text(of: block.kind) }
            return nil
        }.joined(separator: " ")
    }

    static let ok = AgentBackgroundEnd(task: "build", failed: false, exit: 0)

    @Test func anAcknowledgedEndIsItsLineAloneAndATapOpensTheReply() throws {
        let store = Self.store(Self.ok, reply: "Noted.")
        let turn = try #require(store.turns.last)
        // acpmux's words to the agent are no bubble and no card; Copy as Sent keeps them.
        #expect(turn.prompt.isEmpty)
        #expect(turn.incoming?.messages.isEmpty == true)
        #expect(turn.incoming?.raw.hasPrefix("[notice from acpmux]") == true)
        let rows = Self.rows(store)
        #expect(rows.map(\.id) == ["u-t2"], "the line alone: no card, no reply, no footer")
        let line = try #require(Self.line(rows))
        #expect(line.end.text == "Background task finished: build")
        #expect(line.opens && !line.open && !line.running)
        let opened = Self.rows(store, open: [ChatRow.BackgroundLine.key(turnID: "t2")])
        #expect(Self.line(opened)?.open == true)
        #expect(Self.words(opened) == "Noted.")
        #expect(opened.first?.id == "u-t2", "the reply opens under the line")
    }

    @Test func aFailureSaysSoAndItsAnswerDrawsUnderTheLine() throws {
        let failed = AgentBackgroundEnd(task: "build", failed: true, exit: 2)
        let rows = Self.rows(Self.store(failed, reply: "Noted."))
        let line = try #require(Self.line(rows))
        #expect(line.end.text == "Background task failed: build · Exit 2")
        #expect(!line.opens, "nothing to open: the answer is in sight")
        #expect(rows.first?.id == "u-t2")
        #expect(Self.words(rows) == "Noted.")
        #expect(rows.contains { if case .actions = $0.kind { true } else { false } }, "the answer's footer")
    }

    @Test func aReplyWithMoreToSayDrawsUnderTheLine() throws {
        let rows = Self.rows(Self.store(Self.ok, reply: "The build passed, but it took 9 minutes.\nShould I cache the FFI?"))
        let line = try #require(Self.line(rows))
        #expect(!line.opens)
        #expect(Self.words(rows).contains("Should I cache the FFI?"))
    }

    @Test func whileItRunsTheLineStandsForTheTurn() throws {
        let rows = Self.rows(Self.store(Self.ok, reply: "Checking the bench numbers", ends: false))
        let line = try #require(Self.line(rows))
        #expect(line.running && line.opens && !line.open)
        #expect(rows.map(\.id) == ["u-t2"], "no working row and no streaming reply under the closed line")
        // With nothing under it yet, it opens nothing.
        #expect(Self.line(Self.rows(Self.store(Self.ok, reply: nil, ends: false)))?.opens == false)
    }

    /// The Mac ends the line's hold when the person's message goes into the turn (`endBgDoneTurn`
    /// at `prompt`): their words, and the answer to them, always draw.
    @Test func thePersonsMessageSteeredInDrawsWithItsAnswer() throws {
        let rows = Self.rows(Self.store(Self.ok, reply: "Noted.", steer: "also run the UI tests"))
        #expect(Self.line(rows)?.opens == false)
        #expect(rows.contains { if case .steer(let message) = $0.kind { message.text == "also run the UI tests" } else { false } })
    }
}
