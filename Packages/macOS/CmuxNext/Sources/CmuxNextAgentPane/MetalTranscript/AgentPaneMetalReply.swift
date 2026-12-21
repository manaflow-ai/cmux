import CmuxMetalTranscriptCore
import Foundation

/// A reply's item named as React names its row, so the place React keeps (`assistant-<key>`) is the Metal item
/// `a<key>` (``AgentPaneMetalPlace``). React (direct.ts) names a reply's row by the segment acpmux stamped on its
/// chunks (`params._meta.acpmux.segment`, hub/stream.rs), with its message id after `~` when the segment is of text
/// between turns (`-.`, replyRowKey.ts), and by its first chunk's seq when there is none or a row has that name.
/// Metal named every reply by its first chunk's seq, so a Claude chat's kept place (`assistant-01a2944a-….2`) was
/// never found by its row and fell back to the record before it (verify on 7ca739a: pk-code came back lower).
nonisolated enum AgentPaneMetalReply {
    /// The segment stamped on chunk `record` (its params' `_meta`, else its update's).
    static func segment(_ record: [String: Any]) -> String? {
        let params = (record["msg"] as? [String: Any])?["params"] as? [String: Any]
        let update = params?["update"] as? [String: Any]
        for meta in [params?["_meta"], update?["_meta"]] {
            guard let segment = ((meta as? [String: Any])?["acpmux"] as? [String: Any])?["segment"] as? String,
                  !segment.isEmpty, segment.count <= 200 else { continue }
            return segment
        }
        return nil
    }

    /// React's row key for chunk `record` (replyRowKey.ts), nil without a segment.
    static func key(_ record: [String: Any]) -> String? {
        guard let segment = segment(record) else { return nil }
        let update = ((record["msg"] as? [String: Any])?["params"] as? [String: Any])?["update"] as? [String: Any]
        guard segment.hasPrefix("-."), let message = update?["messageId"] as? String, !message.isEmpty else { return segment }
        return segment + "~" + message
    }

    /// The id a reply that starts at chunk `record` takes: `a<key>`, else (no segment, or an item already has that
    /// name) `a<seq>`.
    static func id(_ record: [String: Any], seq: String, items: [TranscriptItem]) -> String {
        guard let key = key(record), !items.contains(where: { $0.id == "a" + key }) else { return "a" + seq }
        return "a" + key
    }

    /// The chunk's update with its record's segment on it, where ``AgentPaneMetalRecords`` reads it to start a new
    /// reply item where React starts a new row.
    static func stamped(_ update: [String: Any]?, _ record: [String: Any]) -> [String: Any]? {
        guard var update, let segment = segment(record) else { return update }
        var meta = update["_meta"] as? [String: Any] ?? [:]
        var acpmux = meta["acpmux"] as? [String: Any] ?? [:]
        acpmux["segment"] = segment
        meta["acpmux"] = acpmux
        update["_meta"] = meta
        return update
    }
}
