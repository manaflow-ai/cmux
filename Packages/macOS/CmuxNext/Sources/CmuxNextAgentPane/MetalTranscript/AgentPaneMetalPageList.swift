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
    /// cards' fences open at.
    var wrapped: [String: Set<Int>] = [:]
    private var next = 0
    private var parts: [AgentPaneMetalPageBatch.Op] = []
    /// The picture each row was last drawn with, by the length of its data: the same one is not decoded twice.
    private var pictures: [String: Int] = [:]

    init() {}

    init(session: String, rows: [Row]) { self.session = session; self.rows = rows }

    /// Whether it has a row to draw: a new list of the page's starts with none.
    var draws: Bool { rows.contains { $0.k != .end } }

    // MARK: The page's posts

    mutating func take(_ batch: AgentPaneMetalPageBatch) -> Taken {
        if batch.g != number || batch.s != session {
            guard batch.n == 0 else { return .lost }
            self = Self(session: batch.s, number: batch.g, wrapped: wrapped)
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
        return rows.count == batch.count ? .ops(ops, rows: all.flatMap { $0.rows ?? [] }) : .lost
    }

    private init(session: String, number: Int, wrapped: [String: Set<Int>]) {
        self.session = session; self.number = number; self.wrapped = wrapped
    }

    private mutating func apply(_ op: AgentPaneMetalPageBatch.Op, into ops: inout [Op]) -> Bool {
        switch op.op {
        case .splice:
            let end = op.at + (op.remove ?? 0), new = op.rows ?? []
            guard op.at >= 0, end <= rows.count, end >= op.at else { return false }
            let under = above(end)
            rows.replaceSubrange(op.at..<end, with: new)
            // The row under the edit is drawn again with it when what it stands under changed.
            let last = op.at + new.count, moved = last < rows.count && above(last) != under
            let made = op.at..<(last + (moved ? 1 : 0))
            ops.append(.splice(op.at..<(end + (moved ? 1 : 0)), made.map(item)))
            for index in op.at..<last { if let picture = picture(index) { ops.append(picture) } }
        case .text:
            guard rows.indices.contains(op.at), rows[op.at].id == op.id, let add = op.add else { return false }
            let under = above(op.at + 1)
            if rows[op.at].text == nil { rows[op.at].text = "" }
            rows[op.at].text?.append(add)
            ops.append(rows[op.at].k == .text ? .text(op.at, Array(add.utf8)) : .splice(op.at..<(op.at + 1), [item(op.at)]))
            if op.at + 1 < rows.count, above(op.at + 1) != under { ops.append(.splice((op.at + 1)..<(op.at + 2), [item(op.at + 1)])) }
        }
        return true
    }

    // MARK: Items

    /// What the row at `index` stands under.
    private func above(_ index: Int) -> AgentPaneMetalPageItem.Above {
        AgentPaneMetalPageItem.Above(index > 0 && index <= rows.count ? rows[index - 1] : nil)
    }

    private func item(_ index: Int) -> TranscriptItem {
        AgentPaneMetalPageItem(row: rows[index], above: above(index), wrapped: wrapped[rows[index].id]).item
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

    /// The reader's Wrap lines on row `id`, or on its code card whose fence opens at `card`.
    mutating func wrap(_ id: String, card: Int?) -> [Op] {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        if let card {
            let cards = (wrapped[id] ?? []).symmetricDifference([card])
            wrapped[id] = cards.isEmpty ? nil : cards
        } else {
            wrapped[id] = wrapped[id] == nil ? [] : nil
        }
        return [.splice(index..<(index + 1), [item(index)])]
    }

    // MARK: Presses

    /// The page's action for the control `verb` the Metal view drew on row `id` (``AgentPaneMetalPageItem``); nil when the
    /// row has none.
    func action(_ verb: String, on id: String) -> String? {
        guard let row = rows.first(where: { $0.id == id }) else { return nil }
        let marks = ["undo": "action.undo", "dismiss": "action.close", "open-changes": "link.external"]
        if verb == "toggle" || verb == "toggle-file" { return row.toggle }
        if let button = row.buttons?.first(where: { $0.id == verb }) { return button.id }
        return marks[verb].flatMap { icon in row.buttons?.first { $0.icon == icon }?.id }
    }
}
#endif
