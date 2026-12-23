import Foundation

/// A comment on some of a reply's words. Its host keeps it and says what is on its mark; the transcript draws the mark beside the
/// words, and what it says under the pointer.
public struct TranscriptNote: Equatable, Sendable {
    public var id: String
    /// What its mark says, and what VoiceOver reads for that.
    public var number: String, label: String
    /// The item it is on, by any of the names that may have, and which of its words, counted as ``TranscriptDocument/notable(_:)`` does.
    public var items: [String], words: Range<Int>
    public var comment: String?
    /// Its host's editor is open on it.
    public var isOpen: Bool

    public init(id: String, number: String, label: String, items: [String], words: Range<Int>, comment: String? = nil, isOpen: Bool = false) {
        self.id = id; self.number = number; self.label = label; self.items = items; self.words = words; self.comment = comment; self.isOpen = isOpen
    }
}

/// Words of one reply that a comment can go on, and where they are.
public struct NotableWords: Equatable, Sendable {
    /// The item, by its place and its name.
    public var item: Int, id: String
    public var words: Range<Int>
    public var selection: TranscriptSelection
}

/// Places in an item by its words alone, for a comment on them: UTF-16 units of what its leaves say, one leaf's after another's. Code,
/// charts, pictures and what they say do not count, nor do list marks and icons, nor a table's tabs and line ends: the page that
/// keeps the comments counts the same.
extension TranscriptDocument {
    /// How many units are before each leaf of item `index`, and after the last.
    func wordStarts(ofItem index: Int) -> [Int] {
        guard let leaves = items[index].leaves else { return [] }
        return items[index].text.withUnsafeBufferPointer { text in
            var starts = [0], total = 0
            starts.reserveCapacity(leaves.count + 1)
            for leaf in leaves {
                if leaf.isWords {
                    let table = leaf.isTable
                    for at in leaf.start..<min(leaf.end, text.count) {
                        if table, text[at] == 9 || text[at] == 10 { continue }
                        total += Self.units(text[at])
                    }
                }
                starts.append(total)
            }
            return starts
        }
    }

    /// How many of the units of its item are before `position`.
    func words(before position: TranscriptPosition, _ starts: [Int]) -> Int {
        let block = blocks[position.block], leaf = Int(block.extra)
        guard leaf + 1 < starts.count, starts[leaf + 1] > starts[leaf] else { return leaf < starts.count ? starts[leaf] : starts.last ?? 0 }
        let text = displayText(position.block) as NSString, table = block.kind == .table
        var count = 0
        for at in 0..<min(position.index, text.length) where Self.counts(text.character(at: at), table) { count += 1 }
        return min(starts[leaf] + count, starts[leaf + 1])
    }

    /// The selection of units `words` of item `index`; nil when it does not hold them all.
    public func selection(of words: Range<Int>, ofItem index: Int) -> TranscriptSelection? {
        let starts = wordStarts(ofItem: index)
        guard !words.isEmpty, words.lowerBound >= 0, let total = starts.last, words.upperBound <= total,
              let first = starts.dropFirst().firstIndex(where: { $0 > words.lowerBound }), let last = starts.dropFirst().firstIndex(where: { $0 >= words.upperBound }),
              let from = place(of: words.lowerBound - starts[first - 1], inLeaf: first - 1, ofItem: index),
              let to = place(of: words.upperBound - starts[last - 1] - 1, inLeaf: last - 1, ofItem: index) else { return nil }
        return TranscriptSelection(anchor: from, focus: TranscriptPosition(block: to.block, index: to.index + 1))
    }

    /// Where unit `unit` of leaf `leaf` is drawn.
    private func place(of unit: Int, inLeaf leaf: Int, ofItem index: Int) -> TranscriptPosition? {
        let range = itemRange(ofItem: index)
        var low = range.lowerBound, high = range.upperBound
        while low < high {
            let middle = (low + high) / 2
            if Int(blocks[middle].extra) < leaf { low = middle + 1 } else { high = middle }
        }
        guard low < range.upperBound, Int(blocks[low].extra) == leaf else { return nil }
        let text = displayText(low) as NSString, table = blocks[low].kind == .table
        var left = unit
        for at in 0..<text.length where Self.counts(text.character(at: at), table) {
            if left == 0 { return TranscriptPosition(block: low, index: at) }
            left -= 1
        }
        return nil
    }

    /// The UTF-16 units of the letter `byte` begins; none for a byte inside one.
    private static func units(_ byte: UInt8) -> Int { byte & 0xC0 == 0x80 ? 0 : byte >= 0xF0 ? 2 : 1 }

    private static func counts(_ unit: unichar, _ table: Bool) -> Bool { unit != InlineRoom.unit && !(table && (unit == 9 || unit == 10)) }

    /// The words of `selection` a comment can go on: all of them when both its ends are in one reply; else those of the one reply that
    /// has all of its words, as when a drag ran on past a reply's end (webviews `textAnchor.ts` `selectionCandidate`). Nil when there
    /// are none, or only code, or only a chip that is a button.
    public func notable(_ selection: TranscriptSelection) -> NotableWords? {
        guard !selection.isEmpty, selection.upper.block < blockCount else { return nil }
        let first = Int(blocks[selection.lower.block].item), last = Int(blocks[selection.upper.block].item)
        guard let within = first == last && presenter.takesNotes(items[first]) ? (first, selection) : only(selection) else { return nil }
        let starts = wordStarts(ofItem: within.0)
        let from = words(before: within.1.lower, starts), to = words(before: within.1.upper, starts)
        guard from < to, !isButton(from..<to, starts, ofItem: within.0), says(within.1) else { return nil }
        return NotableWords(item: within.0, id: items[within.0].id, words: from..<to, selection: within.1)
    }

    /// `selection` cut to the one reply that has all of its words. Ends at the first word somewhere else, so a selection of a whole chat
    /// costs no more than one of two rows.
    private func only(_ selection: TranscriptSelection) -> (Int, TranscriptSelection)? {
        var found: (item: Int, from: TranscriptPosition, to: TranscriptPosition)?
        for index in selection.lower.block...selection.upper.block {
            let block = blocks[index], item = Int(block.item)
            // What the page never offers: a call's line, a row's buttons.
            if block.kind == .toolHeader || block.kind == .toolMore || isChrome(block: index) { continue }
            let takes = presenter.takesNotes(items[item])
            if takes, items[item].leaf(of: block)?.isWords != true { continue }
            let text = displayText(index) as NSString
            guard let (from, to) = selection.range(in: index, length: text.length), Self.says(text, from..<to) else { continue }
            guard takes, found.map({ $0.item == item }) ?? true else { return nil }
            let end = TranscriptPosition(block: index, index: to)
            found = (item, found?.from ?? TranscriptPosition(block: index, index: from), end)
        }
        return found.map { ($0.item, TranscriptSelection(anchor: $0.from, focus: $0.to)) }
    }

    /// Whether any of `selection` is more than blanks.
    private func says(_ selection: TranscriptSelection) -> Bool {
        (selection.lower.block...selection.upper.block).contains { index in
            let text = displayText(index) as NSString
            return selection.range(in: index, length: text.length).map { Self.says(text, $0.0..<$0.1) } ?? false
        }
    }

    private static let blank = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: InlineRoom.character))

    private static func says(_ text: NSString, _ range: Range<Int>) -> Bool {
        text.rangeOfCharacter(from: blank.inverted, options: [], range: NSRange(range)).location != NSNotFound
    }

    /// Whether all of `words` are in chips that are buttons, which the page counts no words of (a file's).
    private func isButton(_ words: Range<Int>, _ starts: [Int], ofItem index: Int) -> Bool {
        guard let leaves = items[index].leaves, let leaf = starts.dropFirst().firstIndex(where: { $0 > words.lowerBound }).map({ $0 - 1 }),
              words.upperBound <= starts[leaf + 1], case .paragraph = leaves[leaf].kind else { return false }
        let text = items[index].text
        var byte = leaves[leaf].start, unit = starts[leaf]
        for run in leaves[leaf].runs {
            let end = min(byte + run.length, text.count)
            let count = text[byte..<max(byte, end)].reduce(0) { $0 + Self.units($1) }
            if unit < words.upperBound, unit + count > words.lowerBound, run.link?.press == nil || run.link?.href != nil { return false }
            byte = end
            unit += count
        }
        return true
    }
}

extension RichLeaf {
    /// Whether what it says are words of its message, which a comment's place counts.
    var isWords: Bool {
        switch kind {
        case .paragraph, .heading, .table, .note: true
        case .rule, .code, .pictures, .chart, .strip, .hit: false
        }
    }

    var isTable: Bool { if case .table = kind { true } else { false } }
}
