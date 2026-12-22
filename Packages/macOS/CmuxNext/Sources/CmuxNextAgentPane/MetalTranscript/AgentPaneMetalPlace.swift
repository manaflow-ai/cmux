import CmuxMetalTranscript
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
/// | `worked-<row>`, `working-<row>` (a turn's fold, by its prompt's row) | the first fold row after that prompt; over a message's line, the fold above it |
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

    /// A decided place, held through the half's size changes until the reader moves the view: a launch decides it in
    /// the layout pass that first places the half, and the window can still change the pane's size before it settles,
    /// while React places the reader at the size its page opens at. Decided at a size taller than the chat, the place
    /// clamped to the top and stayed there once the half shrank (verify cc23b5d: Metal at offset 0 of 900, its first
    /// prompt on top, React at the kept fold `worked-user-41` by the end).
    struct Held {
        /// The item at the view's top and how far into it.
        let item: String
        let within: Double
        /// The viewport's reader moves when it was decided (``TranscriptViewport/readerMoves``).
        let moves: Int

        init(item: String, within: Double, viewport: TranscriptViewport) {
            self.item = item; self.within = within; moves = viewport.readerMoves
        }

        /// Puts the reader back on the held item at the viewport's size now; false once the reader moved or the item
        /// went (the place is let go).
        func restore(in viewport: TranscriptViewport) -> Bool {
            let document = viewport.document
            guard viewport.readerMoves == moves, let index = document.items.firstIndex(where: { $0.id == item }) else {
                return false
            }
            viewport.setTop(item: index, within: within)
            return true
        }
    }

    static func find(_ anchor: AgentPaneScrollAnchor, in items: [TranscriptItem]) -> Found {
        if let index = row(anchor.rowId, in: items) { return .row(index) }
        guard let seq = anchor.seq else { return .notYet }
        let seqs = items.map(Self.seq)
        var best: (index: Int, seq: Int)?
        for (index, own) in seqs.enumerated() {
            guard let own, own <= seq, own >= (best?.seq ?? 0) else { continue }
            best = (index, own)
        }
        // Read once a message at or after the place shows its records are in.
        guard let best, best.seq == seq || seqs.contains(where: { ($0 ?? 0) > seq }) else { return .notYet }
        return .seq(best.index)
    }

    /// Where the reader is in `viewport`, as React keeps it (the table above, the other way): the nearest row at or above
    /// the view's top that both sides have (a message, a thought, a call), the distance from its top, and the nearest
    /// record at or above it (React's `withRecord`). Nil in an empty chat or over its first such row. `estimated`: without
    /// laying out what is above the view (``TranscriptViewport/depth(below:estimated:)``).
    static func anchor(in viewport: TranscriptViewport, estimated: Bool = false) -> AgentPaneScrollAnchor? {
        let document = viewport.document, items = document.items
        guard document.blockCount > 0 else { return nil }
        let above = stride(from: Int(document.blocks[viewport.anchorBlock].item), through: 0, by: -1)
        for index in above {
            guard let row = reactRow(items[index]) else { continue }
            let seq = stride(from: index, through: 0, by: -1).lazy.compactMap { self.seq(items[$0]) }.first
            return AgentPaneScrollAnchor(rowId: row, offset: viewport.depth(below: index, estimated: estimated), seq: seq)
        }
        return nil
    }

    /// The React row an item stands for; nil for a row only Metal has (a fold, an action row, a card) or one not shown.
    private static func reactRow(_ item: TranscriptItem) -> String? {
        guard item.title != MacAgentPaneMarks.hidden else { return nil }
        let key = String(item.id.dropFirst())
        switch item.id.first {
        case "u": return item.role == .user && Int(key) != nil ? "user-" + key : nil
        case "a": return "assistant-" + key
        case "t": return Int(key) != nil ? "activity-" + key : nil
        case "c": return key
        default: return nil
        }
    }

    /// The record an item was made by, when its id says (`u12`, `a14`, `t13`).
    private static func seq(_ item: TranscriptItem) -> Int? {
        guard let first = item.id.first, "uat".contains(first) else { return nil }
        return Int(item.id.dropFirst())
    }

    private static func row(_ rowId: String, in items: [TranscriptItem]) -> Int? {
        func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
        for (prefix, mark) in [("user-", "u"), ("assistant-", "a")] where rowId.hasPrefix(prefix) {
            return index(of: mark + rowId.dropFirst(prefix.count))
        }
        for prefix in ["worked-", "working-"] where rowId.hasPrefix(prefix) {
            guard let prompt = row(String(rowId.dropFirst(prefix.count)), in: items) else { return nil }
            // A turn another agent's message started has no bubble: its fold stands over the message's line, its first
            // work (verify cc23b5d: `worked-user-41` is the "Failed after 0s" over "cli Which step failed first?";
            // looked for below the line, the next turn's fold was taken).
            if items[prompt].role != .user, prompt > 0, items[prompt - 1].id.hasPrefix("fold-") { return prompt - 1 }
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
