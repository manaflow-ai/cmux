#if canImport(UIKit)
import CmuxConversationGeometry
import UIKit

@MainActor
protocol ConversationTranscriptLayoutDataSource: AnyObject {
    func transcriptItemCount() -> Int
    /// Called once at the start of each layout pass, before any height.
    func transcriptWillPrepare(width: CGFloat)
    /// Called at the end of each layout pass.
    func transcriptDidPrepare()
    func transcriptHeight(at index: Int, width: CGFloat) -> CGFloat
    /// Vertical gap above item `index`.
    func transcriptSpacing(before index: Int) -> CGFloat
    /// How far the last row's tail hangs below its body with nothing under
    /// it; Messages lets it hang into the bottom margin.
    func transcriptBottomOverhang() -> CGFloat
    func transcriptAppearance(at index: Int) -> ConversationTranscriptLayout.Appearance
    /// Stable row identities, in order (what keeps a row's pixel phase).
    func transcriptItemIDs() -> [String]
    func transcriptIndex(ofItemID id: String) -> Int?
}

/// A single-column transcript layout. Content shorter than the viewport sits
/// at the top under the header, like Messages on iOS 26.5 and 27.0 (a new
/// conversation's first messages start just below the service line); longer
/// content scrolls to its bottom. Frames are computed from cached heights, so
/// a full pass over thousands of rows is a sum.
final class ConversationTranscriptLayout: UICollectionViewLayout {
    enum Appearance {
        case none
        /// New incoming bubble: grows from its tail corner.
        case incoming
        /// Outgoing bubble placed by the send animation; the cell is hidden meanwhile.
        case sent
        /// Plain fade (typing indicator removal, loading row).
        case fade
    }

    weak var dataSource: (any ConversationTranscriptLayoutDataSource)?
    private var frames: [CGRect] = []
    /// Each row's top before snapping (stacked raw top plus `phase`), and
    /// the identities they belong to, kept for the next pass.
    private var unsnappedTops: [CGFloat] = []
    private var itemIDs: [String] = []
    private var phase: CGFloat = 0
    private var contentHeight: CGFloat = 0
    /// Created on first request: a pass over thousands of rows allocates
    /// attributes only for the rows UIKit actually asks about.
    private var cachedAttributes: [UICollectionViewLayoutAttributes?] = []
    var topPadding: CGFloat = 0

    override func prepare() {
        super.prepare()
        guard let collectionView, let dataSource else { return }
        let width = collectionView.bounds.width
        let count = dataSource.transcriptItemCount()
        dataSource.transcriptWillPrepare(width: width)
        let scale = max(1, collectionView.traitCollection.displayScale)
        var rawTops: [CGFloat] = []
        var heights: [CGFloat] = []
        rawTops.reserveCapacity(count)
        heights.reserveCapacity(count)
        var y: CGFloat = topPadding
        for index in 0..<count {
            y += index == 0 ? 0 : dataSource.transcriptSpacing(before: index)
            let height = dataSource.transcriptHeight(at: index, width: width)
            rawTops.append(y)
            heights.append(height)
            y += height
        }
        let newIDs = dataSource.transcriptItemIDs()
        phase = keptPhase(rawTops: rawTops, scale: scale, collectionView: collectionView, dataSource: dataSource)
        // Rows stack at their unrounded heights and each top snaps to the
        // pixel grid (see ConversationTranscriptPixelGrid), with the phase
        // that keeps the rows on screen where they were on it.
        frames.removeAll(keepingCapacity: true)
        frames.reserveCapacity(count)
        unsnappedTops.removeAll(keepingCapacity: true)
        unsnappedTops.reserveCapacity(count)
        for index in 0..<count {
            unsnappedTops.append(rawTops[index] + phase)
            frames.append(CGRect(x: 0, y: ConversationTranscriptPixelGrid.snap(rawTops[index], phase: phase, scale: scale), width: width, height: heights[index]))
        }
        itemIDs = newIDs
        contentHeight = y + phase + 6 - (count > 0 ? dataSource.transcriptBottomOverhang() : 0)
        cachedAttributes = Array(repeating: nil, count: frames.count)
        dataSource.transcriptDidPrepare()
    }

    /// The phase that keeps the first row on screen in the last pass, and
    /// still here, on the pixel offset it had.
    private func keptPhase(rawTops: [CGFloat], scale: CGFloat, collectionView: UICollectionView, dataSource: any ConversationTranscriptLayoutDataSource) -> CGFloat {
        guard !frames.isEmpty, frames.count == itemIDs.count, frames.count == unsnappedTops.count else { return phase }
        for old in itemRange(in: collectionView.bounds) {
            guard let new = dataSource.transcriptIndex(ofItemID: itemIDs[old]), new < rawTops.count else { continue }
            return ConversationTranscriptPixelGrid.phase(placing: rawTops[new], likePreviousTop: unsnappedTops[old], scale: scale)
        }
        return phase
    }

    private func attributes(at index: Int) -> UICollectionViewLayoutAttributes {
        if let attributes = cachedAttributes[index] { return attributes }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attributes.frame = frames[index]
        cachedAttributes[index] = attributes
        return attributes
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: contentHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !frames.isEmpty else { return [] }
        // While the offset animates (the content riding the composer in the keyboard's animation),
        // UIKit asks for the rows where the offset lands, yet draws the transcript where it is:
        // the rows there stay too, so what the offset leaves behind is never drawn empty. After a
        // flick lets go of the keyboard, that is the band below the composer the keyboard just
        // left (the keyboard is gone at once; the composer and the content take ~0.1 s).
        var rect = rect
        if let collectionView, let drawn = collectionView.layer.presentation()?.bounds, drawn != collectionView.bounds {
            rect = rect.union(drawn)
        }
        // Binary search the first frame intersecting rect.
        var low = 0, high = frames.count - 1
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].maxY < rect.minY { low = mid + 1 } else { high = mid }
        }
        var result: [UICollectionViewLayoutAttributes] = []
        var index = low
        while index < frames.count, frames[index].minY <= rect.maxY {
            result.append(attributes(at: index))
            index += 1
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < cachedAttributes.count else { return nil }
        return attributes(at: indexPath.item)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width || newBounds.height != collectionView?.bounds.height
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let attributes = layoutAttributesForItem(at: itemIndexPath)?.copy() as? UICollectionViewLayoutAttributes else { return nil }
        switch dataSource?.transcriptAppearance(at: itemIndexPath.item) ?? .none {
        case .none:
            return attributes
        case .incoming:
            // Pop in from the leading bottom corner.
            let scale: CGFloat = 0.6
            attributes.transform = CGAffineTransform(translationX: -attributes.frame.width * (1 - scale) / 2, y: attributes.frame.height * (1 - scale) / 2)
                .scaledBy(x: scale, y: scale)
            attributes.alpha = 0
        case .sent:
            attributes.alpha = 0
        case .fade:
            attributes.alpha = 0
        }
        return attributes
    }

    /// Items whose frames intersect `rect` (a binary search, no attributes).
    func itemRange(in rect: CGRect) -> Range<Int> {
        guard !frames.isEmpty else { return 0..<0 }
        var low = 0, high = frames.count - 1
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].maxY < rect.minY { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < frames.count, frames[end].minY <= rect.maxY { end += 1 }
        return low..<end
    }

    func frame(at index: Int) -> CGRect? {
        index < frames.count ? frames[index] : nil
    }
}
#endif
