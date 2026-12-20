import CmuxMetalTranscriptCore
import CmuxNextCompat
import Foundation

/// Reads the frames the transport hands the React page (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`) for one chat's
/// records, on its own queue, and turns them into Metal transcript changes for the main actor. The page asks acpmux
/// for what it shows (`_acpmux/attach`, `_acpmux/events` pages, then live `_acpmux/event`, `_acpmux/chunk` and
/// `session/update`), so the Metal view draws the same records with no connection of its own.
///
/// A record older than the newest one held (a history page read after live records, or scroll-back) rebuilds the
/// items from every record held, in seq order.
nonisolated final class AgentPaneMetalFeed: @unchecked Sendable {
    enum Change: Sendable {
        case ops([AgentPaneMetalRecords.Op])
        case reset([TranscriptItem], images: [(String, String)])
    }

    private let queue = DispatchQueue(label: "com.cmuxterm.app.next.agent-pane.metal-feed", qos: .userInitiated)
    private let apply: @Sendable (Change) -> Void
    // Queue-confined state.
    private var session: String?
    private var records: [Int: [String: Any]] = [:]
    private var newest = 0
    private var model = AgentPaneMetalRecords()
    /// `_acpmux/chunk` refs (acpmux chunk_deltas.rs): the whole chunk record each one repeats, and its seq and time.
    private var templates: [Int: [String: Any]] = [:]

    init(apply: @escaping @Sendable (Change) -> Void) { self.apply = apply }

    /// The newest seq taken (an injected record goes after it, ``AgentPaneMetalInject``).
    var newestSeq: Int { queue.blockingSync { newest } }

    func take(_ frames: [String], session: String?) {
        queue.async { [self] in
            if session != self.session { reset(session) }
            var ops: [AgentPaneMetalRecords.Op] = []
            var rebuild = false
            for frame in frames {
                for record in frameRecords(frame) where (record["sessionId"] as? String).map({ $0 == session }) ?? true {
                    guard let seq = record["seq"] as? Int, records[seq] == nil else { continue }
                    records[seq] = record
                    if seq > newest, !rebuild {
                        newest = seq
                        let taken = model.take(record)
                        if taken.contains(where: { if case .rebuild = $0 { true } else { false } }) { rebuild = true }
                        ops += taken
                    } else {
                        newest = max(newest, seq)
                        rebuild = true
                    }
                }
            }
            if rebuild {
                model = AgentPaneMetalRecords()
                var images: [(String, String)] = []
                for seq in records.keys.sorted() {
                    for case .image(let id, let data) in model.take(records[seq]!) { images.append((id, data)) }
                }
                apply(.reset(model.items, images: images))
            } else if !ops.isEmpty {
                apply(.ops(ops))
            }
        }
    }

    private func reset(_ session: String?) {
        self.session = session
        records = [:]
        templates = [:]
        newest = 0
        model = AgentPaneMetalRecords()
        apply(.reset([], images: []))
    }

    /// The session records one page frame carries.
    private func frameRecords(_ frame: String) -> [[String: Any]] {
        guard frame.contains("\"seq\""),
              let object = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any] else { return [] }
        let params = object["params"] as? [String: Any] ?? [:]
        switch object["method"] as? String {
        case "_acpmux/event":
            var record = params
            if let ref = record.removeValue(forKey: "chunkRef") as? Int { templates[ref] = record }
            return [record]
        case "_acpmux/chunk":
            guard let ref = params["ref"] as? Int, var record = templates[ref], let seq = params["seq"] as? Int,
                  let text = params["text"] as? String else { return [] }
            record["seq"] = seq
            var msg = record["msg"] as? [String: Any] ?? [:]
            var inner = msg["params"] as? [String: Any] ?? [:]
            var update = inner["update"] as? [String: Any] ?? [:]
            var content = update["content"] as? [String: Any] ?? [:]
            content["text"] = text
            update["content"] = content
            inner["update"] = update
            msg["params"] = inner
            record["msg"] = msg
            templates[ref] = record
            return [record]
        case "session/update":
            let meta = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            guard let seq = meta?["seq"] as? Int, let update = params["update"] as? [String: Any] else { return [] }
            return [["sessionId": params["sessionId"] ?? NSNull(), "seq": seq, "dir": "in",
                     "kind": update["sessionUpdate"] ?? "", "msg": ["method": "session/update", "params": ["update": update]] as [String: Any]]]
        case nil:
            // A reply to the page's `_acpmux/events` or `_acpmux/attach`: a page of the chat's records.
            let result = object["result"] as? [String: Any]
            return result?["events"] as? [[String: Any]] ?? []
        default:
            return []
        }
    }
}
