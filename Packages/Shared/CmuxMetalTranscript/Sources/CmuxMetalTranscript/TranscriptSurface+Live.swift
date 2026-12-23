import CmuxMetalTranscriptCore
import Foundation

/// The cards their host draws itself (``RichChart/Live``): where each stands, for the host to put its own there while the transcript
/// rests, and the host's pictures of them, which go with the words while they move.
extension TranscriptSurface {
    public struct LiveCard: Sendable, Equatable {
        public var id: String
        /// From the transcript's left edge and the top of what shows.
        public var rect: CGRect
        /// In a box that scrolls by itself (an opened run of calls): the top and bottom of what shows of it there, as `rect` has them,
        /// the same twice when nothing does. nil: it is in none.
        public var shows: ClosedRange<CGFloat>?
        /// That without what the box fades at its edges, where only its picture can stand.
        public var clear: ClosedRange<CGFloat>?
        /// With the line around it, which the card draws outside its box: what its picture shows of it.
        public var outer: CGRect { rect.insetBy(dx: -RichChart.Live.line, dy: -RichChart.Live.line) }
        /// What of it its host's own can stand in.
        public var opening: CGRect? {
            guard let clear else { return outer }
            guard clear.upperBound - clear.lowerBound >= 1 else { return nil }
            // The line around it shows where its edge does.
            let top = clear.lowerBound <= rect.minY ? outer.minY : clear.lowerBound, bottom = clear.upperBound >= rect.maxY ? outer.maxY : clear.upperBound
            return CGRect(x: outer.minX, y: top, width: outer.width, height: bottom - top)
        }
        public init(id: String, rect: CGRect, shows: ClosedRange<CGFloat>? = nil, clear: ClosedRange<CGFloat>? = nil) {
            self.id = id; self.rect = rect; self.shows = shows; self.clear = clear
        }
    }

    /// Those within two screens of what shows, from the top, as the last frame had them: a card its host takes down starts over.
    public var liveCards: [LiveCard] {
        guard document.blockCount > 0, viewport.height > 0 else { return [] }
        let first = document.heights.block(at: max(0, viewport.offset - 2 * viewport.height)).index
        let last = document.heights.block(at: min(max(0, document.totalHeight - 1), viewport.offset + 3 * viewport.height)).index
        return (first...max(first, last)).compactMap { index in
            let block = document.blocks[index]
            guard case .chart(let chart)? = document.items[Int(block.item)].leaf(of: block)?.kind, let live = chart.live,
                  let card = document.settledBlock(index)?.pictures.first?.frame else { return nil }
            // A row on screen is where the frame drew it, on its own whole pixel.
            let drawn = lastVisible.first { $0.index == index }, top = drawn?.y ?? (document.heights.topInBox(index) ?? document.top(of: index)) - viewport.offset
            let rect = card.insetBy(dx: RichChart.Live.line, dy: RichChart.Live.line).offsetBy(dx: 0, dy: CGFloat(top))
            // One scrolled out of its box, or in a box off the screen, was not drawn.
            guard let bands = drawn?.bands ?? viewport.boxEdges(ofBlock: index).map({ [PageHeights.Band(top: $0.top, bottom: $0.bottom)] }), !bands.isEmpty else {
                return LiveCard(id: live.id, rect: rect)
            }
            let within = { (from: Double, to: Double) -> ClosedRange<CGFloat> in
                let top = min(max(rect.minY, CGFloat(from)), rect.maxY)
                return top...max(top, min(rect.maxY, CGFloat(to)))
            }
            let whole = bands.reduce((-Double.infinity, Double.infinity)) { (max($0.0, $1.top), min($0.1, $1.bottom)) }
            let clear = bands.reduce(whole) { (max($0.0, $1.top + $1.fadeTop), min($0.1, $1.bottom - $1.fadeBottom)) }
            return LiveCard(id: live.id, rect: rect, shows: within(whole.0, whole.1), clear: within(clear.0, clear.1))
        }
    }

    /// A wheel by `delta` over card `id` (down: more of what is further down), as one over the rows beside it: the box it scrolls,
    /// by its key; nil: the transcript.
    public func box(ofLiveCard id: String, by delta: Double) -> String? {
        guard let card = liveCards.first(where: { $0.id == id }), let shows = card.shows else { return nil }
        return viewport.scrollBox(at: CGPoint(x: card.rect.midX, y: (shows.lowerBound + shows.upperBound) / 2), by: delta)
    }

    /// Lets go of the host's pictures of those cards: they are of another look.
    public func dropLivePictures() {
        renderer.dropPictures { RichPicture.liveID($0) != nil }
        needsDraw = true
    }
}
