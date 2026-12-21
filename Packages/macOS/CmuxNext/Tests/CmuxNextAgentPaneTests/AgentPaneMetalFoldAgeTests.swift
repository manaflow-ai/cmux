import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CoreText
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The last turn's fold opened at the chat's end, and a received line's age read hours after it was first drawn, at the
/// record and view boundary (verify 627660d): React keeps the clicked "Worked for 0s" where it was and grows what it
/// opens down (Metal pinned the bottom and moved it 41 pt up); React's line reads "5 hours ago" 5 h 3 min after its
/// message came (Metal said "4 hours ago": the words it laid out when the line was first drawn).
@Suite("Metal transcript last fold anchor and received age")
struct AgentPaneMetalFoldAgeTests {
    /// pk-tool's end: an answered turn, then "List the processes", whose turn ran one shell call and ended with no
    /// reply ("Worked for 0s" over the chat's last footer, which holds the pane's bottom room).
    static func toolTurnAtTheEnd() -> AgentPaneMetalRecords {
        let reply = String(repeating: "Except one block one retries runs every. Pane a index file writes agent retries. ",
                           count: 12)
        let chunk: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": reply]]
        let call: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "run-1", "kind": "execute", "status": "completed",
            "rawInput": ["command": "cargo test"], "content": [["type": "content", "content": ["type": "text", "text": "ok"]]],
        ]
        var records = AgentPaneMetalRecords(harness: "claude")
        for record: [String: Any] in [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": "Hello"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 1001.0],
            ["seq": 3, "dir": "agent", "kind": "session_update", "at": 1002.0, "msg": ["params": ["update": chunk]]],
            ["seq": 4, "dir": "mux", "kind": "turn_result", "at": 1100.0, "msg": ["status": "completed", "durationMs": 100.0]],
            ["seq": 5, "dir": "mux", "kind": "user_message", "at": 2000.0, "msg": ["text": "List the processes"]],
            ["seq": 6, "dir": "mux", "kind": "turn_started", "at": 2001.0],
            ["seq": 7, "dir": "agent", "kind": "session_update", "at": 2002.0, "msg": ["params": ["update": call]]],
            ["seq": 8, "dir": "mux", "kind": "turn_result", "at": 2100.0, "msg": ["status": "completed", "durationMs": 100.0]],
        ] { _ = records.take(record) }
        return records
    }

    static func screen(_ viewport: TranscriptViewport, _ id: String) throws -> Double {
        let item = try #require(viewport.document.items.firstIndex { $0.id == id })
        return viewport.document.top(of: viewport.document.firstBlock(ofItem: item)) - viewport.offset
    }

    /// Opened at the end, the last turn's fold keeps its row where it was and its call shows under it: the view no longer
    /// follows the bottom. Closed again at the end, the rows above come down with the bottom, as React's bottom stack.
    @Test func openingTheLastFoldAtTheEndKeepsItsRow() throws {
        var records = Self.toolTurnAtTheEnd()
        let fold = "fold-8"
        #expect(records.items.last?.id == "reply-footer-8")
        let viewport = AgentPaneMetalAgentTurnsTests.view(records.items)
        #expect(viewport.followsBottom && viewport.offset > 0)
        let before = try Self.screen(viewport, fold)
        let opened = records.toggle(fold)
        #expect(opened.count >= 2)
        viewport.keeping(itemID: fold) { AgentPaneMetalAgentTurnsTests.apply(opened, to: viewport) }
        for _ in 0..<3 { _ = viewport.frame() }
        #expect(abs(try Self.screen(viewport, fold) - before) < 0.5)
        #expect(!viewport.followsBottom)
        let call = try Self.screen(viewport, "crun-1")
        #expect(call > before && call < viewport.height)

        viewport.scrollToBottom()
        _ = viewport.frame()
        let open = try Self.screen(viewport, fold)
        let closed = records.toggle(fold)
        viewport.keeping(itemID: fold) { AgentPaneMetalAgentTurnsTests.apply(closed, to: viewport) }
        for _ in 0..<3 { _ = viewport.frame() }
        #expect(viewport.followsBottom && viewport.isAtBottom)
        #expect(try Self.screen(viewport, fold) > open + 20)
    }

    /// A line first drawn at 16:20 for a message from 11:24:48 says "4 hours ago"; pointed at 16:27 it says what React's
    /// says then ("5 hours ago"), laid out again by the frame once its words went stale, never before.
    @Test func aLinesAgeIsReadWhenShown() throws {
        let at = 1_797_852_288_000.0 // 2026-12-21 11:24:48Z
        let first = 1_797_870_000_000.0, later = 1_797_870_420_000.0 // 16:20:00Z, 16:27:00Z
        var records = AgentPaneMetalRecords(harness: "claude")
        let text = AgentPaneMetalReceivedTests.envelope("Which step failed first?", id: "msg_a")
        _ = records.take(["seq": 1, "dir": "mux", "kind": "user_message", "at": at,
                          "msg": AgentPaneMetalAgentTurnsTests.agentMessage(text, msgID: "msg_a")])
        /// The line as a view drawn first at `now` lays it out.
        func fresh(at now: Double) throws -> LaidBlock {
            let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
            document.clock = { now }
            document.setItems(records.items)
            return document.laidBlock(document.firstBlock(ofItem: try #require(document.items.firstIndex { $0.id == "u1" }))).block
        }
        var now = first
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.clock = { now }
        document.setItems(records.items)
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(300)
        viewport.scrollToBottom()
        _ = viewport.frame()
        let index = document.firstBlock(ofItem: try #require(document.items.firstIndex { $0.id == "u1" }))
        let drawn = try #require(document.cachedBlock(index))
        let age = { (block: LaidBlock) in block.glyphs.filter(\.revealsOnHover).map(\.glyph) }
        #expect(!age(drawn).isEmpty)
        // React's label clock wakes at 16:25, the first minute it reads "5 hours ago".
        #expect(drawn.changesAt == 1_797_870_300_000)

        // Before then a frame keeps the layout it has.
        now = first + 60_000
        _ = viewport.frame()
        #expect(document.cachedBlock(index) === drawn)

        now = later
        _ = viewport.frame()
        let shown = try #require(document.cachedBlock(index))
        #expect(shown !== drawn)
        let refreshed = try fresh(at: later)
        #expect(age(shown) == age(refreshed) && age(shown) != age(drawn))
        #expect(viewport.nextChange == shown.changesAt)

        let en = Locale(identifier: "en_US")
        #expect(MacAgentPanePresenter.messageAge(at: at, now: first, locale: en) == "4 hours ago")
        #expect(MacAgentPanePresenter.messageAge(at: at, now: later, locale: en) == "5 hours ago")
        // relativeTime.ts nextMessageAge: the next whole unit on a minute, at least a minute on; a week turns a date.
        #expect(MacAgentPanePresenter.nextMessageAge(at: later - 30_000, now: later) == later + 60_000)
        #expect(MacAgentPanePresenter.nextMessageAge(at: later - 90_000, now: later) == later + 60_000)
        #expect(MacAgentPanePresenter.nextMessageAge(at: later - 26 * 3_600_000, now: later)
            == later - 26 * 3_600_000 + 2 * 86_400_000)
        #expect(MacAgentPanePresenter.nextMessageAge(at: later - 6.5 * 86_400_000, now: later)
            == later - 6.5 * 86_400_000 + 7 * 86_400_000)
    }

    /// `cmux acp send` delivers through acpmux's inbox notice (mta-age on de9b550: React's line read "6 minutes ago"
    /// pointed at, Metal's nothing). Each line, one message's or a group's, is the notice record's time
    /// (laneNoticeBatches.ts `inboxChildren`, `at: row.at`), so each shows its age while pointed at, as React's do, in
    /// React's caption size (mta-anchor on 2b52424: the same words, 7 px wider on Metal).
    @Test func anInboxNoticesLinesShowTheirAge() throws {
        let at = 1_797_877_989_688.0, now = 1_797_878_400_000.0 // 18:33:09Z, pointed at 18:40:00Z
        for (messages, lines) in [(["Which step failed first?"], ["u1"]),
                                  (["Which step failed first?", "And the second?"], ["u1-m0", "u1-m1"])] {
            var records = AgentPaneMetalRecords(harness: "claude")
            for record: [String: Any] in [
                ["seq": 1, "dir": "mux", "kind": "user_message", "at": at, "msg": AgentPaneMetalAgentTurnsTests.inbox(messages)],
                ["seq": 2, "dir": "mux", "kind": "turn_started", "at": at + 1],
                ["seq": 3, "dir": "mux", "kind": "turn_result", "at": at + 100, "msg": ["status": "completed"]],
            ] { _ = records.take(record) }
            if lines.count > 1 { _ = records.toggle("u1") }
            for id in lines {
                let item = try #require(records.items.first { $0.id == id })
                #expect(AgentPaneMetalReceived.isReceived(item) && item.title != MacAgentPaneMarks.hidden)
                let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
                document.clock = { now }
                document.setItems([item])
                let block = document.laidBlock(0).block
                let age = block.glyphs.filter(\.revealsOnHover)
                #expect(!age.isEmpty, "\(id) shows no age")
                // React's `--text-caption`: 11 px ("50 minutes ago" 80 px of ink on both; 87 at Metal's old 12).
                #expect(age.allSatisfy { CTFontGetSize(document.context.fonts.font($0.font)) == 11 })
                #expect(block.changesAt == MacAgentPanePresenter.nextMessageAge(at: at, now: now))
            }
        }
    }
}
