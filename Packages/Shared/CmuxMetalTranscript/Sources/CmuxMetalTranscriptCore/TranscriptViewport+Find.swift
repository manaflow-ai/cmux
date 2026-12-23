import CoreGraphics
import Foundation

/// The way to a match in Find, as the pane's page goes (webviews VirtualTranscript `findTargetMoves`, `scrollRangeIn`): first to the
/// row that holds it, then to the match itself where that is still out of view.
extension TranscriptViewport {
    /// A third of the way down the page, where Find puts what it goes to. The page runs on under its composer, the view may end over it.
    private var third: Double { max(height, Double(document.context.pageHeight)) / 3 }

    /// Puts the row of items `row` a third of the way down the view, unless it is whole in view: a row longer than the view moves
    /// even with the match in sight. As in the page, the room over the chat's first row comes on top. The view stops following the
    /// chat's end.
    public func show(row: ClosedRange<Int>) {
        guard document.items.indices.contains(row.upperBound), height > 0 else { return }
        stay()
        let first = document.firstBlock(ofItem: row.lowerBound), room = document.presenter.pageHead
        var top = document.head(ofItem: row.lowerBound) - room
        if top >= offset {
            layOut(from: first, to: offset + room + height, most: Self.placeReach)
            if bottom(ofItem: row.upperBound) - room <= offset + height { return }
        }
        // What the view then shows is laid out, which can move the row: it is placed again until it stands.
        for _ in 0..<4 {
            setOffset(top - third, byReader: false)
            layOut(from: anchorBlock, to: offset + height, most: Self.placeReach)
            let now = document.head(ofItem: row.lowerBound) - room
            if abs(now - top) < 0.5 { break }
            top = now
        }
    }

    /// Brings `part` of block `index` (from its own top) into view: whole in view already, nothing moves; else it goes a third of
    /// the way down, under the room the page keeps over a chat's first row, as a row does (webviews `virtualAdapter.ts` `showPart`),
    /// once it stands so in the boxes around it. The view stops following the chat's end. Returns whether anything
    /// moved.
    @discardableResult
    public func show(_ part: ClosedRange<Double>, ofBlock index: Int) -> Bool {
        guard index < document.blockCount, height > 0 else { return false }
        stay()
        _ = document.laidBlock(index)
        var moved = document.showInBoxes(part, of: index), placed = false
        for _ in 0..<4 {
            let top = document.top(of: index) + part.lowerBound, bottom = document.top(of: index) + part.upperBound
            guard placed || top < offset || bottom > offset + height else { break }
            let before = offset
            setOffset(top - document.presenter.pageHead - third, byReader: false)
            guard offset != before else { break }
            layOut(from: anchorBlock, to: offset + height, most: Self.placeReach)
            (moved, placed) = (true, true)
        }
        return moved
    }
}

extension TranscriptViewport {
    /// Puts the middle of `selection`'s words in the middle of the view, at once. The view stops following the chat's end.
    public func centre(_ selection: TranscriptSelection) {
        guard height > 0, selection.upper.block < document.blockCount else { return }
        stay()
        for _ in 0..<4 {
            func edge(_ position: TranscriptPosition, _ last: Bool) -> Double {
                let laid = document.laidBlock(position.block).block, top = document.top(of: position.block)
                let line = laid.lines.first { last ? position.index <= NSMaxRange($0.range) : position.index < NSMaxRange($0.range) } ?? laid.lines.last
                return top + Double(line.map { last ? $0.bottom : $0.top } ?? (last ? laid.height : 0))
            }
            let before = offset, middle = (edge(selection.lower, false) + edge(selection.upper, true)) / 2
            setOffset(middle - height / 2, byReader: false)
            layOut(from: anchorBlock, to: offset + height, most: Self.placeReach)
            if abs(offset - before) < 0.5 { return }
        }
    }
}
