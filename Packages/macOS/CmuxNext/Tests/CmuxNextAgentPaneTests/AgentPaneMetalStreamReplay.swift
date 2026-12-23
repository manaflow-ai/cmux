import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation

/// A chat's saved records through the Metal side as the app takes them (``AgentPaneMetalFeed``), into a laid-out
/// document: live, one record a frame as the transport handed them while the reply streamed, laid out after each as
/// the frames drew; or cold, one page of them as a relaunch reads the kept tail.
///
/// The fixture (`Tests/Fixtures/MetalTranscript/steered-stream.json`) is an invented chat that covers what broke in
/// dogfood on 534fcb5: an answer streams, the person sends a message into it mid-sentence (a steer, then its read), the
/// answer's last words come after the read, then a reply, then shell calls whose commands are multi-line heredocs, some
/// failed.
struct AgentPaneMetalStreamReplay {
    /// One drawn block: its item, its top in the document and its laid-out block.
    struct Placed {
        let item: TranscriptItem
        let top: Double
        let laid: LaidBlock
    }

    static let records: [[String: Any]] = {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/MetalTranscript/steered-stream.json")
        let data = (try? Data(contentsOf: fixture)) ?? Data()
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return object?["events"] as? [[String: Any]] ?? []
    }()

    static var session: String { records.first?["sessionId"] as? String ?? "" }

    /// The record of `kind` whose `msg` has `key` equal to `value`, else the first of `kind`.
    static func record(_ kind: String, _ key: String? = nil, _ value: Any? = nil) -> [String: Any]? {
        records.first { record in
            guard record["kind"] as? String == kind else { return false }
            guard let key else { return true }
            return "\((record["msg"] as? [String: Any])?[key] ?? "")" == "\(value ?? "")"
        }
    }

    /// The fixture's turn ended as a live chat ends it: the agent's final reply, then acpmux's `turn_result`, 5 s
    /// after the last record. The final reply's words, and the end's time (ms).
    static func ended() -> (records: [[String: Any]], final: String, end: Double) {
        let last = records.last ?? [:]
        let seq = last["seq"] as? Int ?? 0, at = last["at"] as? Double ?? 0
        let turn = (record("turn_started")?["msg"] as? [String: Any])?["turnId"] as? String ?? ""
        let words = "The chart is in charts/Honeybee Visits: noon is the busiest hour."
        let chunk: [String: Any] = [
            "seq": seq + 1, "at": at + 1000, "dir": "in", "kind": "agent_message_chunk", "sessionId": session,
            "msg": ["jsonrpc": "2.0", "method": "session/update", "params": [
                "_meta": ["acpmux": ["segment": turn + ".seg.4"]],
                "update": ["sessionUpdate": "agent_message_chunk", "messageId": "msg-done",
                           "content": ["type": "text", "text": words]],
            ] as [String: Any]] as [String: Any],
        ]
        let result: [String: Any] = [
            "seq": seq + 2, "at": at + 5000, "dir": "mux", "kind": "turn_result", "sessionId": session,
            "msg": ["status": "completed", "stopReason": "end_turn", "promptId": "p-bees", "turnId": turn],
        ]
        return (records + [chunk, result], words, at + 5000)
    }

    /// The changes the feed applied, read once it settled.
    nonisolated final class Applied: @unchecked Sendable {
        private let lock = NSLock()
        private var changes: [AgentPaneMetalFeed.Change] = []
        func add(_ change: AgentPaneMetalFeed.Change) { lock.withLock { changes.append(change) } }
        func take() -> [AgentPaneMetalFeed.Change] { lock.withLock { defer { changes = [] }; return changes } }
    }

    static func frame(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    /// The document the Metal half draws for `records`, at `width` (the right half of a pane about 920 wide).
    /// `live`: each record is its own `_acpmux/event` frame, and every block is laid out after each, as frames draw
    /// while the reply streams; else one `_acpmux/events` page.
    static func document(_ records: [[String: Any]] = records, live: Bool, width: CGFloat = 462) async throws
        -> TranscriptDocument {
        let applied = Applied()
        let feed = AgentPaneMetalFeed { change, _ in applied.add(change) }
        let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
        document.clock = { 1_797_894_000_000 }
        let frames = live
            ? try records.map { try frame(["jsonrpc": "2.0", "method": "_acpmux/event", "params": $0]) }
            : [try frame(["id": 1, "jsonrpc": "2.0", "result": ["events": records]])]
        for frame in frames {
            feed.take([frame], session: session, harness: "codex")
            await feed.settled()
            for change in applied.take() { apply(change, to: document) }
            if live { layOut(document) }
        }
        layOut(document)
        return document
    }

    /// As ``AgentPaneMetalSide`` applies a change to its view.
    static func apply(_ change: AgentPaneMetalFeed.Change, to document: TranscriptDocument) {
        switch change {
        case .reset(let items, _): document.setItems(items)
        case .ops(let ops, _):
            for op in ops {
                switch op {
                case .append(let item): document.append([item])
                case .appendText(let bytes): document.appendText(bytes)
                case .replace(let index, let item): document.replaceItem(at: index, with: item)
                case .splice(let range, let items): document.splice(range, with: items)
                case .text(let index, let bytes): document.appendText(bytes, toItem: index)
                case .leaves(let index, let change): _ = document.replaceLeaves(ofItem: index, change.range, with: change.text)
                case .image, .ink, .rebuild: break
                }
            }
        }
    }

    static func layOut(_ document: TranscriptDocument) {
        for index in 0..<document.blockCount { _ = document.laidBlock(index) }
    }

    /// Every block that draws something, top to bottom.
    static func placed(_ document: TranscriptDocument) -> [Placed] {
        (0..<document.blockCount).compactMap { index in
            let laid = document.laidBlock(index).block
            guard laid.height > 0 || !laid.lines.isEmpty else { return nil }
            let item = document.items[Int(document.blocks[index].item)]
            return Placed(item: item, top: document.top(of: index), laid: laid)
        }
    }

    /// How far a line of `laid`'s text sits outside its own box, `0...height`, by its baseline: blocks stack at their
    /// heights, so a line past its block's height draws over the next block's (as `LaidBlock.textOverflow`, the DEBUG
    /// check, reads it).
    static func overflow(_ laid: LaidBlock) -> CGFloat {
        laid.lines.reduce(0) { max($0, -$1.origin.y, $1.origin.y - laid.height) }
    }

    /// The drawn rows as text, one a block, for a failure's message.
    static func dump(_ placed: [Placed]) -> String {
        placed.map { "\($0.item.id) top \(Int($0.top)) h \(Int($0.laid.height)): \($0.laid.text.prefix(70))" }
            .joined(separator: "\n")
    }
}
