import CmuxMetalTranscriptCore
import Foundation

/// The cards their host draws itself (``RichChart/Live``): where each stands, for the host to put its own there while the transcript
/// rests, and the host's pictures of them, which go with the words while they move.
extension TranscriptSurface {
    public struct LiveCard: Sendable, Equatable {
        public var id: String
        /// From the transcript's left edge and the top of what shows.
        public var rect: CGRect
        /// With the line around it, which the card draws outside its box: what its picture shows of it.
        public var outer: CGRect { rect.insetBy(dx: -RichChart.Live.line, dy: -RichChart.Live.line) }
        public init(id: String, rect: CGRect) { self.id = id; self.rect = rect }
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
            let top = lastVisible.first { $0.index == index }?.y ?? document.top(of: index) - viewport.offset
            return LiveCard(id: live.id, rect: card.insetBy(dx: RichChart.Live.line, dy: RichChart.Live.line).offsetBy(dx: 0, dy: CGFloat(top)))
        }
    }

    /// Lets go of the host's pictures of those cards: they are of another look.
    public func dropLivePictures() {
        renderer.dropPictures { RichPicture.liveID($0) != nil }
        needsDraw = true
    }
}
