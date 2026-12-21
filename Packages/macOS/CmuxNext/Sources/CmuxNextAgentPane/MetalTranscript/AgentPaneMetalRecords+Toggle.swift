import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// The reader opening and closing rows in place (``AgentPaneMetalRecords``): a fold, a tool row, an edit card, a
/// message's line or an inbox group. A row shown only under another (`parents`) is a stub while any row over it is
/// closed, so each open or close is a replace of the rows it shows or hides and the reader keeps their place.
nonisolated extension AgentPaneMetalRecords {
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
        // A message's code Wrap lines: its fences wrap (the pane keeps it per block; here per message).
        if id.hasPrefix("wrap:") {
            let itemID = String(id.dropFirst("wrap:".count))
            if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
            guard let index = items.firstIndex(where: { $0.id == itemID }) else { return [] }
            // A Shell card's Wrap lines flips its output (a flag in the call's title); a message's wraps its code.
            items[index].title = items[index].kind == .tool ? shellTitle(items[index])
                : opened.contains(id) ? MacAgentPaneMarks.wrapped : ""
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
