import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The Metal half draws the rows React has computed (``AgentPaneMetalPageRows``), so a turn reads the same on both: what the
/// app's own reading of the records missed on 5f1bf72, each chat as the page sends it (``AgentPaneMetalPageReplay``).
@Suite("Metal transcript, the page's rows", .serialized)
@MainActor
struct AgentPaneMetalPageRowsTests {
    typealias Replay = AgentPaneMetalPageReplay

    /// A running turn shows its time over its work, ticking, and the live call alone: its finished calls are folded under
    /// that line. Metal listed every call and had no such line.
    @Test(.timeLimit(.minutes(1)))
    func aRunningTurnFoldsItsFinishedCallsUnderATimeThatTicks() async throws {
        let chat = try Replay("running")
        // 13 s into the turn: the records of the chat start at the first of them.
        let began = try #require(try chat.step("running").records.first { $0["kind"] as? String == "turn_started" }?["at"] as? Double)
        chat.now = began + 13_200
        try await chat.play("running")
        try #require(chat.lines.count == 4, "\(chat.lines)")
        #expect(Array(chat.lines.prefix(3)) == ["Tidy the garden shed list.", "Working for 13s", "I'll look at the list first."])
        #expect(chat.lines[3].hasPrefix("wc -l shed.txt "), "\(chat.lines)")
        chat.now += 1000
        #expect(chat.lines[1] == "Working for 14s")
        chat.now += 60_000
        #expect(chat.lines[1] == "Working for 1m 14s")
    }

    /// A press on the turn's line in Metal opens it in the page, whose rows come back: the finished calls stand under it,
    /// and the pressed line stays where it was on screen. A second press closes it.
    @Test(.timeLimit(.minutes(1)))
    func aFoldPressedInMetalOpensInThePageAndHoldsItsPlace() async throws {
        let chat = try Replay("running", size: NSSize(width: 800, height: 220))
        let still = chat.now
        chat.now = still
        try await chat.play("running")
        let shut = chat.lines
        try #require(shut.count == 4, "\(shut)")
        // The reader is part way up the chat, the line in sight.
        chat.side.view.surface.scroll(by: 30 - chat.side.view.surface.viewport.offset)
        let place = try chat.place(of: "Working for")
        #expect(place > 0 && place < 220)

        let press = try await chat.press("Working for", "toggle")
        #expect(try press == chat.step("opened").press)
        try await chat.play("opened")
        for call in ["cat shed.txt", "sort shed.txt", "uniq shed.txt"] {
            #expect(chat.lines.contains { $0.contains(call) }, "\(call) is not under the open line: \(chat.lines)")
        }
        #expect(abs(try chat.place(of: "Working for") - place) < 0.5, "the pressed line moved")

        let again = try await chat.press("Working for", "toggle")
        #expect(try again == chat.step("closed").press)
        try await chat.play("closed")
        #expect(chat.lines == shut)
    }

    /// At the turn's end its line reads the time it took, the live call goes, and the reply gets its buttons.
    @Test(.timeLimit(.minutes(1)))
    func aTurnsEndTurnsItsLineIntoTheTimeItTook() async throws {
        let chat = try Replay("running")
        for step in chat.steps { try await chat.play(step.label) }
        let lines = chat.lines
        try #require(lines.count == 4, "\(lines)")
        #expect(lines[0] == "Tidy the garden shed list.")
        #expect(lines[1].hasPrefix("Worked for ") && lines[1].hasSuffix("s"))
        #expect(lines[2] == "Twelve things, sorted.")
        #expect(lines[3] == "[Copy, Show timeline]")
        // Nothing of it ticks any more.
        let ended = chat.lines
        chat.now += 90_000
        #expect(chat.lines == ended)
    }

    /// A message sent while the reply's text streams waits under the whole reply, which goes on growing over it with no gap
    /// before what came after; once it is read, both replies stand whole and no "Worked for" is left. Metal cut the reply
    /// in two around the message, the second half starting with its own space, and kept two folds.
    @Test(.timeLimit(.minutes(1)))
    func aMessageSentWhileTextStreamsLeavesTheReplyWhole() async throws {
        let chat = try Replay("mid-text")
        let whole = "The guide has two parts. The first covers the beds and the paths between them."
        for step in ["streaming", "sent", "during"] { try await chat.play(step) }
        let during = chat.lines
        let reply = try #require(during.firstIndex(of: whole), "the reply is cut: \(during)")
        #expect(Array(during[(reply + 1)...].prefix(2)) == ["Also add the pond", "Send now"], "\(during)")
        #expect(during.count == reply + 4, "only the live line follows: \(during)")
        #expect(during.filter { $0.contains("the paths") }.count == 1)

        try await chat.play("ended")
        let ended = chat.lines
        #expect(ended.filter { !$0.hasPrefix("[") } == ["Write the garden guide.", whole, "Also add the pond", "The pond: keep it shaded."],
                "\(ended)")
        #expect(ended.last == "[Copy]")
        for line in ended { #expect(line.first?.isWhitespace == false, "a gap before \(line)") }
    }

    /// A turn stopped while its text streams keeps what it said and its buttons, with no line over it. Metal added
    /// "Stopped after 10s", so the reply stood 20 px lower than React's.
    @Test(.timeLimit(.minutes(1)))
    func aTurnStoppedWhileItsTextStreamsAddsNoLine() async throws {
        let chat = try Replay("stopped")
        for step in chat.steps { try await chat.play(step.label) }
        #expect(chat.lines == ["Write the garden guide.", "The guide has two parts. The first covers the", "[Copy]"])
    }

    /// A reply the agent sends on its own, once its background command ended, stands 59 px under the last turn's buttons
    /// (middle to middle) with buttons of its own. Metal drew it about 170 px under them, over an empty band, with none.
    @Test(.timeLimit(.minutes(1)))
    func aReplyTheAgentSendsOnItsOwnStandsUnderTheLastTurn() async throws {
        let chat = try Replay("alone")
        try await chat.play("ended")
        try await chat.play("answered")
        let rows = chat.rows
        let at = try #require(rows.firstIndex { $0.text == "There are forty seeds." }, "\(chat.lines)")
        #expect(rows[at - 1].controls.contains { $0.label == "Copy" }, "\(chat.lines)")
        #expect(rows.indices.last == at + 1 && rows[at + 1].controls.contains { $0.label == "Copy" }, "no buttons of its own: \(chat.lines)")
        let item = try #require(chat.document.items.firstIndex { $0.id == rows[at].item.id })
        let line = try #require(chat.document.laidBlock(chat.document.firstBlock(ofItem: item)).block.lines.first)
        // A line's middle is about 5 over its baseline at 14 px.
        let middle = rows[at].top + Double(line.origin.y) - 5
        #expect(abs(middle - rows[at - 1].button - 59) < 4, "\(middle - rows[at - 1].button) px under the buttons")
    }
}
#endif
