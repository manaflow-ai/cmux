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
        if let value = text.values[language], !value.isEmpty { return value }
        let utf8 = language.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x2D {
                let candidate = String(language[..<prev])
                if let value = text.values[candidate], !value.isEmpty { return value }
            }
            end = prev
        }
        if let en = text.values["en"] { return en }
        return text.values.keys.min().flatMap { text.values[$0] } ?? ""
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
        let reverted = Set(items.compactMap { revertedSubject($0.title).map(bareSubject) })
        var rows: [(key: String, item: Item, hidden: Bool)] = []
        var byKey: [String: Int] = [:]
        for item in items {
            if revertedSubject(item.title) != nil || reverted.contains(bareSubject(item.title)) { continue }
            let readable = readableChange(item.title)
            let key = item.pr.map { "#\($0)" } ?? readable.title.lowercased()
            let isHidden = readable.isInternal || item.isInternal == true
            var row = item
            row.title = readable.title
            if let description = item.description, !description.isEmpty {
                row.description = distinctSummary(readable.title, description)
            }
            if let at = byKey[key] {
                if rows[at].hidden && !isHidden { rows[at] = (key, row, isHidden) }
            } else {
                byKey[key] = rows.count
                rows.append((key, row, isHidden))
            }
        }
        let hidden = rows.filter { $0.hidden }.map { $0.item }
        return (rows.filter { !$0.hidden }.map { $0.item }, hidden.count, hidden)
    }

    /// The summary, or "" when it only repeats the title.
    static func distinctSummary(_ title: String, _ summary: String) -> String {
        func key(_ text: String) -> String {
            UpdatedCardWordingFastPath.stripEndStops(UpdatedCardWordingFastPath.stripOuterQuotes(trim(text))).lowercased()
        }
        return key(summary) == key(title) ? "" : summary
    }

    static func isFiller(_ text: String) -> Bool { P.genericLine.test(trim(text)) }

    /// Whether `text` is a piece of a sentence rather than one.
    static func isFragment(_ text: String) -> Bool {
        let t = trim(text)
        if t.isEmpty { return false }
        if UpdatedCardWordingFastPath.isLeadingBrand(t) { return false }
        if P.fragmentStart.test(t) || P.joiner.test(t) { return true }
        var depth = 0
        for b in t.utf8 {
            if b == 0x28 { depth += 1 } else if b == 0x29 {
                depth -= 1
                if depth < 0 { return true }
            }
        }
        if depth != 0 { return true }
        return UpdatedCardWordingFastPath.whitespaceSplitCount(t) < 4 && !UpdatedCardWordingFastPath.isSentenceEnd(t)
    }

    static func joinFragment(_ title: String, _ piece: String) -> String {
        let rest = UpdatedCardWordingFastPath.stripTrailingDots(trim(piece))
        if rest.isEmpty { return title }
        return P.joinsWithSpace.test(rest) ? "\(title) \(uncapitalized(rest))" : "\(title), \(uncapitalized(rest))"
    }

    static func rowKind(_ title: String) -> UpdateHighlights.Category {
        if P.rowFixed.test(title) { return .fixed }
        if P.rowNew.test(title) { return .new }
        return .improved
    }

    static func echoKey(_ text: String) -> String { UpdatedCardWordingFastPath.stripLeadingArticle(stemOf(text)) }

    static func titleKey(_ title: String) -> String {
        UpdatedCardWordingFastPath.titleKey(title)
    }

    static func stemOf(_ text: String) -> String { UpdatedCardWordingFastPath.stripEndStops(text).lowercased() }

    /// model.ts `capitalized`: the first letter up, no brand rule.
    static func upperFirst(_ text: String) -> String {
        UpdatedCardWordingFastPath.upperFirst(text)
    }

    static func uncapitalized(_ text: String) -> String {
        let utf8 = text.utf8
        var end = utf8.startIndex
        var isASCII = true
        while end < utf8.endIndex {
            let b = utf8[end]
            if b >= 0x80 { isASCII = false; break }
            if UpdatedCardWordingFastPath.isASCIIWhitespace(b) { break }
            utf8.formIndex(after: &end)
        }
        if isASCII {
            if end > utf8.startIndex {
                var i = utf8.index(after: utf8.startIndex)
                while i < end {
                    let b = utf8[i]
                    if b >= 0x41 && b <= 0x5A { return text }
                    utf8.formIndex(after: &i)
                }
            }
            return lowerFirst(text)
        }
        let word = P.whitespaceOne.split(text).first ?? ""
        return P.upperLetter.test(String(word.dropFirst())) ? text : lowerFirst(text)
    }

    static func bareSubject(_ text: String) -> String { UpdatedCardWordingFastPath.bareSubject(text) }

    /// The item as a person reads it (model.ts `readableItem` with no span changes to make a cut
    /// title whole from), or nil for internal work or filler.
    static func readableItem(title itemTitle: String, summary itemSummaryIn: String, category: UpdateHighlights.Category,
                             machine: Bool) -> (title: String, summary: String, category: UpdateHighlights.Category)? {
        let clean = { (text: String) in machine ? readableChange(text).title : tidyTitle(text) }
        var rawTitle = withoutWorkCodes(itemTitle)
        var rawSummary = itemSummaryIn.contains("\n") ? itemSummaryIn : withoutWorkCodes(itemSummaryIn)
        if P.genericLine.test(trim(rawSummary)) { rawSummary = "" }
        if rawTitle.isEmpty || P.genericLine.test(rawTitle), !rawSummary.isEmpty, !rawSummary.contains("\n") {
            rawTitle = UpdatedCardWordingFastPath.stripTrailingDots(rawSummary)
            rawSummary = ""
        }
        if rawTitle.isEmpty || P.genericLine.test(rawTitle) { return nil }
        if machine && readableChange(rawTitle).isInternal { return nil }
        var full = clean(rawTitle)
        var itemSummary = rawSummary
        let tail = trim(itemSummary)
        if !tail.isEmpty, !tail.contains("\n"), openParens(full) > 0, openParens("\(full) \(tail)") == 0 {
            full = "\(full), \(UpdatedCardWordingFastPath.stripTrailingDots(uncapitalized(tail)))"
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
            full = UpdatedCardWordingFastPath.stripTrailingDots(line)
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
            let machine = UpdatedCardWordingFastPath.isMachineID(item.id)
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
