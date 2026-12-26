import Foundation

nonisolated extension UpdatedCardWording {
    // MARK: Notes (model.ts)

    /// The notes' structured changes, else one item per commit subject (the subject whole, as model.ts).
    static func changeItems(_ notes: ReleaseNotes) -> [ReleaseNotes.ChangeItem] {
        if let items = notes.items, !items.isEmpty { return items }
        return notes.changes.map { ReleaseNotes.ChangeItem(title: $0) }
    }

    /// The text for `language` (exact, then without region or script), else English, else any.
    static func localized(_ text: WhatsNewText, _ language: String) -> String {
        let parts = language.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        for n in stride(from: parts.count, to: 0, by: -1) {
            if let value = text.values[parts.prefix(n).joined(separator: "-")], !value.isEmpty { return value }
        }
        if let en = text.values["en"] { return en }
        return text.values.keys.sorted().first.flatMap { text.values[$0] } ?? ""
    }

    struct Item: Equatable, Sendable {
        var title: String
        var raw: String
        var label: String?
        var pr: Int?
        var isInternal: Bool?
        var description: String?
    }

    /// The changes a person would notice, readable and each pull request (or title) once; a change
    /// reverted in the same span, and its revert, are left out.
    static func readableChanges(_ items: [Item]) -> (changes: [Item], internalCount: Int, hidden: [Item]) {
        let res = readableChangesWithGroups(items)
        return (res.changes.map(\.item), res.internalCount, res.hidden)
    }

    static func readableChangesWithGroups(
        _ items: [Item]
    ) -> (changes: [(item: Item, group: ChangeGroup)], internalCount: Int, hidden: [Item]) {
        var isRevert = [Bool](repeating: false, count: items.count)
        var reverted = Set<String>()
        for i in 0..<items.count {
            if let subject = revertedSubject(items[i].title) {
                isRevert[i] = true
                reverted.insert(bareSubject(subject))
            }
        }
        var rows: [(key: String, item: Item, group: ChangeGroup, hidden: Bool)] = []
        rows.reserveCapacity(items.count)
        var byKey: [String: Int] = [:]
        byKey.reserveCapacity(items.count)
        for i in 0..<items.count {
            if isRevert[i] { continue }
            let item = items[i]
            if !reverted.isEmpty && reverted.contains(bareSubject(item.title)) { continue }
            let readable = readableChange(item.title)
            let key = item.pr.map { "#\($0)" } ?? readable.title.lowercased()
            let isHidden = readable.isInternal || item.isInternal == true
            var row = item
            row.title = readable.title
            if let description = item.description, !description.isEmpty {
                row.description = distinctSummary(readable.title, description)
            }
            if let at = byKey[key] {
                if rows[at].hidden && !isHidden { rows[at] = (key, row, readable.group, isHidden) }
            } else {
                byKey[key] = rows.count
                rows.append((key, row, readable.group, isHidden))
            }
        }
        var visible: [(item: Item, group: ChangeGroup)] = []
        var hidden: [Item] = []
        for row in rows {
            if row.hidden { hidden.append(row.item) }
            else { visible.append((row.item, row.group)) }
        }
        return (visible, hidden.count, hidden)
    }

    /// The summary, or "" when it only repeats the title.
    static func distinctSummary(_ title: String, _ summary: String) -> String {
        func key(_ text: String) -> String {
            WordingText(WordingText(trim(text)).strippingOuterQuotes()).strippingEndStops().lowercased()
        }
        return key(summary) == key(title) ? "" : summary
    }

    static func isFiller(_ text: String) -> Bool { P.genericLine.test(trim(text)) }

    /// Whether `text` is a piece of a sentence rather than one.
    static func isFragment(_ text: String) -> Bool {
        let t = trim(text)
        if t.isEmpty { return false }
        if P.fragmentBrand.test(t) { return false }
        if P.fragmentStart.test(t) || P.joiner.test(t) { return true }
        var depth = 0
        for char in t {
            if char == "(" { depth += 1 } else if char == ")" {
                depth -= 1
                if depth < 0 { return true }
            }
        }
        if depth != 0 { return true }
        return P.whitespaceRun.split(t).count < 4 && !P.sentenceEnd.test(t)
    }

    static func joinFragment(_ title: String, _ piece: String) -> String {
        let rest = P.trailingDots.replacingAll(in: trim(piece))
        if rest.isEmpty { return title }
        return P.joinsWithSpace.test(rest) ? "\(title) \(uncapitalized(rest))" : "\(title), \(uncapitalized(rest))"
    }

    static func rowKind(_ title: String) -> UpdateHighlights.Category {
        if P.rowFixed.test(title) { return .fixed }
        if P.rowNew.test(title) { return .new }
        return .improved
    }

    static func echoKey(_ text: String) -> String { P.leadingArticle.replacingFirst(in: stemOf(text)) }

    static func titleKey(_ title: String) -> String {
        let text = P.curlySingle.replacingAll(in: title.precomposedStringWithCompatibilityMapping, with: "'")
        return P.endStops.replacingAll(in: trim(P.whitespaceRun.replacingAll(in: text, with: " "))).lowercased()
    }

    static func stemOf(_ text: String) -> String { P.endStops.replacingAll(in: text).lowercased() }

    /// model.ts `capitalized`: the first letter up, no brand rule.
    static func upperFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    static func uncapitalized(_ text: String) -> String {
        let word = P.whitespaceOne.split(text).first ?? ""
        return P.upperLetter.test(String(word.dropFirst())) ? text : lowerFirst(text)
    }

    static func bareSubject(_ text: String) -> String { trim(P.prSuffix.replacingAll(in: text)) }

    /// The item as a person reads it (model.ts `readableItem` with no span changes to make a cut
    /// title whole from), or nil for internal work or filler.
    static func readableItem(title itemTitle: String, summary itemSummaryIn: String, category: UpdateHighlights.Category,
                             machine: Bool) -> (title: String, summary: String, category: UpdateHighlights.Category)? {
        let clean = { (text: String) in machine ? readableChange(text).title : tidyTitle(text) }
        var rawTitle = withoutWorkCodes(itemTitle)
        var rawSummary = itemSummaryIn.contains("\n") ? itemSummaryIn : withoutWorkCodes(itemSummaryIn)
        if P.genericLine.test(trim(rawSummary)) { rawSummary = "" }
        if rawTitle.isEmpty || P.genericLine.test(rawTitle), !rawSummary.isEmpty, !rawSummary.contains("\n") {
            rawTitle = P.trailingDots.replacingAll(in: rawSummary)
            rawSummary = ""
        }
        if rawTitle.isEmpty || P.genericLine.test(rawTitle) { return nil }
        if machine && readableChange(rawTitle).isInternal { return nil }
        var full = clean(rawTitle)
        var itemSummary = rawSummary
        let tail = trim(itemSummary)
        if !tail.isEmpty, !tail.contains("\n"), openParens(full) > 0, openParens("\(full) \(tail)") == 0 {
            full = "\(full), \(P.trailingDots.replacingAll(in: uncapitalized(tail)))"
            itemSummary = ""
        } else if machine, !tail.isEmpty, !tail.contains("\n"), isFragment(tail), !echoKey(tail).hasPrefix(echoKey(full)) {
            full = joinFragment(full, withoutWorkCodes(P.refTail.replacingAll(in: tail)))
            itemSummary = ""
        }
        let line = !itemSummary.isEmpty && !itemSummary.contains("\n") ? clean(itemSummary) : ""
        let echoes = !line.isEmpty && (echoKey(line).hasPrefix(echoKey(full)) || echoKey(full).hasPrefix(echoKey(line)))
        let lineWhole = echoes && !line.hasSuffix("…")
        if full.hasSuffix("…") {
            full = lineWhole ? line : trim(String(full.dropLast()))
            if machine && readableChange(full).isInternal { return nil }
        } else if lineWhole && length(echoKey(line)) > length(echoKey(full)) {
            full = P.trailingDots.replacingAll(in: line)
        }
        var summary = echoes ? "" : itemSummary
        var title = full
        if let short = shortTitle(full), short != full, distinctSummary(full, summary).isEmpty {
            let rest = upperFirst(titleTail(full, short))
            if !isFragment(rest) {
                title = short
                summary = rest
            }
        }
        let kind = machine && category == .improved ? rowKind(title) : category
        return (title, distinctSummary(title, summary), kind)
    }

    /// The host's items as the page reads them: internal, filler and repeated lines drop.
    static func readableUpdateItems(_ items: [UpdateHighlights.Item]) -> [UpdateHighlights.Item] {
        var seen = Set<String>()
        return items.compactMap { item in
            let machine = P.machineID.test(item.id)
            guard let readable = readableItem(title: item.title, summary: item.summary ?? "", category: item.category, machine: machine)
            else { return nil }
            let key = titleKey(readable.title)
            if key.isEmpty || !seen.insert(key).inserted { return nil }
            var out = item
            out.title = readable.title
            out.summary = readable.summary.isEmpty ? nil : readable.summary
            return out
        }
    }

    /// The whole update as the card reads it: `items` and every change after them (`rest`).
    static func readableUpdate(_ data: UpdateHighlights) -> UpdateHighlights {
        var out = data
        out.items = readableUpdateItems(data.items)
        guard let rest = data.rest else { return out }
        let readableRest = Array(readableUpdateItems(data.items + rest).dropFirst(out.items.count))
        out.rest = readableRest
        out.moreCount = max(0, data.moreCount - (rest.count - readableRest.count))
        return out
    }

}
