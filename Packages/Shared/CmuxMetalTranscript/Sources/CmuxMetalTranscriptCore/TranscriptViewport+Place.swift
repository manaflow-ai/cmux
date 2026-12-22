import Foundation

/// The reader's place as an item and a distance into it, in laid-out heights. A place read or set over blocks that only
/// have estimated heights moves once they are laid out: a chat reopened on its kept place drew one spot first and another
/// when the window settled (verify on 5f1bf72: 129 px down between the first frame and 6 s later).
extension TranscriptViewport {
    /// How many blocks a place lays out at once, at most: a longer reach (deep into a huge message) keeps its estimates,
    /// so opening a chat never waits on a whole document.
    static let placeReach = 400

    /// Puts the view's top `within` points into item `item`, its blocks from there to the view's foot laid out first, so the
    /// next frame shows that spot and the same call at another height shows it again. Not following the bottom after.
    public func setTop(item: Int, within: Double) {
        followsBottom = false
        guard document.items.indices.contains(item), !document.itemRange(ofItem: item).isEmpty else { return }
        let first = document.firstBlock(ofItem: item)
        var index = first
        while index < min(document.blockCount, first + Self.placeReach),
              document.top(of: index) < document.top(of: first) + within + height {
            _ = document.laidBlock(index)
            index += 1
        }
        setOffset(document.top(of: first) + within, byReader: false)
    }

    /// How far the view's top is below the top of item `item`, which is at or above it. The blocks between are laid out first
    /// (the rows on screen stay where they are), unless `estimated`: then it is as good as their heights are now.
    public func depth(below item: Int, estimated: Bool = false) -> Double {
        let first = document.firstBlock(ofItem: item), top = anchorBlock
        if !estimated, first < top, top - first <= Self.placeReach {
            for index in first..<top where !document.isLaidOut(index) {
                applyHeightChange(block: index, delta: document.laidBlock(index).heightDelta, anchor: top)
            }
        }
        return offset - document.top(of: first)
    }
}
