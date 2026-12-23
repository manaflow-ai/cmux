import CoreFoundation
import Foundation

/// A place in the transcript: a block and a UTF-16 index into its display text.
public struct TranscriptPosition: Comparable, Sendable {
    public var block: Int
    public var index: Int
    public init(block: Int, index: Int) { self.block = block; self.index = index }
    public static func < (a: Self, b: Self) -> Bool { a.block != b.block ? a.block < b.block : a.index < b.index }
}

/// A selection across blocks: what is highlighted, and what copy writes.
public struct TranscriptSelection: Equatable, Sendable {
    public var anchor: TranscriptPosition
    public var focus: TranscriptPosition
    public init(anchor: TranscriptPosition, focus: TranscriptPosition) { self.anchor = anchor; self.focus = focus }

    public var lower: TranscriptPosition { min(anchor, focus) }
    public var upper: TranscriptPosition { max(anchor, focus) }
    public var isEmpty: Bool { anchor == focus }

    public func contains(_ position: TranscriptPosition) -> Bool { !isEmpty && lower <= position && position < upper }

    /// The UTF-16 range selected inside `block` (nil when the block is outside the selection).
    public func range(in block: Int, length: Int) -> (Int, Int)? {
        let lower = lower, upper = upper
        guard block >= lower.block, block <= upper.block else { return nil }
        let from = block == lower.block ? min(lower.index, length) : 0
        let to = block == upper.block ? min(upper.index, length) : length
        return from < to || block != upper.block ? (from, max(from, to)) : nil
    }

    /// The selected text: blocks joined by newlines (a blank line between items), as a web page's copy writes
    /// rendered text: no markdown markers, code exactly as shown.
    public func text(in document: TranscriptDocument) -> String {
        let lower = lower, upper = upper
        guard lower.block < document.blockCount else { return "" }
        var out = ""
        var previousItem: Int32?
        for block in lower.block...min(upper.block, document.blockCount - 1) {
            let text = document.displayText(block) as NSString
            let from = block == lower.block ? min(lower.index, text.length) : 0
            let to = block == upper.block ? min(upper.index, text.length) : text.length
            let item = document.blocks[block].item
            // A block that draws no text (an action row, an image, a rule) adds no blank lines; a blank line of
            // code or a diff is text.
            if text.length == 0, !document.blocks[block].isLine { continue }
            if let previousItem { out += previousItem == item ? "\n" : "\n\n" }
            previousItem = item
            if to > from { out += InlineRoom.words(text.substring(with: NSRange(location: from, length: to - from))) }
        }
        return out
    }

    /// The selection after the document replaced blocks `old` with `count` new ones (an item edited in place):
    /// positions after the edit move with their text; positions inside it stay inside the new blocks. Nil when
    /// the edit removed every block the selection was in.
    public func replacingBlocks(_ old: Range<Int>, with count: Int) -> TranscriptSelection? {
        let delta = count - old.count
        func moved(_ position: TranscriptPosition) -> TranscriptPosition? {
            if position.block < old.lowerBound { return position }
            if position.block >= old.upperBound { return TranscriptPosition(block: position.block + delta, index: position.index) }
            guard count > 0 else { return nil }
            return TranscriptPosition(block: min(position.block, old.lowerBound + count - 1), index: position.index)
        }
        guard let anchor = moved(anchor), let focus = moved(focus) else { return nil }
        return TranscriptSelection(anchor: anchor, focus: focus)
    }

    /// The selection with both ends inside a document of `blockCount` blocks (a streamed tail can rescan into
    /// fewer blocks). Nil for an empty document.
    public func clamped(blockCount: Int) -> TranscriptSelection? {
        guard blockCount > 0 else { return nil }
        func clamp(_ position: TranscriptPosition) -> TranscriptPosition {
            position.block < blockCount ? position : TranscriptPosition(block: blockCount - 1, index: .max)
        }
        return TranscriptSelection(anchor: clamp(anchor), focus: clamp(focus))
    }
}

/// How a press selects and a drag extends: by character (one click), by word (a double click), by paragraph
/// (a triple click: a code block's line, a prose block's whole paragraph), as a web page does.
public enum TranscriptSelectionGranularity: Sendable {
    case character, word, paragraph
}

extension TranscriptDocument {
    /// The unit of `granularity` that contains `position`, as a (lower, upper) pair in that block.
    public func unit(at position: TranscriptPosition, _ granularity: TranscriptSelectionGranularity)
        -> (lower: TranscriptPosition, upper: TranscriptPosition) {
        guard granularity != .character, position.block < blockCount else { return (position, position) }
        let text = displayText(position.block) as NSString
        guard text.length > 0 else { return (position, position) }
        var index = max(0, min(position.index, text.length - 1))
        // On an icon or beside inline code: the word it belongs to.
        if text.character(at: index) == InlineRoom.unit {
            let near = [index + 1, index - 1].filter { (0..<text.length).contains($0) }
            index = near.first { !CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(text.character(at: $0)) ?? " ")
                && text.character(at: $0) != InlineRoom.unit } ?? index
        }
        let range: NSRange
        switch granularity {
        case .character:
            range = NSRange(location: index, length: 0)
        case .paragraph:
            var paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
            if paragraph.length > 0, text.character(at: NSMaxRange(paragraph) - 1) == 0x0A { paragraph.length -= 1 }
            range = paragraph
        case .word:
            range = cachedBlock(position.block)?.equations.ranges.first { NSLocationInRange(index, $0) } ?? Self.wordRange(in: text, at: index, stops: presenter.stopsEndWords)
        }
        return (TranscriptPosition(block: position.block, index: range.location),
                TranscriptPosition(block: position.block, index: NSMaxRange(range)))
    }

    /// The word (or run of spaces, or single punctuation mark) at `index`, the way a double click picks it. Looks
    /// only at the paragraph around `index`, so a press inside a 200k-line code block stays cheap. `stops`: a full stop ends it
    /// (``TranscriptPresenter/stopsEndWords``).
    static func wordRange(in text: NSString, at index: Int, stops: Bool) -> NSRange {
        let paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
        let window = NSIntersectionRange(paragraph, NSRange(location: max(0, index - 512), length: 1024))
        let tokenizer = CFStringTokenizerCreate(nil, text as CFString, CFRange(location: window.location, length: window.length),
                                                kCFStringTokenizerUnitWordBoundary, CFLocaleCopyCurrent())
        guard let tokenizer, CFStringTokenizerGoToTokenAtIndex(tokenizer, index) != [] else {
            return NSRange(location: index, length: 1)
        }
        let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
        guard token.location != kCFNotFound, token.length > 0 else { return NSRange(location: index, length: 1) }
        let word = NSRange(location: token.location, length: token.length)
        return stops && NSLocationInRange(index, word) ? parted(word, in: text, at: index) : word
    }

    /// The part of `word` between two full stops that `index` is in. One between two figures joins them.
    private static func parted(_ word: NSRange, in text: NSString, at index: Int) -> NSRange {
        func isFigure(_ at: Int) -> Bool {
            NSLocationInRange(at, word) && Unicode.Scalar(text.character(at: at)).map(CharacterSet.decimalDigits.contains) == true
        }
        func isStop(_ at: Int) -> Bool { [0x2E, 0xFF0E].contains(text.character(at: at)) && !(isFigure(at - 1) && isFigure(at + 1)) }
        guard !isStop(index) else { return NSRange(location: index, length: 1) }
        var low = index, high = index + 1
        while low > word.location, !isStop(low - 1) { low -= 1 }
        while high < NSMaxRange(word), !isStop(high) { high += 1 }
        return NSRange(location: low, length: high - low)
    }
}

/// A press-and-drag selection in progress: the unit the press landed on, and the granularity the drag extends
/// by. A drag past the unit's start selects from the unit's end back, past its end from its start forward, so
/// the pressed word or paragraph stays whole either way.
public struct TranscriptSelectionDrag: Sendable {
    public let granularity: TranscriptSelectionGranularity
    public let anchorLower: TranscriptPosition
    public let anchorUpper: TranscriptPosition

    /// A press at `position`.
    public init(at position: TranscriptPosition, _ granularity: TranscriptSelectionGranularity,
                in document: TranscriptDocument) {
        self.granularity = granularity
        (anchorLower, anchorUpper) = document.unit(at: position, granularity)
    }

    /// A shift-press: extends `selection` from its anchor (the end the reader started from stays put).
    public init(extending selection: TranscriptSelection, _ granularity: TranscriptSelectionGranularity) {
        self.granularity = granularity
        anchorLower = selection.anchor
        anchorUpper = selection.anchor
    }

    private init(_ granularity: TranscriptSelectionGranularity, _ lower: TranscriptPosition, _ upper: TranscriptPosition) {
        self.granularity = granularity
        anchorLower = lower
        anchorUpper = upper
    }

    /// The drag after the document replaced blocks `old` with `count` new ones; nil when its anchor went away.
    public func replacingBlocks(_ old: Range<Int>, with count: Int) -> TranscriptSelectionDrag? {
        guard let moved = TranscriptSelection(anchor: anchorLower, focus: anchorUpper).replacingBlocks(old, with: count)
        else { return nil }
        return TranscriptSelectionDrag(granularity, moved.lower, moved.upper)
    }

    /// The drag with its anchor inside a document of `blockCount` blocks (a tail rescan can end shorter).
    public func clamped(blockCount: Int) -> TranscriptSelectionDrag? {
        guard let moved = TranscriptSelection(anchor: anchorLower, focus: anchorUpper).clamped(blockCount: blockCount)
        else { return nil }
        return TranscriptSelectionDrag(granularity, moved.lower, moved.upper)
    }

    /// The selection with the pointer at `position`.
    public func selection(to position: TranscriptPosition, in document: TranscriptDocument) -> TranscriptSelection {
        let unit = document.unit(at: position, granularity)
        if unit.lower < anchorLower { return TranscriptSelection(anchor: anchorUpper, focus: unit.lower) }
        return TranscriptSelection(anchor: anchorLower, focus: max(unit.upper, anchorUpper))
    }
}
