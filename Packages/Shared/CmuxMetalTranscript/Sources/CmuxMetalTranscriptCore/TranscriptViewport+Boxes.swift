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
            // A card's stack takes every wheel over it, and hands on what is not its own (``splitWheel(_:over:)``).
            if box.rule.card?.head != nil { return box.key }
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

    /// How a wheel by `delta` over a card's stack (``ScrollBoxRule/card``) splits: `bring` scrolls the transcript first, until the
    /// whole card is in view (never past its other edge, so one taller than the view stays), `box` the stack, and `after` goes
    /// on to the transcript past the stack's end. The three add up to `delta`.
    public struct WheelSplit: Equatable, Sendable { public var bring = 0.0, box = 0.0, after = 0.0 }

    /// nil: `key` is no card's stack, or shows whole.
    public func splitWheel(_ delta: Double, over key: String) -> WheelSplit? {
        guard delta != 0, let box = document.heights.box(key), let head = box.rule.card?.head else { return nil }
        /// The room kept between the card and the view's edge.
        let edge = 8.0, down = delta > 0, way = down ? 1.0 : -1
        let top = box.top - offset - head, bottom = box.bottom - offset
        let want = down ? min(bottom - (height - edge), top - edge) : min(edge - top, height - edge - bottom)
        let bring = max(0, min(abs(delta), want))
        let own = min(abs(delta) - bring, max(0, down ? box.reach - box.offset : box.offset))
        return WheelSplit(bring: bring * way, box: own * way, after: (abs(delta) - bring - own) * way)
    }

    /// How tall the page is (CSS `100vh`): the reader keeps their place while the boxes that are a part of it change.
    public func setPageHeight(_ height: CGFloat) {
        guard height != document.context.pageHeight else { return }
        let anchor = document.hasStacks ? readingAnchor : nil
        document.setPageHeight(height)
        if let anchor { restore(anchor) }
    }

    /// The edges, from the viewport's top, of the innermost box block `index` scrolls in.
    public func boxEdges(ofBlock index: Int) -> (key: String, top: Double, bottom: Double)? {
        document.heights.innermostBox(of: index).map { ($0.key, $0.top - offset, $0.bottom - offset) }
    }
}
