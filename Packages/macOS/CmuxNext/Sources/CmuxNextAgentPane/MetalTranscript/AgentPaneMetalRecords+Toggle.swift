import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// The reader opening and closing rows in place (``AgentPaneMetalRecords``): a fold, a tool row, an edit card, a
/// message's line or an inbox group. A row shown only under another (`parents`) is a stub while any row over it is
/// closed, so each open or close is a replace of the rows it shows or hides and the reader keeps their place.
nonisolated extension AgentPaneMetalRecords {
    /// The code cards of message `id` the reader wraps, by where each one's fence opens.
    func wrappedCards(_ id: String) -> [Int] {
        let key = "wrap:" + id + MacAgentPaneMarks.field
        return opened.compactMap { $0.hasPrefix(key) ? Int($0.dropFirst(key.count)) : nil }
    }

    /// `child` shows only while `parent` (and every row over it) is open.
    mutating func nest(_ child: String, under parent: String) {
        guard parents[child] == nil else { return }
        parents[child] = parent
        children[parent, default: []].append(child)
    }

    /// Whether the reader has `id` open: a fold that opens by itself until closed (`closed:<id>`), else opened.
    func isOpen(_ id: String) -> Bool {
        opensOpen.contains(id) ? !opened.contains("closed:" + id) : opened.contains(id)
    }

    /// Whether row `id` shows: every row over it is open.
    func shows(_ id: String) -> Bool {
        var at = parents[id]
        while let parent = at {
            guard isOpen(parent) else { return false }
            at = parents[parent]
        }
        return true
    }

    /// The reader pressed a fold, a tool row, an edit card or a message (`toggle`): it opens or closes in place, each
    /// changed row a replace, so the reader keeps their place.
    mutating func toggle(_ id: String) -> [Op] {
        // Wrap lines: a Shell card's (`wrap:<item>`, a flag in the call's title), or a code card's (the item, then
        // `field` and the place its fence opens in the message).
        if id.hasPrefix("wrap:") {
            if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
            let itemID = id.dropFirst("wrap:".count).prefix { $0 != Character(MacAgentPaneMarks.field) }
            guard let index = items.firstIndex(where: { $0.id == itemID }) else { return [] }
            items[index].title = items[index].kind == .tool ? shellTitle(items[index])
                : MacAgentPaneMarks.wrapTitle(items[index].title, cards: wrappedCards(items[index].id))
            return [.replace(index, items[index])]
        }
        // An edit card's file row (fold the file to its row) and its Wrap lines: the card's flags (``editTitle``).
        if id.hasPrefix("file:") || id.hasPrefix("wrapdiff:") { return toggleEdit(id) }
        // The error card's ×: the card closes for good (its place kept, as a stub).
        if id.hasPrefix("dismissed:") {
            opened.insert(id)
            let cardID = String(id.dropFirst("dismissed:".count))
            guard let index = items.firstIndex(where: { $0.id == cardID }) else { return [] }
            items[index] = Self.stub(items[index])
            return [.replace(index, items[index])]
        }
        let key = opensOpen.contains(id) ? "closed:" + id : id
        if opened.contains(key) { opened.remove(key) } else { opened.insert(key) }
        let open = isOpen(id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return [] }
        var ops: [Op] = []
        var item = items[index]
        // A row under a closed one stays a stub: only its open mark changes, drawn once it shows.
        if item.title != MacAgentPaneMarks.hidden {
            item.title = MacAgentPaneMarks.plainTitle(item.title) + (open ? MacAgentPaneMarks.open : "")
            items[index] = item
            ops.append(.replace(index, item))
        }
        ops += refresh(under: id, from: index)
        // The turn's error card sits under whatever now shows over it.
        if let card = items[index...].firstIndex(where: { $0.id.hasPrefix("failure-") || $0.id.hasPrefix("fold-") && $0.id != id }),
           items[card].id.hasPrefix("failure-"), placeCard(at: card) {
            ops.append(.replace(card, items[card]))
        }
        // A reply-less turn's footer sits under its fold closed, under its rows open.
        if let fold = folds[id] {
            let footer = fold.row + 1 + fold.work.count, field = MacAgentPaneMarks.field
            if footer < items.count, items[footer].id.hasPrefix("reply-footer-") {
                let (from, to) = open ? ("fold", "pad") : ("pad", "fold")
                items[footer].title = items[footer].title.replacingOccurrences(of: field + from + field, with: field + to + field)
                ops.append(.replace(footer, items[footer]))
            }
        }
        return ops
    }

    /// A failed turn's error card (`failure-<seq>`) sits 5 lower under a row of its work (a message's line or card)
    /// than under its fold row: its fifth field says `row` (``MacAgentPaneCards``). Whether its title changed.
    @discardableResult
    mutating func placeCard(at index: Int) -> Bool {
        guard items.indices.contains(index), items[index].id.hasPrefix("failure-"),
              items[index].title != MacAgentPaneMarks.hidden else { return false }
        let above = items[..<index].last { $0.title != MacAgentPaneMarks.hidden }
        let field = MacAgentPaneMarks.field, title = items[index].title
        var fields = MacAgentPaneMarks.plainTitle(title).split(separator: Character(field), omittingEmptySubsequences: false)
            .map(String.init)
        while fields.count < 5 { fields.append("") }
        // Details (`-details`) keeps the fold's room: React 35 from its words to the card, as Metal draws it.
        fields[4] = above.map { !$0.id.hasPrefix("fold-") && !$0.id.hasSuffix("-details") } == true ? "row" : ""
        let placed = fields.joined(separator: field) + (MacAgentPaneMarks.isOpenTitle(title) ? MacAgentPaneMarks.open : "")
        guard placed != title else { return false }
        items[index].title = placed
        return true
    }

    /// `ops` (a failed turn's cards drawn again as an older turn's) with each card placed under what shows over it.
    mutating func placeCards(after ops: [Op]) -> [Op] {
        ops.map { op in
            guard case let .replace(index, item) = op, item.id.hasPrefix("failure-"), placeCard(at: index) else { return op }
            return .replace(index, items[index])
        }
    }

    /// The rows under `id` (found from its index on) drawn as they now show.
    private mutating func refresh(under id: String, from start: Int) -> [Op] {
        var ops: [Op] = []
        for child in children[id] ?? [] {
            guard let row = parts[child],
                  let index = items[start...].firstIndex(where: { $0.id == child }) ?? items.firstIndex(where: { $0.id == child })
            else { continue }
            let drawn = shows(child) ? mark(row) : Self.stub(row)
            items[index] = drawn
            ops.append(.replace(index, drawn))
            ops += refresh(under: child, from: index)
        }
        return ops
    }

    /// The reader pressed an opened card's file row (`file:<card>`) or its Wrap lines (`wrapdiff:<card>`): the card's
    /// flags change in place, its open mark kept.
    private mutating func toggleEdit(_ id: String) -> [Op] {
        if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
        let cardID = String(id.split(separator: ":", maxSplits: 1).last ?? "")
        guard let index = items.firstIndex(where: { $0.id == cardID }) else { return [] }
        let open = MacAgentPaneMarks.isOpenTitle(items[index].title)
        let fields = MacAgentPaneMarks.plainTitle(items[index].title).split(separator: Character(MacAgentPaneMarks.field),
                                                                            omittingEmptySubsequences: false).map(String.init)
        items[index].title = editTitle(fields, id: cardID) + (open ? MacAgentPaneMarks.open : "")
        return [.replace(index, items[index])]
    }
}
