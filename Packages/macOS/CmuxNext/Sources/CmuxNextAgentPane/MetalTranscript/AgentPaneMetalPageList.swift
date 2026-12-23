import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The app's copy of the page's list of drawn rows, and what each post of the page's changes in the view
/// (``AgentPaneMetalPageItem``). A row's item depends on the row over it (its room), so the row under an edit is made again
/// when what it stands under changed.
nonisolated struct AgentPaneMetalPageList {
    typealias Row = AgentPaneMetalPageRow
    typealias Op = AgentPaneMetalRecords.Op

    /// What a post did to the list.
    enum Taken {
        /// More of the change follows: nothing to draw yet.
        case waits
        /// The view's changes, and the rows that came with them.
        case ops([Op], rows: [Row])
        /// The post does not follow the last one: the page sends its whole list again.
        case lost
    }

    /// The chat it is of (``AgentPaneMetalPageBatch/s``).
    private(set) var session = ""
    /// The page's number for it; 0 for the rows kept from the chat's last opening.
    private(set) var number = 0
    private(set) var rows: [Row] = []
    /// The rows whose Wrap lines the reader flipped, across the page's lists: a message's with the places its flipped code
    /// cards' fences open at, or their leaves.
    var wrapped: [String: Set<Int>] = [:]
    /// The searches and outputs whose Show all the reader pressed, while the page has their rows.
    private var unfolded: Set<String> = []
    /// The outputs whose Raw the reader pressed, as long.
    private var asCame: Set<String> = []
    private var next = 0
    private var parts: [AgentPaneMetalPageBatch.Op] = []
    /// The colours the page read, for the rows it sends again and the chats it opens next.
    private let inks: AgentPaneMetalPageInks
    /// The picture each row was last drawn with, by the length of its data: the same one is not decoded twice.
    private var pictures: [String: Int] = [:]

    init(session: String = "", rows: [Row] = [], inks: AgentPaneMetalPageInks = AgentPaneMetalPageInks()) {
        self.session = session; self.rows = rows; self.inks = inks
    }

    /// Whether it has a row to draw: a new list of the page's starts with none.
    var draws: Bool { rows.contains { $0.k != .end } }

    // MARK: The page's posts

    mutating func take(_ batch: AgentPaneMetalPageBatch) -> Taken {
        if batch.g != number || batch.s != session {
            guard batch.n == 0 else { return .lost }
            let (wrapped, unfolded, asCame) = (wrapped, unfolded, asCame)
            self = Self(session: batch.s, inks: inks)
            (number, self.wrapped, self.unfolded, self.asCame) = (batch.g, wrapped, unfolded, asCame)
        }
        guard batch.n == next else { return .lost }
        next += 1
        parts += batch.ops
        guard batch.part != true else { return .waits }
        let all = parts
        parts = []
        var ops: [Op] = []
        for op in all {
            guard apply(op, into: &ops) else { return .lost }
        }
        guard rows.count == batch.count else { return .lost }
        for answer in batch.ink ?? [] {
            guard let index = rows.firstIndex(where: { $0.id == answer.id }), let ink = inks.take(answer, for: rows[index]) else { continue }
            ops.append(.ink(index, card: answer.at.isEmpty || rows[index].k == .found ? nil : answer.at, ink))
        }
        return .ops(ops, rows: all.flatMap { $0.rows ?? [] })
    }

    private mutating func apply(_ op: AgentPaneMetalPageBatch.Op, into ops: inout [Op]) -> Bool {
        switch op.op {
        case .splice:
            let end = op.at + (op.remove ?? 0), new = op.rows ?? []
            guard op.at >= 0, end <= rows.count, end >= op.at else { return false }
            let next = drawn(from: end), stood = next.map(under), over = offering(over: op.at), words = waiting(from: end)
            // Closed and opened again, a search shows its first rows again and an output its end, or its Markdown, as in the page.
            if !unfolded.isEmpty || !asCame.isEmpty {
                let gone = Set(rows[op.at..<end].lazy.map(\.id)).subtracting(new.lazy.filter(\.isOpened).map(\.id))
                unfolded.subtract(gone)
                asCame.subtract(gone)
            }
            rows.replaceSubrange(op.at..<end, with: new)
            // The row under the edit is drawn again with it when what it stands under changed, past footers that take no line.
            let last = op.at + new.count, below = next.map { $0 + last - end }
            let more = below.map { under($0) != stood ? $0 + 1 - last : 0 } ?? 0
            ops.append(.splice(op.at..<(end + more), (op.at..<(last + more)).map(item)))
            for index in op.at..<last { if let picture = picture(index) { ops.append(picture) } }
            // So are words in its buttons' line under it, and the one whose buttons stand in the gap over it, when that gap changed.
            if let words, let at = waiting(from: last)?.at, past(at) != words.past { ops.append(.splice(at..<(at + 1), [item(at)])) }
            if let over, self.below(over.at) != over.below { ops.append(.splice(over.at..<(over.at + 1), [item(over.at)])) }
        case .text:
            guard rows.indices.contains(op.at), rows[op.at].id == op.id, let add = op.add else { return false }
            let next = drawn(from: op.at + 1), stood = next.map(under)
            if rows[op.at].text == nil { rows[op.at].text = "" }
            rows[op.at].text?.append(add)
            ops.append(rows[op.at].k == .text ? .text(op.at, Array(add.utf8)) : .splice(op.at..<(op.at + 1), [item(op.at)]))
            if let next, under(next) != stood { ops.append(.splice(next..<(next + 1), [item(next)])) }
        case .md, .code:
            guard rows.indices.contains(op.at), rows[op.at].id == op.id, let change = change(op) else { return false }
            // A prompt's bubble is as wide as its widest line, and an argument's blocks have spacing of their own: laid out
            // again whole.
            let moved = moveWraps(rows[op.at].id, by: change)
            ops.append(moved || rows[op.at].k != .text && rows[op.at].k != .body ? .splice(op.at..<(op.at + 1), [item(op.at)])
                : .leaves(op.at, PageReply.Change(range: change.range, text: inks.coloured(change.text), same: change.same)))
        }
        return true
    }

    /// Edits the message of the row at `op.at` in place; nil: the edit is not of the message there.
    private mutating func change(_ op: AgentPaneMetalPageBatch.Op) -> PageReply.Change? {
        // The row lets go of its message first, so it is not copied.
        guard var reply = rows[op.at].md else { return nil }
        rows[op.at].md = nil
        defer { rows[op.at].md = reply }
        if op.op == .code { return op.add.flatMap { reply.addCode($0) } }
        let count = reply.blocks.count
        guard let from = op.from, let new = op.md, from >= 0, from <= op.to ?? count, op.to ?? count <= count else { return nil }
        return reply.replace(from..<(op.to ?? count), with: new)
    }

    /// The wrapped cards of message `id` go with their leaves when an edit above moves them. True when any did.
    private mutating func moveWraps(_ id: String, by change: PageReply.Change) -> Bool {
        guard let cards = wrapped[id] else { return false }
        let now = Set(cards.compactMap(change.now))
        guard now != cards else { return false }
        wrapped[id] = now.isEmpty ? nil : now
        return true
    }

    // MARK: Items

    /// What the row at `index` stands under: the last over it that takes a line. `past`: one that takes none is between.
    private struct Under: Equatable {
        var above: AgentPaneMetalPageItem.Above, past: Bool
    }

    private func under(_ index: Int) -> Under {
        guard index > 0, index <= rows.count else { return Under(above: .init(nil), past: false) }
        let drawn = rows[..<index].lastIndex { !$0.takesNoLine }
        return Under(above: .init(drawn.map { rows[$0] }), past: drawn != index - 1)
    }

    /// The first row from `index` on that takes a line: what stands under an edit over it.
    private func drawn(from index: Int) -> Int? { rows[index...].firstIndex { !$0.takesNoLine } }

    private func item(_ index: Int) -> TranscriptItem {
        let row = rows[index], under = under(index)
        return inks.coloured(AgentPaneMetalPageItem(row: row, above: under.above, past: under.past, wrapped: wrapped[row.id] ?? [],
                                                   unfolded: unfolded.contains(row.id), asCame: asCame.contains(row.id), below: below(index), edge: past(index)).item)
    }

    /// Every row's item, and the pictures in them.
    var whole: (items: [TranscriptItem], images: [(String, String)]) {
        (rows.indices.map(item), rows.compactMap { row in row.imageData.map { (row.id, $0) } })
    }

    private mutating func picture(_ index: Int) -> Op? {
        guard let data = rows[index].imageData, pictures[rows[index].id] != data.utf8.count else { return nil }
        pictures[rows[index].id] = data.utf8.count
        return .image(id: rows[index].id, base64: data)
    }

    /// The reader's Wrap lines on message `id`'s code card `card` (``AgentPaneMetalPageItem/wrapped``).
    mutating func wrap(_ id: String, card: Int) -> [Op] {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        let cards = (wrapped[id] ?? []).symmetricDifference([card])
        wrapped[id] = cards.isEmpty ? nil : cards
        return [.splice(index..<(index + 1), [item(index)])]
    }

    /// The reader's Show all, or Show less, on search or output `id` (``AgentPaneMetalPageItem/unfolded``).
    mutating func unfold(_ id: String) -> [Op] {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        unfolded.formSymmetricDifference([id])
        return [.splice(index..<(index + 1), [item(index)])]
    }

    /// The reader's Raw on output `id` (``AgentPaneMetalPageItem/asCame``).
    mutating func turn(_ id: String) -> [Op] {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        asCame.formSymmetricDifference([id])
        return [.splice(index..<(index + 1), [item(index)])]
    }

    // MARK: Presses

    /// Whether the button `id` of row `row` opens a menu under it, as Fork does with Option down.
    func opens(_ id: String, on row: String, withOption: Bool) -> Bool {
        rows.first { $0.id == row }?.buttons?.first { $0.id == id }.map { $0.menu == true || withOption && $0.icon == "agent.fork" } ?? false
    }

    /// The page's action for the control `verb` the Metal view drew on row `id` (``AgentPaneMetalPageItem``); nil when the
    /// row has none.
    func action(_ verb: String, on id: String) -> String? {
        guard let row = rows.first(where: { $0.id == id }) else { return nil }
        // A message the page read is copied by it too, as it was written.
        if verb == "copy-message" { return row.md == nil ? nil : "copy" }
        let marks = ["undo": "action.undo", "dismiss": "action.close", "open-changes": "link.external"]
        if verb == "toggle" || verb == "toggle-file" { return row.toggle }
        if verb == "sender" { return row.sender.map { _ in "sender" } }
        if verb == "wrap" || verb == "wrap-diff" { return row.wrap.map { _ in "wrap" } }
        // Of a long output that is Markdown the page sends what shows.
        if verb == "unfold" { return row.fold?.press }
        // Its one button is Copy, by another id when the page read the row from its component (`b<n>`).
        if row.k == .result, verb == "copy" { return row.buttons?.first?.id }
        if let button = row.buttons?.first(where: { $0.id == verb }) { return button.id }
        return marks[verb].flatMap { icon in row.buttons?.first { $0.icon == icon }?.id }
    }
}
#endif
