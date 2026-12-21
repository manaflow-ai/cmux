import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The Metal side's cold launch at the record boundary: the place React keeps (`agent-scroll-anchors.json`) as a Metal
/// item, and the reader's place holding while older records page in above it (verify 9fd0e4ac cold1 and cold2).
@Suite("Metal transcript place")
struct AgentPaneMetalPlaceTests {
    /// A finished turn of five records from `seq`: prompt, turn start, a read, a reply, the turn's end.
    static func turn(_ seq: Int) -> [[String: Any]] {
        let at = Double(seq) * 1000
        func update(_ update: [String: Any]) -> [String: Any] { ["params": ["update": update] as [String: Any]] }
        return [
            ["seq": seq, "dir": "mux", "kind": "user_message", "at": at, "msg": ["text": "Prompt \(seq)"]],
            ["seq": seq + 1, "dir": "mux", "kind": "turn_started", "at": at + 1],
            ["seq": seq + 2, "dir": "agent", "kind": "session_update", "at": at + 2,
             "msg": update(["sessionUpdate": "tool_call", "toolCallId": "call-\(seq)", "kind": "read", "status": "completed",
                            "title": "Read notes.md"])],
            ["seq": seq + 3, "dir": "agent", "kind": "session_update", "at": at + 3,
             "msg": update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Reply \(seq)."]])],
            ["seq": seq + 4, "dir": "mux", "kind": "turn_result", "at": at + 4, "msg": ["status": "completed", "durationMs": 2000.0]],
        ]
    }

    /// Every record in seq order as one mapping, as the feed rebuilds after a page of older records.
    static func items(_ records: [[String: Any]]) -> [TranscriptItem] {
        var mapping = AgentPaneMetalRecords()
        for record in records.sorted(by: { ($0["seq"] as? Int ?? 0) < ($1["seq"] as? Int ?? 0) }) { _ = mapping.take(record) }
        return mapping.items
    }

    @Test func reactRowsMapToTheirOwnItems() throws {
        let items = Self.items([1, 6, 11].flatMap(Self.turn))
        let prompt = try #require(items.firstIndex { $0.id == "u6" })
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "user-6", offset: 0, seq: 6), in: items) == .row(prompt))
        // A turn's fold is React's own row, by its prompt: the fold after that prompt, not the row above it by seq.
        let fold = try #require(items.indices.first { $0 > prompt && items[$0].id.hasPrefix("fold-") })
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "worked-user-6", offset: 0, seq: 6), in: items) == .row(fold))
        let call = try #require(items.firstIndex { $0.id == "ccall-11" })
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "call-11", offset: 0, seq: 13), in: items) == .row(call))
        // A row Metal does not have: the newest message at or before its record, once a newer one shows it is read.
        let reply = try #require(items.firstIndex { $0.id == "a9" })
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "concluding-user-6", offset: 0, seq: 10), in: items) == .seq(reply))
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "concluding-user-40", offset: 0, seq: 40), in: items) == .notYet)
    }

    /// A turn another agent's message started has no bubble: React draws its fold over the message's line and names
    /// it by that line (`worked-user-<seq>`), so the kept place is that fold, not the next turn's below the line
    /// (verify cc23b5d: `worked-user-41`, the "Failed after 0s" over "cli Which step failed first?").
    @Test func aMessageTurnsFoldIsTheOneOverItsLine() throws {
        let turns = AgentPaneMetalAgentTurnsTests.self
        let items = turns.turns([["text": "Hello"], turns.inbox(["Which step failed first?"]), turns.inbox(["One", "Two"])]).items
        let line = try #require(items.firstIndex { $0.id == "u4" })
        #expect(items[line - 1].id.hasPrefix("fold-"))
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "worked-user-4", offset: 0, seq: 4), in: items) == .row(line - 1))
        // A person's prompt keeps its fold under it.
        let hello = try #require(items.firstIndex { $0.id == "u1" })
        let fold = try #require(items.indices.first { $0 > hello && items[$0].id.hasPrefix("fold-") })
        #expect(AgentPaneMetalPlace.find(AgentPaneScrollAnchor(rowId: "worked-user-1", offset: 0, seq: 1), in: items) == .row(fold))
    }

    /// A Claude chat's reply rows are named by the segment acpmux stamps on their chunks (`params._meta`), and the place
    /// React keeps is that name (`assistant-01a2944a-….2`, cold-real on cmux23): Metal's item has it, so the place is
    /// found by its row, not by the record before it (verify on 7ca739a: pk-code restored by `seq`, lower than React).
    @Test func aStampedReplyIsFoundByItsRow() throws {
        let segment = "01a2944a-4952-748c-a1d0-9b99bda7a7f0.1a2944a4957.2"
        let first = String(segment.dropLast()) + "1"
        func chunk(_ seq: Int, _ text: String, segment: String?) -> [String: Any] {
            let update: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]
            var params: [String: Any] = ["update": update]
            if let segment { params["_meta"] = ["acpmux": ["seq": seq, "segment": segment] as [String: Any]] }
            return ["seq": seq, "dir": "in", "kind": "agent_message_chunk", "at": Double(seq), "msg": ["params": params]]
        }
        let records: [[String: Any]] = [
            ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1.0, "msg": ["text": "Lay out the atlas"]],
            ["seq": 2, "dir": "mux", "kind": "turn_started", "at": 2.0],
            chunk(3, "First run. ", segment: first),
            chunk(4, "Second run starts", segment: segment),
            chunk(5, " and goes on.", segment: segment),
            ["seq": 7, "dir": "mux", "kind": "turn_result", "at": 9.0, "msg": ["status": "completed"]],
        ]
        let items = Self.items(records)
        // Each segment is its own item, as React starts a row per segment; the chunks of one stream into it.
        let reply = try #require(items.firstIndex { $0.id == "a" + segment })
        #expect(String(decoding: items[reply].text, as: UTF8.self) == "Second run starts and goes on.")
        #expect(items.contains { $0.id == "a" + first })
        let kept = AgentPaneScrollAnchor(rowId: "assistant-" + segment, offset: 40, seq: 4)
        #expect(AgentPaneMetalPlace.find(kept, in: items) == .row(reply))
        // The same segment again after another item is a new row named by its seq (React: the name is taken).
        #expect(AgentPaneMetalReply.id(chunk(8, "x", segment: segment), seq: "8", items: items) == "a8")
        // Text between turns (`-.`) is keyed with its message id (replyRowKey.ts).
        var between = chunk(9, "y", segment: "-.1a2.3")
        between["msg"] = ["params": ["_meta": ["acpmux": ["segment": "-.1a2.3"]],
                                     "update": ["sessionUpdate": "agent_message_chunk", "messageId": "m1"]] as [String: Any]]
        #expect(AgentPaneMetalReply.key(between) == "-.1a2.3~m1")
    }

    /// The newer page holding the reader's row comes first, then the older rows above it: the row at the top of the
    /// view and how far into it the reader is stay the same (fold ids by the turn's end record, not their index:
    /// `fold-<index>` named an older turn's fold once older rows came in, and the reader jumped to it).
    @Test func olderRowsAboveKeepTheReadersRow() throws {
        let newer = [16, 21, 26].flatMap(Self.turn), older = [1, 6, 11].flatMap(Self.turn)
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        let viewport = TranscriptViewport(document: document)
        func layOut() { for block in 0..<document.blockCount { _ = document.laidBlock(block) } }
        document.setItems(Self.items(newer))
        layOut()
        viewport.setHeight(300)
        let fold = try #require(document.items.indices.first { document.items[$0].id.hasPrefix("fold-") && $0 > 0 })
        let top = document.top(of: document.firstBlock(ofItem: fold))
        viewport.setOffset(top + 1, byReader: true)
        /// The item at the view's top, the prompt above it, and the reader's depth into the item.
        func reading() -> (id: String, prompt: String?, within: Double) {
            let item = Int(document.blocks[viewport.anchorBlock].item)
            let prompt = document.items[..<item].last { $0.role == .user }?.id
            return (document.items[item].id, prompt, viewport.offset - document.top(of: document.firstBlock(ofItem: item)))
        }
        let before = reading()
        #expect(before.prompt == "u16")
        let anchor = viewport.readingAnchor
        document.setItems(Self.items(older + newer))
        layOut()
        viewport.restore(anchor)
        let after = reading()
        #expect(after.id == before.id)
        #expect(after.prompt == before.prompt)
        #expect(abs(after.within - before.within) < 0.01)
        #expect(viewport.offset > top + 1)
    }
}
