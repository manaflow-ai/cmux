import CoreGraphics
import Foundation

/// Where over a row a dragged row would land.
public enum ListDropRegion: Hashable, Sendable {
    case before
    case after
    /// Into the row (a group header, a folder: `ListRow.acceptsInto`).
    case into
}

/// A drop the pointer proposes: a row and a region of it.
public struct ListDropProposal: Hashable, Sendable {
    public var rowID: String
    public var region: ListDropRegion
    public init(rowID: String, region: ListDropRegion) { (self.rowID, self.region) = (rowID, region) }
}

/// A drop as the list resolves it: the proposal the host accepted, the slot the gap opens at (an index into the
/// shown rows without the dragged one), and the section that slot belongs to.
public struct ListDropTarget: Hashable, Sendable {
    public var proposal: ListDropProposal
    public var insertionIndex: Int
    public var sectionID: String
    /// The row dropped into (`region == .into`).
    public var intoRowID: String? { proposal.region == .into ? proposal.rowID : nil }
}

/// The host's drag rules: which rows lift, which drops are allowed (group boundaries), and what a drop does.
public protocol ListDragDelegate: AnyObject {
    /// Whether `row` may be lifted. Default: `row.isDraggable`. Asked as the row lifts (`beginDrag`): a host may
    /// take the lift here (hold its models, close a swipe).
    func listCanDrag(_ row: ListRow) -> Bool
    /// Whether `row` would lift, asked before a lift (the system drag's items, as the finger rests): the same answer
    /// as `listCanDrag` with nothing taken. A host whose `listCanDrag` takes the lift answers this on its own; asked
    /// `listCanDrag` first, it would refuse the lift that follows. Default: `listCanDrag`'s answer.
    func listMayDrag(_ row: ListRow) -> Bool
    /// The drop to show for a proposal, or nil to refuse it (no gap moves; dropping there cancels). A host may
    /// redirect it: "before group B's header" becoming "after the last row of group A", a group header dragged
    /// over a member becoming "before that member's header". Default: the proposal unchanged.
    func listValidateDrop(_ proposal: ListDropProposal, dragging: ListItem, over: ListItem) -> ListDropProposal?
    /// The person dropped. The host changes its model and applies a new snapshot; the lifted row settles into its
    /// new slot from where it was dropped.
    func listPerformDrop(_ row: ListRow, at target: ListDropTarget)
    /// The drag ended without a drop (cancelled, or over a refused place): the row settles back.
    func listDragCancelled(_ row: ListRow)
    /// The middle of `row` (a row that accepts drops into it) that proposes `.into`, as fractions of its height;
    /// `holding`: the drop targets it now, so a host can widen the band once the pointer is in (the gap opening
    /// under a header then does not flip the target at its edge). Default: 25% to 75% either way.
    func listIntoBand(for row: ListItem, holding: Bool) -> ClosedRange<CGFloat>
}

public extension ListDragDelegate {
    func listCanDrag(_ row: ListRow) -> Bool { row.isDraggable }
    func listMayDrag(_ row: ListRow) -> Bool { listCanDrag(row) }
    func listValidateDrop(_ proposal: ListDropProposal, dragging: ListItem, over: ListItem) -> ListDropProposal? {
        proposal
    }
    func listDragCancelled(_ row: ListRow) {}
    func listIntoBand(for row: ListItem, holding: Bool) -> ClosedRange<CGFloat> { ListDragMath.intoBand }
}

/// The arithmetic of drags, separate from any view so tests can check it.
public enum ListDragMath {
    /// The default `into` band: a row's middle half.
    public static let intoBand: ClosedRange<CGFloat> = 0.25...0.75

    /// The region of a row at `fraction` (0 top ... 1 bottom) of its height: halves, or for a row that accepts
    /// drops into it, `band` (the middle half by default) as `into` with what is above and below it.
    public static func region(fraction: CGFloat, acceptsInto: Bool, band: ClosedRange<CGFloat> = intoBand) -> ListDropRegion {
        if acceptsInto {
            if fraction < band.lowerBound { return .before }
            if fraction > band.upperBound { return .after }
            return .into
        }
        return fraction < 0.5 ? .before : .after
    }

    /// Autoscroll speed (points per second, negative is up) for a pointer at `pointerY` in a viewport of `height`:
    /// zero outside the `edge` bands, then a quadratic ramp to `maxSpeed` at the edge and 1.5 times that past it.
    public static func autoscrollVelocity(pointerY: CGFloat, viewportHeight height: CGFloat, edge: CGFloat = 44,
                                          maxSpeed: CGFloat = 1400) -> CGFloat {
        guard height > 0, edge > 0 else { return 0 }
        let band = min(edge, height / 3)
        if pointerY < band {
            let depth = min(1.5, (band - pointerY) / band)
            return -maxSpeed * depth * depth
        }
        if pointerY > height - band {
            let depth = min(1.5, (pointerY - (height - band)) / band)
            return maxSpeed * depth * depth
        }
        return 0
    }

    /// The gap's slot for an accepted proposal over the row at `index` of the shown rows without the dragged one
    /// (`previous` is the row above it there), and the section that slot belongs to.
    public static func target(for proposal: ListDropProposal, overIndex index: Int, over: ListItem,
                              previous: ListItem?) -> ListDropTarget {
        switch proposal.region {
        case .before:
            // Before a header is the end of the section above it (between sections); before a row, its own.
            let section = over.isHeader ? (previous?.sectionID ?? over.sectionID) : over.sectionID
            return ListDropTarget(proposal: proposal, insertionIndex: index, sectionID: section)
        case .after, .into:
            return ListDropTarget(proposal: proposal, insertionIndex: index + 1, sectionID: over.sectionID)
        }
    }
}
