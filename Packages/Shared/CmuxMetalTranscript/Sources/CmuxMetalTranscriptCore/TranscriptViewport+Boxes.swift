import CoreGraphics
import Foundation

/// The runs that scroll in a box of their own (``ScrollBoxRule``) under the reader's pointer.
extension TranscriptViewport {
    /// The box a wheel that first moves by `delta` (down: more of the end) at `point` scrolls, as Chromium picks one: the
    /// innermost there with more that way, and not one around a box that keeps its scrolling to itself (`contain`).
    /// Nil: the transcript scrolls.
    public func scrollBox(at point: CGPoint, by delta: Double) -> String? {
        guard delta != 0, point.y >= 0, Double(point.y) < height else { return nil }
        for box in document.heights.boxes(at: offset + Double(point.y), x: Double(point.x)) {
            if delta > 0 ? box.offset < box.reach - 0.5 : box.offset > 0.5 { return box.key }
            if box.rule.contains { return box.key }
        }
        return nil
    }

    /// Scrolls box `key` by `delta` for the reader, its thumb showing. Returns whether it moved.
    public func scrollBox(_ key: String, by delta: Double) -> Bool {
        guard document.scrollBox(key, by: delta) else { return false }
        if let bar = document.heights.rule(of: key)?.bar { sideways.scrolled(key, bar) }
        return true
    }

    /// The edges, from the viewport's top, of the innermost box block `index` scrolls in.
    public func boxEdges(ofBlock index: Int) -> (key: String, top: Double, bottom: Double)? {
        document.heights.innermostBox(of: index).map { ($0.key, $0.top - offset, $0.bottom - offset) }
    }
}
