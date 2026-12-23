import CoreFoundation
import CoreGraphics
import CoreText
import Foundation

/// What Find looks for. Its host picks the current match and opens what hides it (the Mac pane's page, whose Find reads the
/// whole chat); the transcript marks every match it draws and brings the current one into view.
public struct TranscriptFind: Equatable, Sendable {
    /// The theme's colours, before they are fit to what each match stands on.
    public struct Colors: Equatable, Sendable {
        public var match: RGBA, current: RGBA, ink: RGBA
        public init(match: RGBA, current: RGBA, ink: RGBA) { self.match = match; self.current = current; self.ink = ink }
    }

    /// The match the reader is on: the `nth` drawn in the items from `first` to `last`, or the last one there when fewer are
    /// (a link's address counts for the host and does not draw).
    public struct Current: Equatable, Sendable {
        public var first: String, last: String, nth: Int
        public init(first: String, last: String, nth: Int) { self.first = first; self.last = last; self.nth = nth }
    }

    public var words: String
    /// Nil while no item that draws holds it.
    public var current: Current?
    /// Names the step the reader took to it: the view moves for a new one, not for the same one drawn again.
    public var step: String
    public var colors: Colors

    public init(words: String, current: Current?, step: String, colors: Colors) {
        self.words = words; self.current = current; self.step = step; self.colors = colors
    }
}

/// Finds the words of a ``TranscriptFind`` in a document, block by block as they are asked for: a frame asks for what it
/// draws, the current match for its own items.
public final class TranscriptFinder {
    private let document: TranscriptDocument
    public private(set) var find: TranscriptFind?
    /// The words as they are compared, and their bytes when all are ASCII.
    private var needle: [UInt16] = [], bytes: [UInt8]?
    private var known: [Int: [Range<Int>]] = [:]
    /// The current match once looked for.
    private var place: (block: Int, range: Range<Int>)??

    public init(document: TranscriptDocument) { self.document = document }

    /// Takes `new` (nil: Find closed). Returns whether it asks for something else than before.
    @discardableResult
    public func set(_ new: TranscriptFind?) -> Bool {
        guard new != find else { return false }
        if new?.words != find?.words {
            needle = Self.folded(new?.words ?? "")
            bytes = needle.allSatisfy { $0 < 0x80 } ? needle.map { UInt8($0) } : nil
            known = [:]
        }
        find = new
        place = nil
        return true
    }

    /// The document changed: blocks are at other indices, or have other words.
    public func forget() {
        known.removeAll(keepingCapacity: true)
        place = nil
    }

    /// Where the words are in block `index`'s display text, UTF-16.
    public func ranges(in index: Int) -> [Range<Int>] {
        guard !needle.isEmpty, index < document.blockCount else { return [] }
        if let ranges = known[index] { return ranges }
        let ranges = search(index)
        if known.count >= 8192 { known.removeAll(keepingCapacity: true) }
        known[index] = ranges
        return ranges
    }

    /// The current match, once its items hold one.
    public var match: (block: Int, range: Range<Int>)? {
        if let place { return place }
        let found = look()
        place = .some(found)
        return found
    }

    /// The items of the transcript row the current match is in, once they are there: what the row opens to may not be yet.
    public var row: ClosedRange<Int>? {
        guard !needle.isEmpty, let current = find?.current, let first = document.items.firstIndex(where: { $0.id == current.first }) else { return nil }
        return first...(current.last == current.first ? first : document.items[first...].firstIndex { $0.id == current.last } ?? first)
    }

    private func look() -> (block: Int, range: Range<Int>)? {
        guard let current = find?.current, let row else { return nil }
        var left = max(0, current.nth), latest: (block: Int, range: Range<Int>)?
        for block in document.itemRange(ofItem: row.lowerBound).lowerBound..<document.itemRange(ofItem: row.upperBound).upperBound {
            for range in ranges(in: block) {
                latest = (block, range)
                if left == 0 { return latest }
                left -= 1
            }
        }
        return latest
    }

    private func search(_ index: Int) -> [Range<Int>] {
        let block = document.blocks[index], item = document.items[Int(block.item)]
        var part = 0..<Int.max
        switch block.kind {
        // A row's own words are a summary of what it holds, but for the part its host names.
        case .toolHeader where item.face != nil:
            let laid = document.displayed(index), text = Self.folded(laid.text)
            return (laid.face?.searched ?? []).flatMap { Self.find(needle, in: text, $0.clamped(to: 0..<text.count)) }
        case .toolHeader:
            guard let searched = item.searched else { return [] }
            part = searched
        case .toolMore: return []
        default:
            if item.searched?.isEmpty == true || document.isChrome(block: index) || lacks(block, item) { return [] }
            // The files a search does not show until it is opened.
            if let fold = item.fold, !fold.open, let rows = fold.rows, Int(block.extra) >= rows { return [] }
        }
        let text = Self.folded(document.displayText(index))
        return Self.find(needle, in: text, part.clamped(to: 0..<text.count))
    }

    /// Whether `block`'s own bytes tell that it has none, so it need not be laid out to be searched: only where they are what it
    /// draws.
    private func lacks(_ block: Block, _ item: TranscriptItem) -> Bool {
        guard let bytes, item.leaves != nil || block.isLine || block.kind == .toolLine else { return false }
        let range = Int(block.start)..<max(Int(block.start), min(Int(block.end), item.text.count))
        return item.text.withUnsafeBufferPointer { text in
            var at = range.lowerBound
            while at < range.upperBound {
                let byte = text[at]
                // A tab is drawn as spaces, other marks as nothing. İ and K (the sign for kelvin) fold to letters of ASCII.
                if byte < 32 || byte == 0xC4 && at + 1 < text.count && text[at + 1] == 0xB0
                    || byte == 0xE2 && at + 2 < text.count && text[at + 1] == 0x84 && text[at + 2] == 0xAA { return false }
                if at + bytes.count <= range.upperBound, bytes.indices.allSatisfy({ Self.lower(text[at + $0]) == bytes[$0] }) { return false }
                at += 1
            }
            return true
        }
    }

    private static func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte | 32 : byte }

    /// Each place of `needle` in `text`'s `part`, none over another.
    private static func find(_ needle: [UInt16], in text: [UInt16], _ part: Range<Int>) -> [Range<Int>] {
        guard let first = needle.first else { return [] }
        var ranges: [Range<Int>] = [], at = part.lowerBound
        let end = part.upperBound - needle.count
        while at <= end {
            if text[at] == first, needle.indices.allSatisfy({ text[at + $0] == needle[$0] }) {
                ranges.append(at..<(at + needle.count))
                at += needle.count
            } else {
                at += 1
            }
        }
        return ranges
    }

    /// `text` as the pane's Find compares it (webviews `chatFind.ts` `foldFind`): lower case, each letter in its own place.
    static func folded(_ text: String) -> [UInt16] {
        let units = Array(text.utf16)
        if units.allSatisfy({ $0 < 0x80 }) { return units.map { $0 >= 65 && $0 <= 90 ? $0 | 32 : $0 } }
        let words = NSMutableString(string: text)
        words.replaceOccurrences(of: "\u{130}", with: "i", options: .literal, range: NSRange(location: 0, length: words.length))
        CFStringLowercase(words as CFMutableString, nil)
        guard words.length == units.count else { return units.map { $0 >= 65 && $0 <= 90 ? $0 | 32 : $0 } }
        return Array((words as String).utf16)
    }
}

extension LaidBlock {
    /// The boxes a page fills behind words it marks (CSS custom highlights): on each line `range` (UTF-16) runs over, as tall as
    /// the letters' font, not as the line.
    public func markRects(_ range: Range<Int>) -> [CGRect] {
        let marked = equations.whole(range.lowerBound, range.upperBound)
        return lines.compactMap { line in
            let from = max(marked.0, line.range.location), to = min(marked.1, NSMaxRange(line.range))
            guard from < to else { return nil }
            let run = ((CTLineGetGlyphRuns(line.line) as? [CTRun]) ?? []).first { run in
                let own = CTRunGetStringRange(run)
                return own.location <= from && from < own.location + own.length
            }
            let attributes = run.map { CTRunGetAttributes($0) as NSDictionary }, font = attributes.flatMap(runFont)
            let ascent = (font.map { CTFontGetAscent($0) } ?? line.ascent).rounded(), descent = (font.map { CTFontGetDescent($0) } ?? line.descent).rounded()
            let raise = (attributes?[TranscriptAttribute.raise.rawValue] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            // A space a line ends at hangs past its edge, unmarked.
            let inked = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(line.line))
            let ends = [CTLineGetOffsetForStringIndex(line.line, from, nil), CTLineGetOffsetForStringIndex(line.line, to, nil)].map { min($0, inked) }
            guard let left = ends.min(), let right = ends.max(), right > left else { return nil }
            return CGRect(x: line.origin.x + left, y: line.origin.y - raise - ascent, width: right - left, height: ascent + descent)
        }
    }
}
