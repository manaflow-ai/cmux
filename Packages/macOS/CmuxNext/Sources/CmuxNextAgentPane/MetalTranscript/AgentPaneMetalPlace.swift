import CmuxMetalTranscriptCore
import Foundation

/// Which Metal item stands for the row React keeps the reader's place by (``AgentPaneScrollAnchor``), so a cold
/// launch opens the Metal side where the React side opens (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`).
///
/// | React row | item |
/// | --- | --- |
/// | `user-<seq>`, `assistant-<seq>` | `u<seq>`, `a<seq>` |
/// | `assistant-<segment>` (a reply acpmux stamped, ``AgentPaneMetalReply``) | `a<segment>` |
/// | `activity-<seq>` (a run of thoughts and calls, by its first record) | the thought `t<seq>` |
/// | `worked-<row>`, `working-<row>` (a turn's fold, by its prompt's row) | the first fold row after that prompt |
/// | a tool call (its `toolCallId`) | `c<toolCallId>` |
/// | anything else (a row React draws itself) | the newest message item at or before the anchor's `seq` |
///
/// By its row the place is exact; by `seq` it can sit the drawn row's height off (verify 9fd0e4ac cold1: 115 px).
nonisolated enum AgentPaneMetalPlace {
    enum Found: Equatable {
        /// The row itself, at this item index.
        case row(Int)
        /// The newest message item at or before the anchor's record.
        case seq(Int)
        /// Its records are not in yet (React reads the page around the place first).
        case notYet
    }

    static func find(_ anchor: AgentPaneScrollAnchor, in items: [TranscriptItem]) -> Found {
        if let index = row(anchor.rowId, in: items) { return .row(index) }
        guard let seq = anchor.seq else { return .notYet }
        let seqs = items.map { item -> Int? in
            guard let first = item.id.first, "uat".contains(first) else { return nil }
            return Int(item.id.dropFirst())
        }
        var best: (index: Int, seq: Int)?
        for (index, own) in seqs.enumerated() {
            guard let own, own <= seq, own >= (best?.seq ?? 0) else { continue }
            best = (index, own)
        }
        // Read once a message at or after the place shows its records are in.
        guard let best, best.seq == seq || seqs.contains(where: { ($0 ?? 0) > seq }) else { return .notYet }
        return .seq(best.index)
    }

    private static func row(_ rowId: String, in items: [TranscriptItem]) -> Int? {
        func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
        for (prefix, mark) in [("user-", "u"), ("assistant-", "a")] where rowId.hasPrefix(prefix) {
            return index(of: mark + rowId.dropFirst(prefix.count))
        }
        for prefix in ["worked-", "working-"] where rowId.hasPrefix(prefix) {
            guard let prompt = row(String(rowId.dropFirst(prefix.count)), in: items) else { return nil }
            // The turn's fold: after its prompt, before the next prompt.
            for at in items.indices.dropFirst(prompt + 1) {
                if items[at].id.hasPrefix("fold-") { return at }
                if items[at].role == .user, !items[at].id.hasPrefix(items[prompt].id + "-") { break }
            }
            return nil
        }
        if rowId.hasPrefix("activity-") { return index(of: "t" + rowId.dropFirst("activity-".count)) }
        return index(of: "c" + rowId)
    }
}
