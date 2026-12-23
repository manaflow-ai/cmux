import CoreGraphics
import Foundation

extension TranscriptViewport {
    /// Brings `part` of block `index` (from its own top) into view, as the pane's Find does its current match: whole in view
    /// already, nothing moves; else it goes a third of the way down the view, once it stands so in the boxes around it. The view
    /// stops following the chat's end. Returns whether anything moved.
    @discardableResult
    public func show(_ part: ClosedRange<Double>, ofBlock index: Int) -> Bool {
        guard index < document.blockCount, height > 0 else { return false }
        stay()
        _ = document.laidBlock(index)
        var moved = document.showInBoxes(part, of: index), placed = false
        // What the view then shows is laid out under it, which can move the part: it is placed again until it stands.
        for _ in 0..<4 {
            let top = document.top(of: index) + part.lowerBound, bottom = document.top(of: index) + part.upperBound
            guard placed || top < offset || bottom > offset + height else { break }
            let before = offset
            setOffset(top - height / 3, byReader: false)
            guard offset != before else { break }
            layOut(from: anchorBlock, to: offset + height, most: Self.placeReach)
            (moved, placed) = (true, true)
        }
        return moved
    }
}
