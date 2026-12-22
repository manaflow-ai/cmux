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
            viewport.followsBottom = false
            viewport.setOffset(document.top(of: document.firstBlock(ofItem: index)) + within, byReader: false)
            return true
        }
    }

    /// Where the reader is among the records path's rows, to put them back on the same record's row once the page's rows
    /// take their place (``AgentPaneMetalPageRows``): the item at the view's top and those above it, by the page's ids, each
    /// with how far its top is from the view's. nil for a reader at the bottom, who stays there.
    struct Reader {
        private let marks: [(id: String, top: Double)]

        init?(_ viewport: TranscriptViewport) {
            let document = viewport.document
            guard !viewport.followsBottom, document.blockCount > 0 else { return nil }
            let top = Int(document.blocks[viewport.anchorBlock].item)
            marks = stride(from: top, through: max(0, top - 40), by: -1).map { index in
                (AgentPaneMetalPlace.pageRow(document.items[index].id),
                 document.top(of: document.firstBlock(ofItem: index)) - viewport.offset)
            }
        }

        func restore(among items: [TranscriptItem], in viewport: TranscriptViewport) {
            let places = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard let mark = marks.first(where: { places[$0.id] != nil }), let index = places[mark.id] else { return }
            let document = viewport.document
            viewport.followsBottom = false
            viewport.setOffset(document.top(of: document.firstBlock(ofItem: index)) - mark.top, byReader: false)
        }
    }

    /// The page's row for a records path item (the table above, the other way).
    static func pageRow(_ item: String) -> String {
        for (mark, prefix) in [("u", "user-"), ("a", "assistant-"), ("t", "activity-")] where item.hasPrefix(mark) {
            let rest = item.dropFirst()
            if rest.first?.isNumber == true { return prefix + rest }
        }
        return item.hasPrefix("c") ? String(item.dropFirst()) : item
    }

    static func find(_ anchor: AgentPaneScrollAnchor, in items: [TranscriptItem]) -> Found {
        // The page's own rows (``AgentPaneMetalRowSource/page``) are by the ids React keeps places by.
        if let index = items.firstIndex(where: { $0.id == anchor.rowId }) { return .row(index) }
        if let index = row(anchor.rowId, in: items) { return .row(index) }
        guard let seq = anchor.seq else { return .notYet }
        let seqs = items.map { item -> Int? in
            for prefix in ["user-", "assistant-"] where item.id.hasPrefix(prefix) { return Int(item.id.dropFirst(prefix.count)) }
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
