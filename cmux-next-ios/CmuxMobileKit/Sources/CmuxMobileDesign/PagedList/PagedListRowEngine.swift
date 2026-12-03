#if os(iOS)
import SwiftUI
import UIKit

/// The rows of a list that lays out and draws them itself in UIKit (the agent chat's transcript: a
/// one-column layout whose rows are laid out off the main thread, native cells beside SwiftUI ones),
/// on PagedList's list (verify/paged-list.md, "Row engines"). The engine owns the layout and the
/// cells; the list owns everything else: the snapshot, keeping the reader in place when rows land,
/// leave or change size above them (at rest and mid-scroll), reading the older page ahead of the
/// reader, counting rows that arrive while the reader is away from the newest end, and the
/// frame-shift measure.
@MainActor
public protocol PagedListRowEngine: AnyObject {
    associatedtype ID: Hashable & Sendable

    /// The list's layout: one section, its cells in the order of the rows the list was given (top to
    /// bottom). A layout that moves the offset for a row above the reader that changed height reports
    /// it (``PagedListEngineLink/corrected(_:_:)``), and so does every size a cell gave it
    /// (``PagedListEngineLink/sized(_:_:)``): the shift measure tells both from a scroll.
    var pagedLayout: UICollectionViewLayout { get }

    /// The list is ready: `link` is how the layout talks back to it.
    func attach(_ link: PagedListEngineLink)

    /// Row `id`'s cell.
    func cell(for id: ID, at indexPath: IndexPath, in collectionView: UICollectionView) -> UICollectionViewCell

    /// The rows the list was last given go in now: the list calls this inside each update that changes
    /// something (an update equal to the shown one returns before it; one sent while the list is off
    /// screen waits and calls it as the list comes back), after it took the reader's place and before
    /// the rows are applied, so the layout gives the place taken from the old rows and lays out the
    /// new ones.
    func willApply()

    /// Rows whose value changed since the last update: the engine draws them again in place itself
    /// (the cells on screen), or says which the list reconfigures and which get a new cell.
    func redraw(_ changed: [ID]) -> PagedListRedraw<ID>
}

/// What the list does for rows whose value changed (``PagedListRowEngine/redraw(_:)``).
public struct PagedListRedraw<ID: Hashable & Sendable> {
    /// Rows the list reconfigures (the same cell, drawn again by a snapshot apply).
    public var reconfigure: [ID]
    /// Rows that get a new cell (their cell's type changed).
    public var reload: [ID]

    public init(reconfigure: [ID] = [], reload: [ID] = []) {
        self.reconfigure = reconfigure
        self.reload = reload
    }

    /// The engine drew every changed row itself: no snapshot apply.
    public static var inPlace: PagedListRedraw { PagedListRedraw() }
}

/// How an engine's layout tells the list what it did (``PagedListRowEngine/attach(_:)``).
@MainActor
public final class PagedListEngineLink {
    var correctedHandler: ((CGFloat, UICollectionViewLayoutAttributes) -> Void)?
    var sizedHandler: ((UICollectionViewLayoutAttributes, CGFloat) -> Void)?
    var followsHandler: (() -> Bool)?

    init() {}

    /// The layout moved the offset by `delta` (its invalidation context's `contentOffsetAdjustment`)
    /// for a row that changed height above the reader.
    public func corrected(_ delta: CGFloat, _ attributes: UICollectionViewLayoutAttributes) {
        correctedHandler?(delta, attributes)
    }

    /// A row's cell gave the layout `height` for a row the layout had at `attributes`.
    public func sized(_ attributes: UICollectionViewLayoutAttributes, _ height: CGFloat) {
        sizedHandler?(attributes, height)
    }

    /// The list follows its newest row: a row above that changes height moves the rows above it (the
    /// host keeps the newest row on its bottom edge), not the reader's.
    public var followsNewest: Bool { followsHandler?() ?? false }
}

/// A list on PagedList whose rows an engine lays out and draws (``PagedListRowEngine``), held by a
/// UIKit host that owns its insets and the bottom edge (a composer and the keyboard), and whether the
/// newest row is followed (``followsNewest``). The list keeps a reader away from the newest end in
/// place through every update and layout pass, reads older rows ahead of them (``loadMore``) and
/// counts rows that arrive while they are away (``newest``).
@MainActor
public final class PagedListEngineList<Item: Identifiable & Equatable> where Item.ID: Sendable {
    let controller: PagedListController<Item, EmptyView>

    /// The list's scroll view: the host lays it out, sets its insets and moves it to the newest end.
    public var collectionView: PagedListCollectionView { controller.collectionView }

    /// A list whose rows `engine` lays out and draws. The engine owns the list (it is held weakly).
    public init<Engine: PagedListRowEngine>(direction: PagedListDirection, engine: Engine) where Engine.ID == Item.ID {
        controller = PagedListController(direction: direction, engine: engine)
    }

    /// Shows `items` (top to bottom), the older edge's state and the newer edge's (only for paging: an
    /// engine draws its own edge rows). `newerEdge` is `.more` while the host holds its newest rows on
    /// disk because the reader is far above them: rows that then land at the list's bottom are rows read
    /// back, not arrivals, and are not counted. Rows that came, went or changed height above a reader
    /// away from the newest end leave what they read where it was.
    public func update(items: [Item], edge: PagedListEdge, newerEdge: PagedListEdge = .end) {
        controller.update(items: items, edge: edge, newerEdge: newerEdge)
    }

    /// Asks for the older page: the list calls it while the reader is within ``readAheadScreens``
    /// of the older end and the edge is `.more`.
    public var loadMore: () -> Void {
        get { controller.loadMore }
        set { controller.loadMore = newValue }
    }

    /// Asks for the newer page: the list calls it while the reader is within ``readAheadScreens`` of
    /// the newest row shown and the newer edge is `.more`.
    public var loadNewer: () -> Void {
        get { controller.loadNewer }
        set { controller.loadNewer = newValue }
    }

    /// Rows that arrived at the newest end while it is out of the list (held behind the newer edge):
    /// counted in ``newest``'s `unseen`.
    public var beyondWindow: Int {
        get { controller.newest.beyondWindow }
        set { if controller.newest.beyondWindow != newValue { controller.newest.beyondWindow = newValue } }
    }

    /// Screens ahead of the older end at which the older page is asked for.
    public var readAheadScreens: CGFloat {
        get { controller.readAheadScreens }
        set { controller.readAheadScreens = newValue }
    }

    /// Whether the host follows the newest row (it keeps it on the bottom edge itself): the list keeps
    /// no reader's place and counts no arrivals then. Read on each update, layout pass and scroll
    /// step; when it turns true the arrivals counted so far are cleared. Unset, the host is taken
    /// as away from the newest row (the list keeps the reader and counts arrivals).
    public var follows: (() -> Bool)? {
        get { controller.hostFollowing }
        set {
            controller.hostFollowing = newValue
            controller.syncHostFollows()
        }
    }

    /// While set the list keeps no reader's place (the host moves the rows on purpose: a disclosure
    /// held while it opens). Cleared, the place is taken again from where the rows are.
    public var holdsPlace: Bool {
        get { controller.hostHoldsPlace }
        set { controller.setHostHoldsPlace(newValue) }
    }

    /// The host moved the rows on purpose (a jump, a find, the keyboard): the reader's place is taken
    /// again from where they are now.
    public func readerMoved() {
        controller.hostMovedReader()
    }

    /// Rows that arrived at the newest end while the reader was away (counted in each update), and
    /// whether they are away (from each scroll step). The host reads it after both, and on
    /// ``newestChanged``. Its `jump` does nothing here: the host jumps to the newest row itself and
    /// calls ``readerMoved()``.
    public var newest: PagedListNewest { controller.newest.value }

    /// Called when the list cleared ``newest``'s arrivals because the host's ``follows`` turned true
    /// (read after the host's own scroll handling, in a layout pass, or as an update starts), so a pill
    /// reads it again.
    public var newestChanged: (() -> Void)? {
        get { controller.onHostNewestChange }
        set { controller.onHostNewestChange = newValue }
    }

    /// Callbacks forwarded after the list's own handling, and only these: `willDisplay` and
    /// `didEndDisplaying` a cell, prefetch and its cancel, and the scroll view's `didScroll`,
    /// `willBeginDragging`, `willEndDragging`, `didEndDragging`, `didEndDecelerating`,
    /// `didEndScrollingAnimation`, `shouldScrollToTop`, `didScrollToTop` and
    /// `didChangeAdjustedContentInset`. Any other delegate method is not called.
    public weak var delegate: (any UICollectionViewDelegate & UICollectionViewDataSourcePrefetching)? {
        get { controller.forward }
        set { controller.forward = newValue }
    }

    /// What a lab or test learns as the list works.
    public var probe: PagedListProbe? {
        get { controller.probe }
        set { controller.probe = newValue }
    }

    /// The row id at `indexPath`.
    public func rowID(at indexPath: IndexPath) -> Item.ID? { controller.rowID(at: indexPath) }

    /// Where row `id` is in the list now.
    public func indexPath(of id: Item.ID) -> IndexPath? { controller.indexPath(of: id) }

    /// Updates applied (tests).
    public var applies: Int { controller.applies }
    /// Snapshot applies among them (tests: a changed row the engine drew in place applies none).
    public var snapshotApplies: Int { controller.snapshotApplies }
}
#endif
