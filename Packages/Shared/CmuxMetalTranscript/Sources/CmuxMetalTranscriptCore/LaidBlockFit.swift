import CoreGraphics
import Foundation

extension LaidBlock {
    /// How far a line of this block's text sits outside its own box, `0...height`, by its baseline (0 when every
    /// line's does fit; a line box may run a few points past the block, as a fold row's does by design). Blocks stack
    /// at their heights' prefix sums (``HeightIndex``), so a line past its block's height draws over the next block's:
    /// a tool row whose label kept a command's line breaks drew every line of a heredoc over the rows under it.
    public var textOverflow: CGFloat {
        lines.reduce(0) { max($0, -$1.origin.y, $1.origin.y - height) }
    }
}

extension TranscriptDocument {
    /// DEBUG builds count a laid-out block whose text overflows its height in `stats` (`unfitBlocks`, `lastUnfit`),
    /// for the debug state and a test to read. Counted, never asserted: a DEBUG app in a person's hands keeps drawing.
    func noteFit(_ laid: LaidBlock) {
        #if DEBUG
        guard laid.textOverflow > 0.5 else { return }
        stats.unfitBlocks += 1
        stats.lastUnfit = String(laid.text.prefix(80))
        #endif
    }
}
