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
///
/// The table is for the records path's items. The page's own rows (``AgentPaneMetalRowSource/page``) say which row and
/// record each stands for (``Row``), so there a place is React's as it is.
nonisolated enum AgentPaneMetalPlace {
    /// The transcript row an item draws, or a line of, and the record that row was made by.
    struct Row: Equatable, Sendable {
        var row: String
        var seq: Int?
    }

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

    /// Where the reader is among the records path's rows, to put them back on the same record's row once the page's rows
    /// take their place (``AgentPaneMetalPageRows``): the item at the view's top and those above it, by the page's ids, each
    /// with how far its top is from the view's. nil for a reader at the bottom, who stays there.
    struct Reader {
        private let marks: [(row: String, top: Double)]

        init?(_ viewport: TranscriptViewport) {
            let document = viewport.document
            guard !viewport.followsBottom, document.blockCount > 0 else { return nil }
            let top = Int(document.blocks[viewport.anchorBlock].item)
            marks = stride(from: top, through: max(0, top - 40), by: -1).compactMap { index in
                AgentPaneMetalPlace.reactRow(document.items[index]).map {
                    ($0, document.top(of: document.firstBlock(ofItem: index)) - viewport.offset)
                }
            }
        }

        /// `rows`: what each of the page's `items` draws. A call is a line of its run's row there, by its own name.
        /// False when it has none of them.
        func restore(among items: [TranscriptItem], rows: [String: Row], in viewport: TranscriptViewport) -> Bool {
            let wanted = Set(marks.map(\.row))
            var places: [String: Int] = [:]
            for (index, item) in items.enumerated() {
                let call = item.id.hasPrefix("row:") ? String(item.id.dropFirst("row:".count)) : item.id
                for name in [call, rows[item.id]?.row ?? call] where wanted.contains(name) && places[name] == nil { places[name] = index }
            }
            guard let mark = marks.first(where: { places[$0.row] != nil }), let index = places[mark.row] else { return false }
            let document = viewport.document
            viewport.followsBottom = false
            viewport.setOffset(document.top(of: document.firstBlock(ofItem: index)) - mark.top, byReader: false)
            return true
        }
    }

    /// `rows`: what each of the page's own rows draws, by its id; empty for the records path's items.
    static func find(_ anchor: AgentPaneScrollAnchor, in items: [TranscriptItem], rows: [String: Row] = [:]) -> Found {
        guard rows.isEmpty else { return find(anchor, among: items.map { rows[$0.id] }) }
        return row(anchor.rowId, in: items).map { .row($0) } ?? find(anchor.seq, among: items.map(seq))
    }

    /// Among the page's rows, by what each stands for.
    static func find(_ anchor: AgentPaneScrollAnchor, among rows: [Row?]) -> Found {
        rows.firstIndex { $0?.row == anchor.rowId }.map { .row($0) } ?? find(anchor.seq, among: rows.map { $0?.seq })
    }

    private static func find(_ seq: Int?, among seqs: [Int?]) -> Found {
        guard let seq else { return .notYet }
        var best: (index: Int, seq: Int)?
        for (index, own) in seqs.enumerated() {
            // The first line of a row that draws several: the distance is from its top.
            guard let own, own <= seq, own > (best?.seq ?? -1) else { continue }
            best = (index, own)
        }
        // Read once a message at or after the place shows its records are in.
        guard let best, best.seq == seq || seqs.contains(where: { ($0 ?? 0) > seq }) else { return .notYet }
        return .seq(best.index)
    }

    /// Where the reader is in `viewport`, as React keeps it (the table above, the other way): the nearest row at or above
    /// the view's top that both sides have (a message, a thought, a call), the distance from its top, and the nearest
    /// record at or above it (React's `withRecord`). Nil in an empty chat or over its first such row. `estimated`: without
    /// laying out what is above the view (``TranscriptViewport/depth(below:estimated:)``). `rows`: as in ``find(_:in:rows:)``.
    static func anchor(in viewport: TranscriptViewport, rows: [String: Row] = [:], estimated: Bool = false) -> AgentPaneScrollAnchor? {
        let document = viewport.document, items = document.items
        guard document.blockCount > 0 else { return nil }
        let above = stride(from: Int(document.blocks[viewport.anchorBlock].item), through: 0, by: -1)
        for index in above {
            guard let row = rows.isEmpty ? reactRow(items[index]) : rows[items[index].id]?.row else { continue }
            var first = index
            while first > 0, rows[items[first - 1].id]?.row == row { first -= 1 }
            let seq = stride(from: first, through: 0, by: -1).lazy
                .compactMap { rows.isEmpty ? self.seq(items[$0]) : rows[items[$0].id]?.seq }.first
            return AgentPaneScrollAnchor(rowId: row, offset: viewport.depth(below: first, estimated: estimated), seq: seq)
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
