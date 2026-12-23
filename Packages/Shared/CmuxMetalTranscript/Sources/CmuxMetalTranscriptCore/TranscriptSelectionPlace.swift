import CoreGraphics
import Foundation

/// Where a selection's words are on screen, for a button that stands beside them and over no words: in the viewport's points, each
/// box as tall as its letters' font, as a browser's `getClientRects` has a line of text.
public struct TranscriptSelectionPlace: Equatable, Sendable {
    /// The item the selection's moving end is in.
    public var item: String
    /// Its first line and its last.
    public var first: CGRect, last: CGRect
    /// The moving end is the first line's.
    public var backward: Bool
    /// The text column of that end: from where its paragraph's lines start.
    public var column: ClosedRange<CGFloat>
    /// The words on screen, selected or not.
    public var lines: [CGRect]
}

extension TranscriptViewport {
    /// Where `selection` is among the blocks drawn last, `screen`. Nil while its moving end is not one of them, and for a selection that
    /// starts or ends in code, in an output or in a patch, or has no words.
    public func place(of selection: TranscriptSelection, on screen: [VisibleBlock]) -> TranscriptSelectionPlace? {
        guard !selection.isEmpty, selection.lower.block < document.blockCount else { return nil }
        guard let first = end(of: selection, first: true, screen), let last = end(of: selection, first: false, screen),
              isProse(first.block), isProse(last.block) else { return nil }
        let backward = selection.focus < selection.anchor, end = backward ? first : last
        guard let laid = screen.first(where: { $0.index == end.block })?.block else { return nil }
        let item = document.items[Int(document.blocks[end.block].item)], reach = document.presenter.reach(width: document.context.width)
        // A prompt's paragraph is as wide as its row.
        let starts = document.blocks[end.block].kind == .table ? end.left : laid.lines.map(\.origin.x).min() ?? end.left
        let left = item.role == .user ? reach.lowerBound : starts
        return TranscriptSelectionPlace(item: item.id, first: first.rect, last: last.rect, backward: backward, column: left...max(left, reach.upperBound),
                                        lines: screen.flatMap(words))
    }

    private func isProse(_ block: Int) -> Bool {
        let kinds: Set<BlockKind> = [.paragraph, .heading, .listItem, .quote, .table]
        return kinds.contains(document.blocks[block].kind) && document.items[Int(document.blocks[block].item)].kind == .text
    }

    /// The first line with selected words, or the last, and where that line starts. A drag let go past a block's end ends at the start of
    /// the next one, which has none of its words. Of a block not laid out, off screen, only its place is known.
    private func end(of selection: TranscriptSelection, first: Bool, _ screen: [VisibleBlock]) -> (block: Int, rect: CGRect, left: CGFloat)? {
        let from = selection.lower.block, to = min(selection.upper.block, document.blockCount - 1)
        for block in stride(from: first ? from : to, through: first ? to : from, by: first ? 1 : -1) {
            let top = CGFloat(document.top(of: block) - offset)
            guard let laid = document.cachedBlock(block) else { return (block, CGRect(x: 0, y: top, width: 0, height: 0), 0) }
            let text = laid.text as NSString
            guard let (start, end) = selection.range(in: block, length: text.length), start < end else { continue }
            let some = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: InlineRoom.character)).inverted
            let range = NSRange(location: start, length: end - start)
            let head = text.rangeOfCharacter(from: some, options: [], range: range), tail = text.rangeOfCharacter(from: some, options: .backwards, range: range)
            guard head.location != NSNotFound else { continue }
            let rects = laid.markRects(head.location..<NSMaxRange(tail)), at = first ? head.location : tail.location
            guard let rect = first ? rects.first : rects.last else { continue }
            let aside = screen.first { $0.index == block }?.sideways?.offset ?? 0
            let line = laid.lines.first { NSLocationInRange(at, $0.range) }
            return (block, rect.offsetBy(dx: -aside, dy: top), (line?.origin.x ?? rect.minX) - aside)
        }
        return nil
    }

    /// The boxes of a drawn block's words, on screen: its text's, and those of words it draws beside that (a call's line, a message's time).
    private func words(_ visible: VisibleBlock) -> [CGRect] {
        let laid = visible.block, aside = visible.sideways?.offset ?? 0
        var rects = laid.markRects(0..<(laid.text as NSString).length)
        let text = Set(laid.lines.map { Int($0.origin.y.rounded()) })
        let beside = Dictionary(grouping: laid.glyphs) { Int($0.y.rounded()) }.filter { !text.contains($0.key) }
        for (y, glyphs) in beside {
            var run: CGRect?
            for x in glyphs.map({ CGFloat($0.x) }).sorted() {
                let letter = CGRect(x: x, y: CGFloat(y) - 11, width: 8, height: 14)
                if let last = run, x - last.maxX > 24 { rects.append(last); run = letter } else { run = run?.union(letter) ?? letter }
            }
            if let run { rects.append(run) }
        }
        return rects.compactMap { visible.shown($0.offsetBy(dx: -aside, dy: CGFloat(visible.y))) }
            .filter { $0.maxY > 0 && Double($0.minY) < height }
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }
}
