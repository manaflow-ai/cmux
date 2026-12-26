#if os(iOS)
import SwiftUI
import UIKit

/// One trailing swipe action on a ``PagedList`` row (UIKit's own swipe: slide, full-swipe, haptic).
public struct PagedListAction {
    public var title: String
    public var systemImage: String
    public var tint: Color
    /// The row leaves the list (UIKit slides it out).
    public var removesRow: Bool
    /// A disabled action shows grey and does nothing when tapped (SwiftUI's `.disabled` on a swipe
    /// button); it is never the full swipe's.
    public var isEnabled: Bool
    public var handler: @MainActor () -> Void

    public init(_ title: String, systemImage: String, tint: Color, removesRow: Bool = false, isEnabled: Bool = true,
                handler: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.removesRow = removesRow
        self.isEnabled = isEnabled
        self.handler = handler
    }
}

/// How a ``PagedList`` draws its rows and sections (verify/paged-list.md, "Sections").
public enum PagedListAppearance: Sendable, Hashable {
    /// Rows edge to edge on the screen's background, drawing their own separators (the app's lists:
    /// Feed, chats, workspaces). Section headers are the plain list's.
    case plain
    /// The system's grouped rows (SwiftUI `Form`, `List` with `.insetGrouped`, Settings): rounded
    /// groups on the grouped background, system separators, header and footer text, the tap highlight.
    /// The screen draws the grouped background behind the list.
    case insetGrouped
}

/// One section of a ``PagedList``: its rows, and a header and footer that scroll with them. A
/// section shows a header while `header` is set and a footer while `footer` is set (an empty
/// section shows both); ``PagedList/pagedSectionHeader(_:)`` and
/// ``PagedList/pagedSectionFooter(_:)`` draw them as the screen likes, and redraw one when its
/// text or `info` changes. A row's id is unique across sections: a row whose id moves to another
/// section moves there.
public struct PagedListSection<Item: Identifiable>: Identifiable {
    public var id: String
    public var items: [Item]
    public var header: String?
    public var footer: String?
    /// What else a custom header or footer draws from (a count, a collapsed state): a change redraws it.
    public var info: AnyHashable?

    public init(_ id: String, items: [Item], header: String? = nil, footer: String? = nil, info: AnyHashable? = nil) {
        self.id = id
        self.items = items
        self.header = header
        self.footer = footer
        self.info = info
    }

    /// `items` (in the order they show) as sections, one per run of rows with the same `key`: the
    /// sections of a windowed ``PagedListModel`` whose rows carry their section (Needs You, Pinned,
    /// Recent), so only the rows in the window are held, whichever section they are in
    /// (verify/paged-list.md, "Sections and memory"). A key that comes back after another run is a
    /// section of its own (its id gets `#2`, `#3`, ...): a section's id is unique, and a row moved
    /// into the middle of another run splits it rather than leaving its place.
    public static func runs(of items: [Item], key: (Item) -> String, header: (String) -> String? = { _ in nil },
                            footer: (String) -> String? = { _ in nil }) -> [PagedListSection<Item>] {
        // Called on every change of a long list: the run's key is compared as a string and its rows
        // gathered apart, so a row costs its key and an append (no boxing, no section copy).
        var sections: [PagedListSection<Item>] = []
        var seen: [String: Int] = [:]
        var runKey: String?
        var run: [Item] = []
        func close() {
            guard let k = runKey else { return }
            let n = seen[k, default: 0] + 1
            seen[k] = n
            sections.append(PagedListSection(n == 1 ? k : "\(k)#\(n)", items: run, header: header(k), footer: footer(k), info: AnyHashable(k)))
        }
        for item in items {
            let k = key(item)
            if k != runKey {
                close()
                runKey = k
                run = []
            }
            run.append(item)
        }
        close()
        return sections
    }
}

/// What a custom section header or footer draws from (``PagedList/pagedSectionHeader(_:)``).
public struct PagedListSectionHead {
    /// The section's id.
    public let id: String
    /// Its header text (for a header) or footer text (for a footer).
    public let text: String
    public let info: AnyHashable?

    public init(id: String, text: String, info: AnyHashable?) {
        self.id = id
        self.text = text
        self.info = info
    }
}

/// How a list's rows answer its bottom edge moving: the keyboard, a composer that grows, a bar that
/// comes or goes (verify/paged-list.md, "Bottom edge").
public enum PagedListBottomPinning: Sendable, Hashable {
    /// The rows ride the bottom edge: a reader at the newest end of an `.up` list stays on it, any
    /// other reader keeps their distance to the edge, so what they read goes up with the keyboard
    /// (Messages, Telegram). The `.up` default.
    case ridesBottomEdge
    /// The rows stay where they are on screen; the edge covers or uncovers the bottom. The `.down`
    /// default.
    case keepsRows
}

/// What a screen's newest-rows indicator draws from (``PagedList/pagedNewestIndicator(_:)``): each
/// screen draws its own (a pill, a badge, nothing).
public struct PagedListNewest {
    /// Rows that arrived at the newest end since the reader left it.
    public var unseen: Int
    /// The reader is away from the newest end (more than half a screen; back within a quarter).
    public var isAway: Bool
    /// Takes the reader to the newest end (on the list's spring; at once with Reduce Motion).
    public var jump: @MainActor () -> Void

    public init(unseen: Int, isAway: Bool, jump: @escaping @MainActor () -> Void) {
        self.unseen = unseen
        self.isAway = isAway
        self.jump = jump
    }
}

/// The indicator's live state (the list writes it, the indicator's view observes it).
@MainActor
@Observable
final class PagedListNewestState {
    /// Arrivals the list saw while the reader was away.
    var arrived = 0
    /// Arrivals a windowed model kept out of the list (they never reached it).
    var beyondWindow = 0
    var isAway = false
    @ObservationIgnored var jump: @MainActor () -> Void = {}
    var value: PagedListNewest { PagedListNewest(unseen: arrived + beyondWindow, isAway: isAway, jump: jump) }
}

/// What a test or a lab learns from a ``PagedList`` as it works (nil in the app).
@MainActor
public final class PagedListProbe {
    /// A page or a live item landed: how far the row the reader was looking at moved on screen (pt),
    /// measured after the layout pass that placed it and the self-sizing that followed.
    public var pageLanded: ((_ shift: CGFloat, _ rows: Int) -> Void)?
    /// A landing that moved the row being read more than half a point, with what the update did: the
    /// row it kept, the restores it ran and the passes since (the lab keeps the worst one, so a
    /// failing stress case names the row and its cause).
    public var landingDetail: ((_ shift: CGFloat, _ detail: String) -> Void)?
    /// The reader started (true) or stopped (false) moving the list.
    public var scrolling: ((Bool) -> Void)?
    /// The row being read, after the last layout pass: the first row whose top is in view (a row cut
    /// by the top edge only when no row's top is), the row an update keeps still first.
    public internal(set) var readingID: AnyHashable?
    /// After every layout pass, while set: how far the row being read moved on screen beyond what
    /// the scroll explains (the person's drag or fling, the status bar's scroll to top, or the
    /// list's own deliberate moves: following the newest row, riding the bottom edge). 0 when
    /// nothing shifted; the stress bench fails on anything over half a point.
    public var frameShift: ((CGFloat) -> Void)?
    /// A frame that shifted more than half a point, with what the list was doing (the lab keeps the
    /// worst one, so a failing stress case names its cause).
    public var shiftDetail: ((_ shift: CGFloat, _ detail: String) -> Void)?
    /// The list slid to its newest end on its spring (a row arrived, or the indicator's jump), in
    /// this many display frames: more than one is an animation, not a jump.
    public var slid: ((_ frames: Int) -> Void)?
    /// Rows arrived at the newest end under a resting finger and wait for it to lift.
    public var held: ((_ rows: Int) -> Void)?

    public init() {}
}

/// The list's cell ids: one per row, the paging edges, and the list's own header and footer.
enum PagedListCellID<ID: Hashable & Sendable>: Hashable, Sendable {
    case row(ID)
    /// The older edge.
    case edge
    /// The newer edge of a windowed model (rows held on disk while the reader is deep).
    case newerEdge
    /// The view above every section (``PagedList/pagedHeader(_:)``).
    case listHeader
    /// The view below every section (``PagedList/pagedFooter(_:)``).
    case listFooter
}

/// The list's sections: the screen's (by id, and whether each draws a header and a footer, so a
/// header that comes or goes is a section the layout lays out again), and one each for the edges
/// and the list's header and footer, which are never grouped. Only the sections present are in the
/// list: a list of one section with no header and no edge has its rows in section 0.
enum PagedListSectionKey: Hashable, Sendable {
    case listHeader
    case edge
    case newerEdge
    case rows(String, header: Bool, footer: Bool)
    case listFooter
}

/// Which paging edge a view is for.
enum PagedListEnd: Sendable {
    case older, newer
}

/// The list pulled past its top edge (``PagedListController``'s `absorbsPastTop`).
enum PagedListPastTop {
    /// Whether a view that changed height is taken up by the offset: the list is past its top edge by
    /// more than half a point and the view comes before the row being read.
    static func absorbs(offset: CGFloat, insetTop: CGFloat, aboveReading: Bool) -> Bool {
        aboveReading && offset + insetTop < -0.5
    }
}

/// A list layout (UIKit's, for its swipe actions and native scrolling) that keeps what the reader
/// sees in place when a row above them changes height: a row that came in with an estimated height
/// and measured on its way into view, a reconfigure, a text-size change. UIKit's own layout moves
/// the rows under the reader by the difference (the "jump while scrolling up" every chat list has).
final class PagedListLayout: UICollectionViewCompositionalLayout {
    /// Corrections made (tests and the lab).
    private(set) var corrections = 0
    /// Each correction as it is made, with the row or section header it is for (the frame-shift
    /// measure tells it from a scroll).
    var corrected: ((CGFloat, UICollectionViewLayoutAttributes) -> Void)?
    /// Whether a view that starts at or below the reader's top edge is still corrected by the offset:
    /// the list's header above every section, for a `.down` list resting at its top
    /// (``PagedListController/absorbsAtTop(_:)``).
    var absorbs: ((UICollectionViewLayoutAttributes) -> Bool)?

    override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                      withOriginalAttributes original: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
        guard let collectionView else { return context }
        guard context.contentOffsetAdjustment == .zero else {
            // UIKit's own adjustment for this row: a correction for the measure, not a scroll.
            corrected?(context.contentOffsetAdjustment.y, preferred)
            return context
        }
        let delta = preferred.frame.height - original.frame.height
        guard abs(delta) > 0.25 else { return context }
        // The row starts above the reader's top edge: everything the reader sees is below it and would
        // move by `delta`. Move the viewport with it.
        let readerTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        guard original.frame.minY < readerTop - 0.5 || absorbs?(original) == true else { return context }
        context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
        corrections += 1
        corrected?(delta, preferred)
        return context
    }
}

/// A row's cell: a SwiftUI row (`UIHostingConfiguration`) whose height comes from the list's cache
/// when it was measured before for the same value, width and text size (no SwiftUI sizing pass and
/// no estimate to correct on the way back into view). A plain cell, not a list cell: a list cell
/// asks its hosting view for the separator inset on every layout (WorkspacesCollection measured a
/// third of the main thread in it); swipe actions come from the list layout all the same.
final class PagedListCell: UICollectionViewCell, PagedListSizingView {
    var sizing = PagedListSizing()

    override func prepareForReuse() {
        super.prepareForReuse()
        sizing = PagedListSizing()
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        sizing.fit(attributes) { super.preferredLayoutAttributesFitting($0) }
    }
}

/// A row's cell in an `.insetGrouped` list: a list cell, for the group's rounded corners, the system
/// separators and the grouped background with its tap highlight (``PagedListCell`` otherwise).
final class PagedListGroupedCell: UICollectionViewListCell, PagedListSizingView {
    var sizing = PagedListSizing()

    override func prepareForReuse() {
        super.prepareForReuse()
        sizing = PagedListSizing()
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        sizing.fit(attributes) { super.preferredLayoutAttributesFitting($0) }
    }
}

/// A section's header or footer: the system's text (``UIListContentConfiguration/header()``, which
/// takes the list's plain or grouped look) or the screen's own view, with its height kept like a row's.
final class PagedListHeadView: UICollectionViewListCell, PagedListSizingView {
    var sizing = PagedListSizing()

    override func prepareForReuse() {
        super.prepareForReuse()
        sizing = PagedListSizing()
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        sizing.fit(attributes) { super.preferredLayoutAttributesFitting($0) }
    }
}

/// A view the list sizes: its height from the list's cache when it was measured before for the same
/// value and width, and every size it gives the layout reported (``PagedListSizing``).
@MainActor
protocol PagedListSizingView: UICollectionReusableView {
    var sizing: PagedListSizing { get set }
}

/// How a row, header or footer gives the layout its height: a known height (no SwiftUI sizing pass,
/// no estimate to correct on the way back into view), or a measure the list keeps.
@MainActor
struct PagedListSizing {
    var knownHeight: ((CGFloat) -> CGFloat?)?
    var measured: ((CGFloat, CGFloat) -> Void)?
    /// Every size the view gives the layout, with the attributes the layout had for it: UIKit may
    /// move the offset for it outside a layout pass (a cell it prepares ahead of the scroll).
    var sized: ((UICollectionViewLayoutAttributes, CGFloat) -> Void)?

    func fit(_ attributes: UICollectionViewLayoutAttributes,
             measure: (UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let width = attributes.size.width
        if let height = knownHeight?(width) {
            let fitted = attributes.copy() as? UICollectionViewLayoutAttributes ?? attributes
            fitted.size = CGSize(width: width, height: height)
            sized?(attributes, height)
            return fitted
        }
        let fitted = measure(attributes)
        measured?(width, fitted.size.height)
        sized?(attributes, fitted.size.height)
        return fitted
    }
}

extension UIScrollView {
    /// How many screens of content lie between the viewport and the paging edge: the bottom of a
    /// `.down` list, the top of an `.up` one. Every paged list (``PagedList``, the chat transcript)
    /// asks for its next page by this one measure.
    public func pagedScreensToEdge(_ direction: PagedListDirection) -> CGFloat {
        let screen = bounds.height
        guard screen > 0 else { return .infinity }
        let distance: CGFloat = switch direction {
        case .down: contentSize.height + adjustedContentInset.bottom - (contentOffset.y + screen)
        case .up: contentOffset.y + adjustedContentInset.top
        }
        return max(0, distance) / screen
    }

    /// How many screens lie between the viewport and the newest end (the top of a `.down` list,
    /// the bottom of an `.up` one).
    public func pagedScreensToNewest(_ direction: PagedListDirection) -> CGFloat {
        pagedScreensToEdge(direction == .down ? .up : .down)
    }
}

/// The list's section provider, set once the controller exists (the layout is made before it).
@MainActor
final class PagedListLayoutBox {
    var section: ((Int, any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection?)?
}

/// The scroll view: tells its controller about each layout pass, where an `.up` list that follows its
/// newest row stays at the bottom (a keyboard, a rotation, a row that grew) and a short `.up` list
/// sits at the bottom.
final class PagedListCollectionView: UICollectionView {
    var willLayout: (() -> Void)?
    var didLayout: (() -> Void)?
    /// While a set of the offset runs, what it asked for (each outermost set numbered): UIKit may
    /// move the offset further inside it (rows above it sized as they came into view, with the
    /// content moved by as much), which is its correction, not the finger's or the fling's move.
    private(set) var offsetRequest: (serial: Int, from: CGFloat, y: CGFloat)?
    private var requests = 0

    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            let outer = offsetRequest == nil
            if outer {
                requests += 1
                offsetRequest = (requests, super.contentOffset.y, newValue.y)
            }
            super.contentOffset = newValue
            if outer { offsetRequest = nil }
        }
    }
    /// VoiceOver's three-finger scroll down at the top refreshes, as it does with `UIRefreshControl`.
    var accessibilityRefresh: (() -> Bool)?

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if direction == .up, accessibilityRefresh?() == true { return true }
        return super.accessibilityScroll(direction)
    }

    /// Inside a layout pass: an offset move now is the layout's or UIKit's own (a self-sized row's
    /// correction, a batch update), never the person's scroll, which moves it between passes.
    private(set) var laying = 0
    /// Inside the layer's layout, which runs `layoutSubviews` and then UIKit's own work after it.
    private(set) var layingLayer = 0

    override func layoutSubviews() {
        laying += 1
        defer { laying -= 1 }
        willLayout?()
        super.layoutSubviews()
        didLayout?()
    }

    /// The layer's layout ended (the outermost one): UIKit's own work after `layoutSubviews` is done.
    var didLayoutLayer: (() -> Void)?

    override func layoutSublayers(of layer: CALayer) {
        layingLayer += 1
        defer { layingLayer -= 1 }
        super.layoutSublayers(of: layer)
        if layingLayer == 1 { didLayoutLayer?() }
    }

    #if DEBUG
    /// A finger on the list in a unit test, which cannot touch the screen: the list reads as tracking,
    /// so a set of the offset is handled as the person's step (and each pass holds the reader as under
    /// a drag). Off, it is UIKit's own.
    var tracksInTests = false
    override var isTracking: Bool { tracksInTests || super.isTracking }
    #endif
}

/// The UIKit side of ``PagedList`` (verify/paged-list.md): a diffable list whose rows are SwiftUI,
/// which reads the next page ahead of the reader, never moves what they read when a page or a live row
/// lands, follows the newest row on a spring while the reader is there, and answers its bottom edge
/// moving the way ``PagedListBottomPinning`` says.
@MainActor
final class PagedListController<Item: Identifiable & Equatable, Row: View>: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching where Item.ID: Sendable {
    typealias CellID = PagedListCellID<Item.ID>

    let direction: PagedListDirection
    let appearance: PagedListAppearance
    let collectionView: PagedListCollectionView
    private let layout: PagedListLayout
    private var dataSource: UICollectionViewDiffableDataSource<PagedListSectionKey, CellID>!

    var row: (Item) -> Row
    var edgeView: (PagedListEdge, PagedListEnd) -> AnyView
    var swipeActions: ((Item) -> [PagedListAction])?
    /// A full swipe runs the first action (when it is enabled).
    var allowsFullSwipe = true
    /// The screen's own section header and footer views (nil: the system's text).
    var sectionHeader: ((PagedListSectionHead) -> AnyView)?
    var sectionFooter: ((PagedListSectionHead) -> AnyView)?
    /// The views above and below every section; set before ``update(sections:edge:newerEdge:)``.
    var listHeader: (() -> AnyView)?
    var listFooter: (() -> AnyView)?
    /// A tap on a row (nil: rows don't select; their own buttons take taps), and which rows take one.
    var onSelect: ((Item) -> Void)? {
        didSet { collectionView.allowsSelection = onSelect != nil }
    }
    var selectable: ((Item) -> Bool)?
    /// The reader left (true) or came back to (false) the newest end (``PagedListNewest/isAway``).
    var onAway: ((Bool) -> Void)?
    /// The smallest height of an `.insetGrouped` row (44, as a SwiftUI `Form`'s).
    var minRowHeight: CGFloat = 44
    /// The gap above each of the screen's sections but the first (nil: the look's own).
    var sectionSpacing: CGFloat?
    var loadMore: () -> Void = {}
    /// Reads the newer rows a windowed model holds on disk.
    var loadNewer: () -> Void = {}
    /// The row being read, as it changes (a windowed model keeps its window around it).
    var onReading: ((Item.ID) -> Void)?
    /// A windowed model's own jump to its newest rows (they may be on disk).
    var showNewest: (() -> Void)?
    var probe: PagedListProbe?
    var pinning: PagedListBottomPinning
    /// New rows at the newest end slide in on a spring while the reader is there.
    var animatesNewest = true
    var prefetch: (([Item]) -> Void)?
    var cancelPrefetch: (([Item]) -> Void)?
    /// Screens ahead of the edge at which the next page is asked for.
    var readAheadScreens: CGFloat = 2
    /// Rows keep their measured height while their value is the same; off for rows whose height
    /// depends on state outside the item.
    var cachesHeights = true
    /// The newest-rows indicator's state.
    let newest = PagedListNewestState()

    private var items: [Item.ID: Item] = [:]
    /// Every row, top to bottom, across the sections.
    private var order: [Item.ID] = []
    /// The sections as the list shows them: each one's key and its rows' count.
    private var shape: [SectionShape] = []
    private struct SectionShape: Equatable {
        var key: PagedListSectionKey
        var count: Int
    }
    /// Each screen section's header, footer and info, by section id.
    private var heads: [String: Head] = [:]
    private struct Head: Equatable {
        var header: String?
        var footer: String?
        var info: AnyHashable?
    }
    /// Section headers' and footers' heights as measured, for the text, info and width they were
    /// measured with.
    private var headHeights: [HeadKey: CGFloat] = [:]
    private struct HeadKey: Hashable {
        var id: String
        var footer: Bool
        var text: String
        var info: AnyHashable?
        var width: CGFloat
    }
    private var edge: PagedListEdge = .end
    private var newerEdge: PagedListEdge = .end
    private var showsEdge = false
    private var showsNewerEdge = false
    /// Each row's height as its cell measured it, with the value and width it was measured for: only
    /// that value at that width reads it back. A cell still drawing a row's old value can measure
    /// after the value changed (UIKit sizes the visible cells around the reconfigure); keyed by the
    /// row alone, that old height then sized the new value, and a row that grew on screen stayed
    /// at its old height for good (kit units 0ed39f9c: row 10 laid out at 60 pt, its content 82).
    private var heights: [Item.ID: KnownHeight] = [:]
    private struct KnownHeight {
        let width: CGFloat
        let height: CGFloat
        let item: Item
    }
    /// The reader is at the newest end: the top of a `.down` list, the bottom of an `.up` one.
    /// An `.up` list that follows stays at the bottom through every layout pass.
    private(set) var followsNewest = true
    private var loaded = false
    private var lastBoundsWidth: CGFloat = 0
    /// The viewport's bottom edge in window coordinates after the last layout pass.
    private var lastBottomEdge: CGFloat?
    private var bottomGap: CGFloat = 0
    private var readAheadQueued = false
    /// Where the reader is, from the end of the last layout pass: what the next pass puts back.
    private var kept: Anchor?
    /// A layout pass is putting the reader back (setting the offset lays out again).
    private var keeping = false
    /// A layout pass runs (an inset it changes calls back into it).
    private var laying = false
    /// The offset took up a change of the list header's height at the top (``absorbsAtTop(_:)``).
    private var absorbedHeader = false
    /// The list header's change of height at the top of a `.down` list since the last pass ended
    /// (``rowSized(_:_:)``): the pass takes it up in the offset when the layout did not.
    private var headerDelta: CGFloat = 0
    /// A snapshot is being applied and the reader put back: its layout passes are not frames anyone
    /// sees (the frame-shift measure samples once, after it).
    private var updating = false
    /// An update is putting the reader back with its own anchor: the layout passes inside it (the
    /// snapshot's, the restore's) place nothing themselves.
    private var placing = false
    /// Rows are landing at the newest end of an `.up` list (the spring takes it there, not a jump).
    private var arriving = false
    /// The status bar's scroll to top is running: it moves the list on purpose.
    private var scrollingToTop = false
    private var lastReported: Item.ID?
    private(set) var applies = 0
    /// Snapshots built whole, every section and row of the list (tests count them: a page that lands
    /// or a row that arrives changes the shown one in place).
    private(set) var fullSnapshots = 0
    /// The snapshot the last apply showed and its sections' rows (``changing(_:from:to:)``).
    private var shown: NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>?
    private var shownKeys: [(key: PagedListSectionKey, ids: [CellID])] = []
    private var refreshAction: (() async -> Void)?
    /// Pull to refresh under the search drawer (`ListPullToRefresh` says why not `UIRefreshControl`).
    private var pullToRefresh: ListPullToRefresh?
    private let spring = PagedListScrollSpring()

    // The frame-shift measure (only while `probe.frameShift` is set).
    private struct ShiftSample {
        var id: CellID
        var next: CellID?
        var gap: Int?
        /// The row's top, or its bottom for an `.up` list at its newest row.
        var bottom: Bool
        var windowY: CGFloat
        var width: CGFloat
        var offsetY: CGFloat
    }
    private var shiftSample: ShiftSample?
    /// What the scroll explains since the last sample, and the corrections UIKit still owes.
    private var ledger = PagedListShiftLedger()
    /// Counts every offset move the scroll explains (the finger, a fling, the list's own slide): a
    /// landing measured after one is judged per frame instead.
    private var explainedMoves = 0
    private var lastOffsetY: CGFloat = 0
    /// Depth of the list's own deliberate moves (explained) and corrections (not explained).
    private var ownMoves = 0
    private var corrections = 0
    /// The offset moves since the last sample and how the measure read each (the probe's detail).
    private var trail: [String] = []
    /// The previous sample's interval as the detail shows it (its source, trail and the correction
    /// UIKit still owed when it was taken): a shift can start in one interval and land in the next.
    private var previousInterval = ""
    /// Who moved the offset in an `n` move (no list callback, pass, update, finger or correction of ours): the
    /// UIKit frames under `scrollViewDidScroll`, with the size and insets then, for the probe's detail only.
    private var unclassifiedMover = ""
    private var lastContentHeight: CGFloat = 0
    private var lastInsets = UIEdgeInsets.zero
    /// Depth of the controller's own reads of the layout outside a pass (an anchor, the measure):
    /// UIKit may apply layout work it deferred inside one.
    private var querying = 0
    private var scrollDepth = 0
    /// Rows that arrived at the newest end under a resting finger: they slide in when it lifts, or
    /// count on the indicator when a drag starts instead.
    private var heldArrivals = 0
    /// The last offset set whose own part the measure counted as the scroll.
    private var countedRequest = 0
    /// How far rows that arrived at the newest end while the person scrolled there (held out of view)
    /// moved that end: the list still counts as at its newest end within this, and slides on to
    /// them when the scroll ends.
    private var heldHeight: CGFloat = 0
    /// While the reader scrolls: the row under the reader's top edge and its top on screen as drawn
    /// when a layout pass starts.
    private var passHold: (id: CellID, top: CGFloat)?
    /// The row being read when the list was last laid out outside an anchored update (the frame the
    /// reader saw): the first row whose top is in view (``firstReadable()``), or an `.up` list's lowest
    /// row at its newest end. An update keeps it still first
    /// (``PagedListAnchorPick/candidates(count:reading:straddles:)``).
    private var passReading: CellID?
    /// How that pass read it: by its bottom (an `.up` list at its newest end) or by its top. An anchor
    /// taken the other way does not start from it: an `.up` list that reached its newest end after the
    /// pass (a fling's last step) keeps its lowest row's bottom, as Messages does, not the top row's
    /// bottom, which would drop the newest row under the composer by a row that grew (review r2 of
    /// #71347, M2).
    private var passReadingFromBottom = false
    /// In UIKit's own work after a layout pass, inside the layer's layout: the layout's corrections
    /// and the offset's moves (``didLayoutLayer()``).
    private var layerCorrected: CGFloat = 0
    private var layerMoved: CGFloat = 0

    init(direction: PagedListDirection, appearance: PagedListAppearance = .plain, row: @escaping (Item) -> Row,
         edgeView: @escaping (PagedListEdge, PagedListEnd) -> AnyView) {
        self.direction = direction
        self.appearance = appearance
        self.row = row
        self.edgeView = edgeView
        pinning = direction == .up ? .ridesBottomEdge : .keepsRows
        let box = PagedListLayoutBox()
        layout = PagedListLayout { index, environment in
            box.section?(index, environment) ?? Self.plainSection(environment)
        }
        collectionView = PagedListCollectionView(frame: .zero, collectionViewLayout: layout)
        super.init()
        box.section = { [weak self] index, environment in self?.layoutSection(index, environment) }
        layout.absorbs = { [weak self] attributes in self?.absorbsAtTop(attributes) ?? false }
        layout.corrected = { [weak self] delta, attributes in
            guard let self else { return }
            self.ledger.corrected(delta, item: self.ledgerKey(attributes))
            if !self.updating, self.collectionView.laying == 0, self.collectionView.layingLayer > 0 { self.layerCorrected += delta }
            self.note(self.collectionView.laying > 0 ? "AL" : self.collectionView.layingLayer > 0 ? "AS" : "A", delta)
        }
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        collectionView.allowsSelection = false
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        // A tap on the status bar goes to the newest end, which is the bottom of an `.up` list.
        collectionView.scrollsToTop = direction == .down

        let rowCell = UICollectionView.CellRegistration<PagedListCell, Item.ID> { [weak self] cell, _, id in
            self?.configure(cell, id)
        }
        let groupedCell = UICollectionView.CellRegistration<PagedListGroupedCell, Item.ID> { [weak self] cell, _, id in
            self?.configure(cell, id)
        }
        let edgeCell = UICollectionView.CellRegistration<UICollectionViewCell, Int> { [weak self] cell, _, which in
            guard let self else { return }
            let end: PagedListEnd = which == 0 ? .older : .newer
            let view = self.edgeView(end == .older ? self.edge : self.newerEdge, end)
            cell.contentConfiguration = UIHostingConfiguration { view }.margins(.all, 0)
            cell.backgroundConfiguration = .clear()
        }
        let chromeCell = UICollectionView.CellRegistration<PagedListCell, CellID> { [weak self] cell, _, id in
            self?.configureChrome(cell, id)
        }
        let grouped = appearance == .insetGrouped
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, id -> UICollectionViewCell? in
            switch id {
            case .row(let rowID):
                return grouped ? view.dequeueConfiguredReusableCell(using: groupedCell, for: indexPath, item: rowID)
                    : view.dequeueConfiguredReusableCell(using: rowCell, for: indexPath, item: rowID)
            case .edge: return view.dequeueConfiguredReusableCell(using: edgeCell, for: indexPath, item: 0)
            case .newerEdge: return view.dequeueConfiguredReusableCell(using: edgeCell, for: indexPath, item: 1)
            case .listHeader, .listFooter: return view.dequeueConfiguredReusableCell(using: chromeCell, for: indexPath, item: id)
            }
        }
        let header = UICollectionView.SupplementaryRegistration<PagedListHeadView>(elementKind: UICollectionView.elementKindSectionHeader) {
            [weak self] view, _, indexPath in self?.configureHead(view, footer: false, at: indexPath)
        }
        let footer = UICollectionView.SupplementaryRegistration<PagedListHeadView>(elementKind: UICollectionView.elementKindSectionFooter) {
            [weak self] view, _, indexPath in self?.configureHead(view, footer: true, at: indexPath)
        }
        dataSource.supplementaryViewProvider = { view, kind, indexPath in
            view.dequeueConfiguredReusableSupplementary(using: kind == UICollectionView.elementKindSectionFooter ? footer : header, for: indexPath)
        }
        spring.target = { [weak self] in self?.newestOffset ?? 0 }
        spring.current = { [weak self] in self?.collectionView.contentOffset.y ?? 0 }
        spring.holds = { [weak self] in self?.collectionView.isTracking ?? false }
        spring.apply = { [weak self] y in self?.moveOffset(to: y) }
        spring.limits = { [weak self] in
            guard let self else { return 0 ... 0 }
            // Laid out first: a pass still owed (a row that changed) moves the newest end.
            collectionView.layoutIfNeeded()
            let top = -collectionView.adjustedContentInset.top
            return top ... max(top, maxOffsetY)
        }
        spring.finished = { [weak self] frames in
            guard let self else { return }
            // The slide ends at the newest end: the list follows it from here.
            self.followsNewest = true
            self.heldArrivals = 0
            self.heldHeight = 0
            self.newest.arrived = 0
            self.probe?.slid?(frames)
        }
        newest.jump = { [weak self] in self?.jumpToNewest() }
        collectionView.willLayout = { [weak self] in self?.willLayout() }
        collectionView.didLayout = { [weak self] in self?.didLayout() }
        collectionView.didLayoutLayer = { [weak self] in self?.didLayoutLayer() }
        collectionView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: PagedListCollectionView, _: UITraitCollection) in
            self?.textSizeChanged()
        }
    }

    // MARK: Rows

    private func configure(_ cell: UICollectionViewCell & PagedListSizingView, _ id: Item.ID) {
        if !stale.isEmpty { stale.remove(id) }
        guard let item = items[id] else { return }
        let row = row
        if appearance == .insetGrouped {
            // The system's row: its margins and minimum height, as a SwiftUI `Form` row has them, on
            // the grouped cell background (with its tap highlight).
            cell.contentConfiguration = UIHostingConfiguration { row(item) }.minSize(width: nil, height: minRowHeight)
            cell.backgroundConfiguration = .listCell()
        } else {
            cell.contentConfiguration = UIHostingConfiguration { row(item) }.margins(.all, 0)
            // Clear, and the plain list's grey while a selectable row is pressed.
            cell.configurationUpdateHandler = { cell, state in
                var background = UIBackgroundConfiguration.clear()
                if state.isHighlighted || state.isSelected { background.backgroundColor = .systemGray4 }
                cell.backgroundConfiguration = background
            }
        }
        var sizing = PagedListSizing()
        sizing.sized = { [weak self] attributes, height in self?.rowSized(attributes, height) }
        if cachesHeights {
            sizing.knownHeight = { [weak self] width in
                guard let known = self?.heights[id], known.width == width, known.item == item else { return nil }
                return known.height
            }
            // The value this cell draws: a measure is of it, whatever the row's value is by then.
            sizing.measured = { [weak self] width, height in self?.heights[id] = KnownHeight(width: width, height: height, item: item) }
        }
        cell.sizing = sizing
    }

    /// The list's own header or footer (``PagedList/pagedHeader(_:)``): measured each time, as it
    /// can change from outside the rows.
    private func configureChrome(_ cell: PagedListCell, _ id: CellID) {
        guard let view = (id == .listHeader ? listHeader : listFooter)?() else { return }
        cell.contentConfiguration = UIHostingConfiguration { view }.margins(.all, 0)
        cell.backgroundConfiguration = .clear()
        var sizing = PagedListSizing()
        sizing.sized = { [weak self] attributes, height in self?.rowSized(attributes, height) }
        cell.sizing = sizing
    }

    /// Draws the list's header or footer again (the screen drew new values into it): it resizes
    /// itself, and a change above the reader keeps what they read in place, as a row's does.
    func redrawChrome() {
        for id in [CellID.listHeader, .listFooter] {
            guard let indexPath = dataSource.indexPath(for: id),
                  let cell = collectionView.cellForItem(at: indexPath) as? PagedListCell else { continue }
            configureChrome(cell, id)
        }
    }

    /// A section's header or footer: the screen's view, or the system's text for the list's look.
    private func configureHead(_ view: PagedListHeadView, footer: Bool, at indexPath: IndexPath) {
        guard case .rows(let id, _, _)? = dataSource.sectionIdentifier(for: indexPath.section), let head = heads[id],
              let text = footer ? head.footer : head.header else { return }
        let context = PagedListSectionHead(id: id, text: text, info: head.info)
        if let custom = footer ? sectionFooter : sectionHeader {
            let drawn = custom(context)
            view.contentConfiguration = UIHostingConfiguration { drawn }
        } else {
            var content = footer ? UIListContentConfiguration.footer() : UIListContentConfiguration.header()
            content.text = text
            view.contentConfiguration = content
        }
        view.backgroundConfiguration = .clear()
        view.accessibilityIdentifier = "\(collectionView.accessibilityIdentifier ?? "pagedList").\(footer ? "footer" : "header").\(id)"
        var sizing = PagedListSizing()
        sizing.sized = { [weak self] attributes, height in self?.rowSized(attributes, height) }
        let info = head.info
        sizing.knownHeight = { [weak self] width in
            self?.headHeights[HeadKey(id: id, footer: footer, text: text, info: info, width: width)]
        }
        sizing.measured = { [weak self] width, height in
            self?.headHeights[HeadKey(id: id, footer: footer, text: text, info: info, width: width)] = height
        }
        view.sizing = sizing
    }

    /// A section of the list: the screen's sections in the list's look, with a header and a footer
    /// when they have one; the edges and the list's own header and footer plain and ungrouped.
    ///
    /// The layout asks for every section again on every invalidation that changes the data (each
    /// apply), so a section is built once per look (header, footer, first) and environment and
    /// copied after: building a list section from its configuration for each of a few hundred
    /// sections on every apply held the main thread (PagedList stress, up-medium-sections: 280-390 ms
    /// a second of hitches, against 2-8 for the same flood in one section).
    private func layoutSection(_ index: Int, _ environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let key = dataSource.sectionIdentifier(for: index)
        let look: SectionLook
        if case .rows(_, let header, let footer)? = key {
            look = SectionLook(rows: true, header: header, footer: footer, first: index == firstRowsSection, spacing: sectionSpacing)
        } else {
            look = SectionLook(rows: false, header: false, footer: false, first: false, spacing: nil)
        }
        let place = SectionEnvironment(environment)
        if place != builtFor {
            builtFor = place
            built.removeAll(keepingCapacity: true)
        }
        if let section = built[look], let copy = section.copy() as? NSCollectionLayoutSection { return copy }
        let section = look.rows ? makeSection(look, environment) : Self.plainSection(environment)
        built[look] = section
        return section.copy() as? NSCollectionLayoutSection ?? section
    }

    /// What a section's layout is built from: whether it holds the screen's rows, its header and
    /// footer, and whether it is the first of the screen's sections (no gap above it).
    private struct SectionLook: Hashable {
        var rows: Bool
        var header: Bool
        var footer: Bool
        var first: Bool
        var spacing: CGFloat?
    }

    /// The parts of the layout environment a list section is built for: the container's size and
    /// insets and the traits (text size, size class, scale, direction).
    private struct SectionEnvironment: Equatable {
        var size: CGSize
        var insets: NSDirectionalEdgeInsets
        var traits: UITraitCollection

        init(_ environment: any NSCollectionLayoutEnvironment) {
            size = environment.container.effectiveContentSize
            insets = environment.container.effectiveContentInsets
            traits = environment.traitCollection
        }
    }

    /// Sections built per look, for ``builtFor``.
    private var built: [SectionLook: NSCollectionLayoutSection] = [:]
    private var builtFor: SectionEnvironment?
    /// The index of the first of the screen's sections (nil: none), as of the last update.
    private var firstRowsSection: Int?

    private func makeSection(_ look: SectionLook, _ environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let header = look.header, footer = look.footer
        var config = UICollectionLayoutListConfiguration(appearance: appearance == .insetGrouped ? .insetGrouped : .plain)
        config.backgroundColor = .clear
        // A plain list's rows draw their own separators (a list separator asks each hosted row for
        // its inset on every layout); grouped rows use the system's.
        config.showsSeparators = appearance == .insetGrouped
        config.headerMode = header ? .supplementary : .none
        config.footerMode = footer ? .supplementary : .none
        if appearance == .plain { config.headerTopPadding = 0 }
        // Trailing only: a rightward swipe from the leading edge belongs to the team sidebar.
        config.leadingSwipeActionsConfigurationProvider = nil
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeConfiguration(at: indexPath) }
        let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        if let spacing = look.spacing {
            // The gap between the screen's sections, none above the first.
            section.contentInsets.top = look.first ? 0 : spacing
        }
        return section
    }

    private static func plainSection(_ environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.backgroundColor = .clear
        config.showsSeparators = false
        config.headerMode = .none
        config.headerTopPadding = 0
        return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
    }

    /// The start of each section in the list's flat order of cells (rows, edges, the list's header
    /// and footer), as the collection view has them now: the anchor and the shift measure compare
    /// rows' places across sections by it.
    ///
    /// Kept from one apply of the data source to the next: it changes only there, and it was counted
    /// again on every call, a walk of every section's count through the collection view several times
    /// a layout pass and once per row the layout corrected (``ledgerKey(_:)``). On a list of a few
    /// hundred sections under a flood that held the main thread (PagedList stress, up-medium-sections:
    /// the UI test's query timed out or the main thread stayed busy 30 s; 300-500 ms a second of
    /// hitches in the sections cases, against 2-8 for the same flood in one section).
    private func sectionStarts() -> [Int] {
        if let starts = keptStarts, starts.count == collectionView.numberOfSections { return starts }
        var starts: [Int] = []
        starts.reserveCapacity(collectionView.numberOfSections)
        var at = 0
        for section in 0 ..< collectionView.numberOfSections {
            starts.append(at)
            at += collectionView.numberOfItems(inSection: section)
        }
        keptStarts = starts
        keptTotal = at
        return starts
    }

    /// ``sectionStarts()`` as of the last apply (nil: count again), and the cells in all.
    private var keptStarts: [Int]?
    private var keptTotal = 0

    /// The cells in `section`, from the kept starts.
    private func count(inSection section: Int, _ starts: [Int]) -> Int {
        (section + 1 < starts.count ? starts[section + 1] : keptTotal) - starts[section]
    }

    private func flat(_ indexPath: IndexPath, _ starts: [Int]) -> Int {
        indexPath.section < starts.count ? starts[indexPath.section] + indexPath.item : indexPath.item
    }

    private func indexPath(flat: Int, _ starts: [Int]) -> IndexPath? {
        guard flat >= 0, flat < keptTotal, !starts.isEmpty else { return nil }
        // The last section starting at or before `flat` (starts ascend; an empty section shares its start).
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= flat { low = mid } else { high = mid - 1 }
        }
        let item = flat - starts[low]
        return item < count(inSection: low, starts) ? IndexPath(item: item, section: low) : nil
    }

    /// The ledger's key for a row (its place in the flat order) or a section header or footer
    /// (negative): a correction is matched to the size it pays by it.
    private func ledgerKey(_ attributes: UICollectionViewLayoutAttributes) -> Int {
        let indexPath = attributes.indexPath
        guard attributes.representedElementCategory == .cell else {
            return -1 - (indexPath.section * 2 + (attributes.representedElementKind == UICollectionView.elementKindSectionFooter ? 1 : 0))
        }
        return flat(indexPath, sectionStarts())
    }

    /// A row's cell gave the layout its size: one that differs from what the layout had, for a row
    /// starting above the reader's top edge, is corrected by the offset (by UIKit, or by
    /// ``PagedListLayout``) to keep what the reader sees in place.
    private func rowSized(_ attributes: UICollectionViewLayoutAttributes, _ height: CGFloat) {
        let delta = height - attributes.size.height
        guard abs(delta) > 0.25 else { return }
        let above = attributes.frame.minY < readerTop - 0.5
        ledger.sized(item: ledgerKey(attributes), by: delta, aboveReader: above)
        note(above ? "m" : "m_", delta)
        if !above, direction == .down, followsNewest, !placing,
           collectionView.contentOffset.y <= newestOffset + 0.5,
           dataSource.itemIdentifier(for: attributes.indexPath) == .listHeader {
            headerDelta += delta
        }
    }

    /// The newest row's id (the top of a `.down` list, the bottom of an `.up` one).
    private func newestID(in ids: [Item.ID]) -> Item.ID? { direction == .down ? ids.first : ids.last }

    /// Shows `given` (top to bottom) and both edges' states. Rows whose value changed are drawn
    /// again in place; rows that came or went above the reader leave what they read where it was;
    /// rows that arrive at the newest end while the reader is there slide in.
    func update(items given: [Item], edge newEdge: PagedListEdge, newerEdge newNewerEdge: PagedListEdge = .end) {
        update(sections: [PagedListSection("", items: given)], edge: newEdge, newerEdge: newNewerEdge)
    }

    /// Shows `given` sections (top to bottom, each with its rows top to bottom) and both edges'
    /// states, as ``update(items:edge:newerEdge:)`` does for one: a section header or footer whose
    /// text or info changed is drawn again in place, and sections, headers and rows that come or go
    /// above the reader leave what they read where it was.
    ///
    /// At most one snapshot reaches the data source a display frame: after one applies, the updates in
    /// the rest of that frame wait, and the last of them shows on the next frame (each one
    /// holds every section, so the last holds the ones before it). Under the sections stress load the
    /// model flushed changes about 23 times a second, and the SwiftUI redraws around the list handed
    /// it sections again between them: each apply diffed and laid out the whole list.
    func update(sections given: [PagedListSection<Item>], edge newEdge: PagedListEdge, newerEdge newNewerEdge: PagedListEdge = .end) {
        if loaded, appliedThisFrame {
            pendingUpdate = PendingUpdate(sections: given, edge: newEdge, newerEdge: newNewerEdge)
            deferredUpdates += 1
            runFrameLink()
            return
        }
        pendingUpdate = nil
        show(sections: given, edge: newEdge, newerEdge: newNewerEdge)
    }

    /// The update a frame's earlier one held back (``update(sections:edge:newerEdge:)``).
    private struct PendingUpdate {
        var sections: [PagedListSection<Item>]
        var edge: PagedListEdge
        var newerEdge: PagedListEdge
    }
    private var pendingUpdate: PendingUpdate?
    /// A snapshot reached the data source since the last display frame.
    private var appliedThisFrame = false
    private var frameLink: CADisplayLink?
    /// Updates held back to the next frame (tests).
    private(set) var deferredUpdates = 0

    private func runFrameLink() {
        if let frameLink {
            frameLink.isPaused = false
            return
        }
        let link = CADisplayLink(target: PagedListFrameTick(self), selector: #selector(PagedListFrameTick.tick(_:)))
        link.add(to: .main, forMode: .common)
        frameLink = link
    }

    /// A display frame: the update held back shows now; with none, the link rests until the next apply.
    fileprivate func frameTick() {
        appliedThisFrame = false
        if let pending = pendingUpdate {
            pendingUpdate = nil
            show(sections: pending.sections, edge: pending.edge, newerEdge: pending.newerEdge)
        }
        if !appliedThisFrame { frameLink?.isPaused = true }
    }

    private func show(sections given: [PagedListSection<Item>], edge newEdge: PagedListEdge, newerEdge newNewerEdge: PagedListEdge) {
        // SwiftUI hands the list its sections whenever the screen around it redraws, often with
        // nothing changed: compare them with the last ones first, without the tables below.
        let input = UpdateInput(edge: newEdge, newerEdge: newNewerEdge, listHeader: listHeader != nil,
                                listFooter: listFooter != nil, edgeHasEndView: edgeHasEndView)
        if loaded, input == lastInput, Self.same(given, lastGiven) { return }
        lastInput = input
        lastGiven = given
        // The diffable data source raises on a repeated id (a row or a section): a source that sends
        // one twice shows it once (the first).
        var seenSections = Set<String>()
        var newSections: [(key: PagedListSectionKey, ids: [Item.ID])] = []
        newSections.reserveCapacity(given.count)
        var newHeads: [String: Head] = [:]
        newHeads.reserveCapacity(given.count)
        var newOrder: [Item.ID] = []
        newOrder.reserveCapacity(order.count)
        // The new rows by id, which also tells a repeated id (the first one stays).
        var next: [Item.ID: Item] = [:]
        next.reserveCapacity(items.count)
        var changed: [CellID] = []
        querying += 1
        var stillQuerying = true
        defer { if stillQuerying { querying -= 1 } }
        for section in given where seenSections.insert(section.id).inserted {
            var ids: [Item.ID] = []
            ids.reserveCapacity(section.items.count)
            for item in section.items where next[item.id] == nil {
                ids.append(item.id)
                // A changed row's cached height stays until its cell measures the new value: the cache reads
                // a height back only for the value it was measured for (``KnownHeight``), one rule for a row
                // that changed on screen and one that changed away.
                if let old = items[item.id], old != item {
                    changed.append(.row(item.id))
                }
                next[item.id] = item
            }
            newOrder += ids
            newSections.append((.rows(section.id, header: section.header != nil, footer: section.footer != nil), ids))
            newHeads[section.id] = Head(header: section.header, footer: section.footer, info: section.info)
        }
        let edgeChanged = newEdge != edge
        let newerEdgeChanged = newNewerEdge != newerEdge
        let newShowsEdge = newEdge != .end || edgeHasEndView
        let newShowsNewerEdge = newNewerEdge != .end
        // The list's sections in order: its header, the newest end's edge, the rows' sections, the
        // older edge, its footer (an `.up` list has its older edge on top).
        var keys: [(key: PagedListSectionKey, ids: [CellID])] = []
        if listHeader != nil { keys.append((.listHeader, [.listHeader])) }
        let olderAtTop = direction == .up
        let edges: (top: (PagedListSectionKey, CellID)?, bottom: (PagedListSectionKey, CellID)?) = olderAtTop
            ? (newShowsEdge ? (.edge, .edge) : nil, newShowsNewerEdge ? (.newerEdge, .newerEdge) : nil)
            : (newShowsNewerEdge ? (.newerEdge, .newerEdge) : nil, newShowsEdge ? (.edge, .edge) : nil)
        if let top = edges.top { keys.append((top.0, [top.1])) }
        keys += newSections.map { ($0.key, $0.ids.map { CellID.row($0) }) }
        if let bottom = edges.bottom { keys.append((bottom.0, [bottom.1])) }
        if listFooter != nil { keys.append((.listFooter, [.listFooter])) }
        let newShape = keys.map { SectionShape(key: $0.key, count: $0.ids.count) }
        let changedHeads = newHeads.compactMap { id, head in heads[id].map { $0 != head ? id : nil } ?? nil }
        // Rows a windowed model brings back from disk at its newer edge are not new: only rows that
        // land while the list holds its newest rows arrive.
        let heldNewest = newerEdge == .end
        edge = newEdge
        newerEdge = newNewerEdge
        guard newOrder != order || newShape != shape || !changed.isEmpty || !changedHeads.isEmpty
            || edgeChanged || newerEdgeChanged || !loaded else { return }
        let rowsChanged = newOrder != order || newShape != shape
        let distanceBefore = distanceToNewest

        // Rows that arrived at the newest end: the rows now on the newest side of the old newest row.
        let oldNewest = newestID(in: order)
        var arrivals = 0
        if loaded, heldNewest, let oldNewest, oldNewest != newestID(in: newOrder), let at = newOrder.firstIndex(of: oldNewest) {
            arrivals = direction == .down ? at : newOrder.count - 1 - at
        }
        let animates = animatesNewest && !UIAccessibility.isReduceMotionEnabled
        // A finger on the list, or a fling still moving it, holds the rows under it: rows that arrive
        // then land out of view, and slide in when the finger lifts or the fling ends at the newest
        // end (the spring never fights the scroll).
        let follows = followsNewest && !collectionView.isTracking && !collectionView.isDecelerating
        // A `.down` list following its newest row keeps the rows in place too, then slides to the
        // new top; an `.up` one slides to the new bottom (the rows below the reader are new).
        let slidesDown = direction == .down && follows && arrivals > 0 && animates
        // An `.up` list at its newest row stays on it after each layout pass, except while rows arrive
        // and its slide runs: then it keeps its rows too, so a page or rows landing or leaving above
        // (a full window dropping its oldest row) don't move them (rows that arrive below move
        // nothing above).
        // A `.down` list mid-slide keeps its rows the same way (the new rows above it can change).
        let holdsForSlide = follows && (spring.isRunning || (direction == .up && arrivals > 0))
        // An `.up` list at its newest end keeps its lowest row's bottom where it is, as Messages does:
        // a change above pushes the older rows up, never the newest down.
        // Rows that changed height (an edit) count too: mid-scroll or mid-slide, no layout pass after
        // the update keeps the reader (`keepReader` waits for the scroll to end), and UIKit's own
        // self-sizing move keeps a different edge than the reader's.
        // An edge that changes state changes its height too (the failure, with its Try Again, is taller
        // than the spinner): above the rows of an `.up` list read at its oldest end, it moved every row
        // the reader sees, and under a finger nothing put them back (review r3 of #45778, finding M4).
        let edgeResized = (edgeChanged && showsEdge && newShowsEdge) || (newerEdgeChanged && showsNewerEdge && newShowsNewerEdge)
        let anchor = (rowsChanged || !changed.isEmpty || !changedHeads.isEmpty || edgeResized) && loaded && (!follows || slidesDown || holdsForSlide)
            ? captureAnchor(fromBottom: direction == .up && followsNewest) : nil
        // What the last apply showed (the rows of `items`, the edges it showed), read before the new
        // state replaces it: cheaper than reading the data source's snapshot back into a set.
        let edgeShown = loaded && showsEdge
        let newerEdgeShown = loaded && showsNewerEdge
        items = next
        order = newOrder
        shape = newShape
        firstRowsSection = newShape.firstIndex { if case .rows = $0.key { true } else { false } }
        heads = newHeads
        showsEdge = newShowsEdge
        showsNewerEdge = newShowsNewerEdge
        // Heights of rows that left go once they outnumber the rows (a row that comes back with the
        // same value and width measures the same, so one kept meanwhile is still right): filtering on
        // every change cost a pass over every row's height.
        if rowsChanged, heights.count > 2 * max(64, next.count) { heights = heights.filter { next[$0.key] != nil } }
        if !changedHeads.isEmpty || headHeights.count > 4 * max(16, newHeads.count) {
            headHeights = headHeights.filter { key, _ in
                newHeads[key.id].map { key.text == (key.footer ? $0.footer : $0.header) && key.info == $0.info } ?? false
            }
        }

        // A changed row was in the old `items`, so the last apply showed it.
        var reconfigure = changed
        if edgeChanged, edgeShown, newShowsEdge { reconfigure.append(.edge) }
        if newerEdgeChanged, newerEdgeShown, newShowsNewerEdge { reconfigure.append(.newerEdge) }
        // Only rows' values changed (the same rows in the same sections, the same edges): the data
        // source keeps what it has, and the changed rows draw their new values in their cells. A whole
        // snapshot apply diffs every row of the list (about 6 ms a change under the sections stress
        // load) to tell it what it already knows.
        let contentOnly = loaded && !rowsChanged && !edgeChanged && !newerEdgeChanged
        var snapshot = NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>()
        if !contentOnly {
            // A page that lands at an end, a row that arrives, a section that comes or goes, an edge
            // that changes state: the shown snapshot changes where the sections did. A whole one of
            // every section and row only when the sections changed order, or most of them changed.
            if loaded, let shown, let changedInPlace = Self.changing(shown, from: shownKeys, to: keys) {
                snapshot = changedInPlace
            } else {
                fullSnapshots += 1
                for (key, ids) in keys {
                    snapshot.appendSections([key])
                    snapshot.appendItems(ids, toSection: key)
                }
            }
            self.shown = nil
        }
        // What the list shows after the apply, without the rows to draw again (the next change starts
        // from it, and would draw them again too).
        let showing = snapshot
        if !contentOnly { snapshot.reconfigureItems(reconfigure) }
        applies += 1
        // The new rows' move to the newest end is the slide (or, without motion, the jump) below,
        // the list's own: the layout pass doesn't pin them first.
        arriving = direction == .up && follows && arrivals > 0
        note(anchor == nil ? "@n" : "@a\(changed.count)", 0)
        stillQuerying = false
        querying -= 1
        updating = true
        // With an anchor this update alone places the reader. A pass inside it that kept the reader too
        // fought the restore: with no place taken before the update it took one with the rows already
        // moved, and the keepReader below put them back there, undoing the restore (kit units 0ed39f9c,
        // PagedListCutRowAnchorTests: restore `r'+22`, then keepReader `r'-22`, the rows under a cut
        // row that grew moved 22 pt). The stack's 450e7e4f, same rule.
        placing = anchor != nil
        // No diff animation: a page lands out of view, or under a reader who stays put; rows that
        // arrive at the newest end slide in on the list's spring below.
        keptStarts = nil
        if contentOnly {
            redrawRows(reconfigure)
        } else {
            dataSource.apply(snapshot, animatingDifferences: false)
            stale.removeAll()
            shown = showing
            shownKeys = keys
            // A whole-list diff and layout ran: the next update with sections waits for the next frame.
            appliedThisFrame = true
            runFrameLink()
        }
        keptStarts = nil
        if !changedHeads.isEmpty { redrawHeads(Set(changedHeads)) }
        collectionView.layoutIfNeeded()
        arriving = false
        // Rows that came or went: put the reader back now, also mid-fling (an `.up` list's older page
        // lands above a reader who is still scrolling into it).
        var used = anchor.flatMap { restore($0) }
        // A restore that moved the offset far (a page or a section that landed above the reader) shows
        // rows the layout has only estimated: laid out, they size themselves, and those between the
        // reader's top edge and the kept row push it down by their growth in the next pass, which
        // keeps nothing mid-scroll or mid-slide (stress run 47274065618, the sections cases: after
        // `r-1285`, the next pass moved the row being read 293 pt, the sum of the rows above it that
        // sized). Lay them out here and put the reader back again, until the row stays.
        if let anchor, used != nil {
            for _ in 0 ..< 4 {
                collectionView.layoutIfNeeded()
                let before = collectionView.contentOffset.y
                guard let again = restore(anchor) else { break }
                used = again
                if abs(collectionView.contentOffset.y - before) <= 0.25 { break }
            }
        }
        let landingTrail = probe?.landingDetail == nil ? "" : trail.joined(separator: ",")
        placing = false
        // The update placed the reader with its own anchor: the place kept from before it is older
        // (taken a pass earlier, its reading row from the pass before that) and may keep another row,
        // which then moves the row this restore kept by whatever the update changed between the two
        // (stress run 46594251393, STRESS-down-fast-huge: a landing moved the reader 203 pt). The
        // place is taken again from where the update left the reader.
        if used != nil { kept = nil }
        keepReader()
        if !loaded, direction == .up { scrollToNewest() }
        updating = false
        if arrivals > 0, followsNewest, !follows {
            heldHeight += max(0, distanceToNewest - distanceBefore)
        }
        loaded = true
        // An `.up` list at its newest row: the measure follows the lowest row (``referenceRow()``,
        // which ``readingSample()`` leaves to it), and no pass reads it again while the slide runs, so
        // the next update's restore kept the row an older pass read instead. Rows that sized between
        // the two moved the row measured by their growth (stress run 47297433279, up-medium-inserts:
        // `r+400`, then the lowest row moved 170 pt, the 74 and 96 pt rows above the kept one). The
        // restore keeps the row the measure follows.
        if direction == .up, followsNewest, used != nil { takePassReading() }
        // The state this update leaves is what the next frame draws: measure it once, here.
        sampleShift(from: "update")
        if arrivals > 0 {
            if follows {
                if animates {
                    spring.run(from: collectionView.contentOffset.y)
                } else {
                    scrollToNewest()
                }
            } else if followsNewest, collectionView.isTracking, !collectionView.isDragging {
                // A finger rests on the list at its newest end: the rows stay under it (the anchor
                // held them) and the new ones slide in when it lifts (the spring waits for it). A
                // drag that starts instead counts them on the indicator.
                heldArrivals += arrivals
                probe?.held?(arrivals)
                spring.run(from: collectionView.contentOffset.y, jump: !animates)
            } else {
                newest.arrived += arrivals
            }
        }
        if rowsChanged { reportShift(used, trail: landingTrail) }
        queueReadAhead()
    }

    /// `snapshot` (showing `old`) changed to show `new`, where they differ: the sections the two
    /// share at both ends stay as they are, and only those between change (a page that lands at the
    /// older end, a row that arrives at the newest, a section that comes, goes or changes rows). Nil
    /// when the sections that stay changed order, or the change spans most of the list: a whole
    /// snapshot then.
    private static func changing(_ snapshot: NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>,
                                 from old: [(key: PagedListSectionKey, ids: [CellID])],
                                 to new: [(key: PagedListSectionKey, ids: [CellID])]) -> NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>? {
        let shared = min(old.count, new.count)
        var head = 0
        while head < shared, old[head].key == new[head].key, old[head].ids == new[head].ids { head += 1 }
        var tail = 0
        while tail < shared - head, old[old.count - 1 - tail].key == new[new.count - 1 - tail].key,
              old[old.count - 1 - tail].ids == new[new.count - 1 - tail].ids { tail += 1 }
        let oldMiddle = old[head ..< old.count - tail]
        let newMiddle = new[head ..< new.count - tail]
        var snapshot = snapshot
        if oldMiddle.isEmpty, newMiddle.isEmpty { return snapshot }
        guard oldMiddle.count + newMiddle.count <= max(16, (old.count + new.count) / 4) else { return nil }
        var oldIDs: [PagedListSectionKey: [CellID]] = [:]
        for section in oldMiddle { oldIDs[section.key] = section.ids }
        let newKeys = Set(newMiddle.map(\.key))
        // Sections in both keep their order (a section that moved: a whole snapshot).
        guard oldMiddle.map(\.key).filter(newKeys.contains) == newMiddle.map(\.key).filter({ oldIDs[$0] != nil }) else { return nil }
        var newIDs: [PagedListSectionKey: [CellID]] = [:]
        for section in newMiddle { newIDs[section.key] = section.ids }
        // Rows and sections that go first, so a row that moves to another section is in one at a time.
        for section in oldMiddle {
            guard let ids = newIDs[section.key] else {
                snapshot.deleteSections([section.key])
                continue
            }
            if !section.ids.isEmpty, !ids.starts(with: section.ids), !ids.reversed().starts(with: section.ids.reversed()) {
                snapshot.deleteItems(section.ids)
            }
        }
        // The first section that stays, before which a new first section goes.
        var previous: PagedListSectionKey? = head > 0 ? new[head - 1].key : nil
        let firstStaying = oldMiddle.first { newKeys.contains($0.key) }?.key ?? (tail > 0 ? old[old.count - tail].key : nil)
        for section in newMiddle {
            if let was = oldIDs[section.key] {
                if was.isEmpty || section.ids.starts(with: was) {
                    snapshot.appendItems(Array(section.ids.dropFirst(was.count)), toSection: section.key)
                } else if section.ids.reversed().starts(with: was.reversed()) {
                    snapshot.insertItems(Array(section.ids.dropLast(was.count)), beforeItem: was[0])
                } else {
                    snapshot.appendItems(section.ids, toSection: section.key)
                }
            } else {
                if let previous {
                    snapshot.insertSections([section.key], afterSection: previous)
                } else if let firstStaying {
                    snapshot.insertSections([section.key], beforeSection: firstStaying)
                } else {
                    snapshot.appendSections([section.key])
                }
                snapshot.appendItems(section.ids, toSection: section.key)
            }
            previous = section.key
        }
        return snapshot
    }

    /// Whether `.end` shows a row (an end label).
    var edgeHasEndView = false

    /// Rows whose value changed with no apply while no cell on screen showed them: a cell made
    /// ahead of showing draws the new value as it shows (``collectionView(_:willDisplay:forItemAt:)``).
    private var stale = Set<Item.ID>()

    /// Draws changed rows' new values without a snapshot apply: a cell on screen now, one made
    /// ahead of showing as it shows, and one not made yet when the data source makes it.
    private func redrawRows(_ ids: [CellID]) {
        for id in ids {
            guard case .row(let rowID) = id, let indexPath = dataSource.indexPath(for: id) else { continue }
            if let cell = collectionView.cellForItem(at: indexPath) as? UICollectionViewCell & PagedListSizingView {
                configure(cell, rowID)
            } else {
                stale.insert(rowID)
            }
        }
    }

    /// What the last update was given (``update(sections:edge:newerEdge:)`` skips the same again).
    private struct UpdateInput: Equatable {
        var edge: PagedListEdge
        var newerEdge: PagedListEdge
        var listHeader: Bool
        var listFooter: Bool
        var edgeHasEndView: Bool
    }
    private var lastInput: UpdateInput?
    private var lastGiven: [PagedListSection<Item>] = []

    /// The same sections: ids, heads and rows, in order (no hashing, no tables).
    private static func same(_ a: [PagedListSection<Item>], _ b: [PagedListSection<Item>]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) where x.id != y.id || x.header != y.header || x.footer != y.footer
            || x.info != y.info || x.items != y.items {
            return false
        }
        return true
    }

    /// Draws the headers and footers of `ids` again (their text or info changed) and has the layout
    /// size them again, inside the update that keeps the reader in place.
    private func redrawHeads(_ ids: Set<String>) {
        let snapshot = dataSource.snapshot()
        let kinds = [UICollectionView.elementKindSectionHeader, UICollectionView.elementKindSectionFooter]
        // The layout's own kind of context (the compositional layout's is its own subclass).
        guard let context = (PagedListLayout.invalidationContextClass as? NSObject.Type)?.init()
            as? UICollectionViewLayoutInvalidationContext else { return }
        var invalidated = false
        for (section, key) in snapshot.sectionIdentifiers.enumerated() {
            guard case .rows(let id, let header, let footer) = key, ids.contains(id) else { continue }
            let indexPath = IndexPath(item: 0, section: section)
            for kind in kinds where kind == UICollectionView.elementKindSectionHeader ? header : footer {
                if let view = collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? PagedListHeadView {
                    configureHead(view, footer: kind == UICollectionView.elementKindSectionFooter, at: indexPath)
                }
                context.invalidateSupplementaryElements(ofKind: kind, at: [indexPath])
                invalidated = true
            }
        }
        if invalidated { layout.invalidateLayout(with: context) }
    }

    // MARK: Keeping the reader in place

    /// The rows being read, in list order, each with its top in window coordinates (a banner or a
    /// search drawer that moves the whole list counts as moving them).
    private struct Anchor {
        struct Row {
            var id: CellID
            var index: Int
            var windowY: CGFloat
            /// `windowY` is the row's bottom, not its top.
            var bottom = false
        }
        var rows: [Row]
        /// The rows' bottoms, lowest first (an `.up` list at its newest end), not their tops.
        var fromBottom = false
        /// The first row is cut by the reader's top edge. It counts as above the reader, as it does
        /// for the layout's own correction (``PagedListLayout``): ``restore(_:shiftedBy:deliberate:)``
        /// keeps the rows below it still, so a change of its height does not move what is read.
        /// Keeping its top still instead moved every row under it by the change, the list at rest
        /// (#47121 step d20b5519, video frames 351-352: the straddling row grew a line and the rows
        /// read moved down 20 pt).
        var straddles = false
        /// The position in `rows` of the row being read when the list was last laid out
        /// (``PagedListController/passReading``), when it is among them: the restore tries it first.
        var reading: Int?
        /// The row being read: the one the restore keeps first (the lab's Remove, Move and Grow act on
        /// it, and `onReading` reports it), not a row cut by the top edge.
        var id: CellID? { candidates.first.map { rows[$0].id } }
        /// The positions the restore tries, in order.
        var candidates: [Int] { PagedListAnchorPick.candidates(count: rows.count, reading: reading, straddles: straddles) }
    }

    private var readerTop: CGFloat { collectionView.contentOffset.y + collectionView.adjustedContentInset.top }

    /// The rows on screen whose bottom is below the reader's top edge (the first is the one being read),
    /// or, `fromBottom`, those whose top is above the bottom edge, lowest first, by their bottoms.
    private func captureAnchor(fromBottom: Bool = false) -> Anchor? {
        querying += 1
        defer { querying -= 1 }
        let starts = sectionStarts()
        if fromBottom {
            let bottom = bottomEdgeY
            var rows: [Anchor.Row] = []
            for indexPath in collectionView.indexPathsForVisibleItems.sorted().reversed() {
                guard let attributes = collectionView.layoutAttributesForItem(at: indexPath),
                      attributes.frame.minY < bottom - 0.5,
                      let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
                rows.append(Anchor.Row(id: id, index: flat(indexPath, starts), windowY: windowY(attributes, bottom: true), bottom: true))
            }
            return rows.isEmpty ? nil : Anchor(rows: rows, fromBottom: true, reading: readingIndex(in: rows, fromBottom: true))
        }
        let top = readerTop
        var rows: [Anchor.Row] = []
        var straddles = false
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let attributes = collectionView.layoutAttributesForItem(at: indexPath),
                  attributes.frame.maxY > top + 0.5,
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if rows.isEmpty { straddles = attributes.frame.minY < top - 0.5 }
            rows.append(Anchor.Row(id: id, index: flat(indexPath, starts), windowY: windowY(attributes)))
        }
        return rows.isEmpty ? nil
            : Anchor(rows: rows, straddles: straddles && rows.count > 1, reading: readingIndex(in: rows, fromBottom: false))
    }

    /// Where the row the last pass read (``passReading``) is among an anchor's rows, when that pass read
    /// it the way the anchor is taken (by its bottom or by its top).
    private func readingIndex(in rows: [Anchor.Row], fromBottom: Bool) -> Int? {
        guard passReadingFromBottom == fromBottom else { return nil }
        return rows.firstIndex { $0.id == passReading }
    }

    private func windowY(_ attributes: UICollectionViewLayoutAttributes, bottom: Bool = false) -> CGFloat {
        collectionView.convert(CGPoint(x: 0, y: bottom ? attributes.frame.maxY : attributes.frame.minY), to: nil).y
    }

    private func windowY(of id: CellID, bottom: Bool = false) -> CGFloat? {
        guard let indexPath = dataSource.indexPath(for: id),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return nil }
        return windowY(attributes, bottom: bottom)
    }

    /// The list's bottom edge in content coordinates (above the keyboard, an accessory, a bar).
    private var bottomEdgeY: CGFloat {
        collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
    }

    /// Puts the reader back: the first row of `anchor`, in its candidates' order (the row being read
    /// first), that is still in the list and kept its place among the others goes back to where it was
    /// on screen, moved by `shift` (the bottom edge's move, when the rows ride it). A row that left
    /// (removed, filtered out) or moved (to the newest end, re-sorted) is skipped: following it would
    /// carry the reader away. Returns the row used.
    @discardableResult
    private func restore(_ anchor: Anchor, shiftedBy shift: CGFloat = 0, deliberate: Bool = false) -> Anchor.Row? {
        // The anchored rows still in the list, in screen order, each with its position in the anchor.
        let starts = sectionStarts()
        let survivors = anchor.rows.indices.compactMap { at in
            dataSource.indexPath(for: anchor.rows[at].id).map { (at: at, row: anchor.rows[at], item: flat($0, starts)) }
        }
        guard !survivors.isEmpty else { return nil }
        func stable(_ i: Int) -> Bool {
            // A multi-row anchor needs a surviving neighbour to prove that its row stayed in
            // place. A window recenter or section replacement can leave one anchored row while
            // moving it thousands of points. Restoring that lone survivor carries the old reader
            // position into the new window and is the source of the large landing shifts.
            guard survivors.count > 1 else { return anchor.rows.count == 1 }
            let j = i + 1 < survivors.count ? i + 1 : i - 1
            return PagedListAnchorPick.keptItsPlace(oldGap: survivors[j].row.index - survivors[i].row.index,
                                                   newGap: survivors[j].item - survivors[i].item)
        }
        let order = anchor.candidates
        guard let pick = order.lazy.compactMap({ at in survivors.firstIndex { $0.at == at } }).first(where: stable).map({ survivors[$0].row }),
              let now = windowY(of: pick.id, bottom: anchor.fromBottom) else { return nil }
        let delta = now - (pick.windowY + shift)
        note(order.first.map { anchor.rows[$0].id == pick.id } == true ? "r" : "r'", delta)
        guard abs(delta) > 0.25 else { return pick }
        if deliberate { moveOffset(to: collectionView.contentOffset.y + delta) } else { correctOffset(by: delta) }
        return pick
    }

    /// After every layout pass: whatever moved the rows (a page or a live row landing, a row above
    /// that grew, a removal, a banner or drawer above the list, the keyboard, a rotation, a text size
    /// change), the row being read goes back to where it was, before the frame is drawn. Not while
    /// the reader scrolls, not at the newest end (the list follows it), and not while the status
    /// bar's scroll to top runs. Chrome calls this scroll anchoring.
    private func keepReader() {
        guard !keeping else { return }
        keeping = true
        defer { keeping = false }
        // While the reader scrolls the place isn't kept between passes (the scroll moves it; each
        // pass keeps it within itself, `holdAcrossPass`); it is taken again when the scroll ends.
        let reading = collectionView.isTracking || collectionView.isDecelerating || scrollingToTop
        guard loaded, !reading, !followsNewest, !spring.isRunning, collectionView.window != nil else {
            kept = nil
            return
        }
        if let kept { restore(kept) }
        takePlace()
    }

    /// Remembers where the reader is now.
    private func takePlace() {
        // The row being read as the list is now: a place taken at the end of a scroll (its last step
        // can carry the row the last pass read past the top edge) or inside a pass (before the pass's
        // own reading) would keep a row the restore no longer reads.
        takePassReading()
        kept = followsNewest ? nil : captureAnchor()
        if case .row(let id)? = kept?.id {
            probe?.readingID = AnyHashable(id)
            report(id)
        }
    }

    private func report(_ id: Item.ID) {
        guard let onReading, id != lastReported else { return }
        lastReported = id
        onReading(id)
    }

    /// Reports how far the anchored row moved, after the run loop turn in which its self-sizing settled.
    private func reportShift(_ row: Anchor.Row?, trail landingTrail: String = "") {
        guard let probe else { return }
        let rows = order.count
        guard let row else {
            probe.pageLanded?(0, rows)
            return
        }
        let movesAtLanding = explainedMoves
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.collectionView.layoutIfNeeded()
            // While the reader scrolls or the list slides, that moves the row between the landing and
            // this turn (also a fling that ended in between, or a slide that ran one frame): the
            // per-frame measure (`frameShift`) judges those landings, not this one.
            let scrolling = self.collectionView.isTracking || self.collectionView.isDecelerating
                || self.spring.isRunning || self.explainedMoves != movesAtLanding
            let now = scrolling ? nil : self.windowY(of: row.id, bottom: row.bottom)
            let shift = now.map { abs($0 - row.windowY) } ?? 0
            if shift > 0.5, let detail = probe.landingDetail {
                // The row the update kept, where it went, the update's own restores and offset moves,
                // and the passes since (the interval before the last sample, then the one open now).
                detail(shift, "row=\(row.id) index=\(row.index) moved=\((now ?? row.windowY) - row.windowY) "
                    + "update=\(landingTrail) prev=\(self.previousInterval) since=\(self.trail.joined(separator: ",")) "
                    + "reading=\(self.passReading.map { "\($0)" } ?? "nil") rows=\(rows)")
            }
            probe.pageLanded?(shift, rows)
        }
    }

    // MARK: Moving the offset

    /// A move the list makes on purpose (following the newest row, riding the bottom edge): the
    /// frame-shift measure counts it as explained.
    private func moveOffset(to y: CGFloat) {
        guard abs(collectionView.contentOffset.y - y) > 0.01 else { return }
        ownMoves += 1
        collectionView.contentOffset.y = y
        ownMoves -= 1
    }

    /// A move that cancels a shift (putting the reader back): not explained, so a correction that
    /// misses shows up in the measure.
    private func correctOffset(by delta: CGFloat) {
        corrections += 1
        collectionView.contentOffset.y += delta
        corrections -= 1
    }

    private var maxOffsetY: CGFloat {
        max(-collectionView.adjustedContentInset.top,
            collectionView.contentSize.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
    }

    /// The offset at the newest end.
    private var newestOffset: CGFloat {
        direction == .up ? maxOffsetY : -collectionView.adjustedContentInset.top
    }

    /// How far the viewport is from the newest end (0 there).
    private var distanceToNewest: CGFloat {
        direction == .up ? maxOffsetY - collectionView.contentOffset.y : collectionView.contentOffset.y - newestOffset
    }

    private func scrollToNewest() {
        moveOffset(to: newestOffset)
    }

    /// Keeps an `.up` list that follows its newest row on it after a layout pass. Riding the bottom
    /// edge (the keyboard, a composer that grew) is the list's own move; the rest cancels what moved
    /// the newest row (a page or a row above that changed the content's height), a correction: the
    /// reader sees nothing move, so the shift measure counts nothing for it.
    private func stayOnNewest(edgeMove: CGFloat?) {
        // The edge moving up by d (d < 0) takes the rows up with it: an offset move of -d (or, for a
        // short list sitting on the edge, its top inset's).
        if let edgeMove { ledger.explain(-edgeMove) }
        let delta = newestOffset - collectionView.contentOffset.y
        guard abs(delta) > 0.01 else { return }
        correctOffset(by: delta)
    }

    /// The newest-rows indicator's jump: a windowed model brings its newest rows back first.
    private func jumpToNewest() {
        showNewest?()
        followsNewest = true
        newest.arrived = 0
        if newest.isAway {
            newest.isAway = false
            onAway?(false)
        }
        heldHeight = 0
        // A fling still running would drive the offset too: stop it where it is.
        if collectionView.isDecelerating { collectionView.setContentOffset(collectionView.contentOffset, animated: false) }
        if UIAccessibility.isReduceMotionEnabled || !animatesNewest {
            scrollToNewest()
        } else {
            spring.run(from: collectionView.contentOffset.y)
        }
    }

    /// The viewport's bottom edge in window coordinates (the keyboard, an accessory, a bar).
    private var bottomEdge: CGFloat {
        collectionView.convert(CGPoint(x: 0, y: collectionView.bounds.maxY - collectionView.adjustedContentInset.bottom), to: nil).y
    }

    /// While the reader scrolls (a finger or a fling), each layout pass keeps the row under the
    /// reader's top edge where it was drawn: a pass that moves it (rows above that changed height out
    /// of view, a window that moved) puts it back in the same pass. Between passes the scroll moves
    /// it, which is the scroll. Updates keep their own anchor; at rest `keepReader` keeps it.
    /// A `.down` list's slide to new rows at its top does the same: the rows it reveals above size
    /// themselves as they come into view, and must not push the rows below down (the spring carries
    /// the correction and slides on).
    private func willLayout() {
        passHold = nil
        // The cells as drawn sit against the offset before UIKit's corrections that this pass lays
        // out (rows above that sized outside a pass): holding them against the corrected offset
        // would correct a second time.
        let drawnOffset = ledger.takeDrawnOffset(collectionView.contentOffset.y)
        let scrolling = collectionView.isTracking || collectionView.isDecelerating
        let sliding = direction == .down && spring.isRunning
        guard loaded, !updating, !keeping, !laying,
              sliding || (scrolling && !followsNewest && !spring.isRunning) else { return }
        let top = drawnOffset + collectionView.adjustedContentInset.top
        // The row being read, as the rest of the list reads it (``firstReadable()``): the first row whose
        // top is in view, the row cut by the top edge only when no row's top is. Holding the cut row's top
        // undid the layout's own correction when that row changed height mid-scroll (it moves the offset
        // by the change, for a row that starts above the top edge), and moved every row below by it.
        var best: (id: CellID, minY: CGFloat)?
        var cut: (id: CellID, minY: CGFloat)?
        // The cells as drawn: their frames are the last pass's (the layout may already hold the next).
        for cell in collectionView.visibleCells where cell.frame.maxY > top + 0.5 {
            let isCut = cell.frame.minY < top - 0.5
            guard isCut ? (cut == nil || cell.frame.minY < cut!.minY) : (best == nil || cell.frame.minY < best!.minY),
                  let indexPath = collectionView.indexPath(for: cell),
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if isCut { cut = (id, cell.frame.minY) } else { best = (id, cell.frame.minY) }
        }
        if let hold = best ?? cut { passHold = (hold.id, hold.minY - drawnOffset) }
    }

    /// One device pixel in points.
    private var pixel: CGFloat { 1 / max(1, collectionView.traitCollection.displayScale) }

    private func holdAcrossPass() {
        guard let hold = passHold else { return }
        passHold = nil
        guard let indexPath = dataSource.indexPath(for: hold.id), let cell = collectionView.cellForItem(at: indexPath) else { return }
        let delta = (cell.frame.minY - collectionView.contentOffset.y) - hold.top
        // The hold reads drawn cell frames, the layout places rows at fractions of a point: a pixel's
        // difference between the two is rounding, and correcting it moved the row a pixel the other
        // way (stress run 47335945181, down-medium-sections mid-fling: `L+124.3,c+0.3`, 0.83 pt with
        // the fling's own pixel snap).
        if abs(delta) > pixel + 0.01 { correctOffset(by: delta) }
    }

    /// Each layout pass: a short `.up` list sits at the bottom; an `.up` list that follows its newest
    /// row stays on it (keyboard, rotation, a row that grew); otherwise the bottom edge's move is
    /// answered as `pinning` says, and the reader is kept.
    private func didLayout() {
        guard !keeping, !laying else {
            passHold = nil
            return
        }
        laying = true
        defer { laying = false }
        let header = headerDelta
        headerDelta = 0
        // Inside an update that keeps the reader with its own anchor, the update places them once its
        // layout is done; this pass only sizes (the bottom gap below). The bottom edge's move waits for
        // the next pass, which answers it.
        let places = !placing
        if places { holdAcrossPass() } else { passHold = nil }
        let width = collectionView.bounds.width
        let edgeNow = collectionView.window == nil ? nil : bottomEdge
        let edgeMove: CGFloat? = {
            guard let edgeNow, let lastBottomEdge, abs(width - lastBoundsWidth) < 0.5, abs(edgeNow - lastBottomEdge) > 0.5 else { return nil }
            return edgeNow - lastBottomEdge
        }()
        defer {
            if places {
                lastBoundsWidth = width
                lastBottomEdge = edgeNow
                takePassReading()
            }
            sampleShift(from: "layout")
        }
        if direction == .up {
            let insets = collectionView.adjustedContentInset
            let room = collectionView.bounds.height - (insets.top - bottomGap) - insets.bottom
            let gap = max(0, (room - collectionView.contentSize.height).rounded(.down))
            if abs(gap - bottomGap) > 0.5 {
                // The gap first: changing the inset calls back into this pass.
                let change = gap - bottomGap
                bottomGap = gap
                collectionView.contentInset.top += change
            }
        }
        guard places else { return }
        guard loaded, !collectionView.isTracking else {
            keepReader()
            return
        }
        if direction == .up, followsNewest {
            if !collectionView.isDecelerating, !spring.isRunning, !arriving { stayOnNewest(edgeMove: edgeMove) }
            kept = nil
        } else if let edgeMove, pinning == .ridesBottomEdge, !followsNewest, let kept, !keeping {
            // The bottom edge moved (the keyboard, a composer that grew): what the reader sees goes
            // with it, as in Messages.
            keeping = true
            restore(kept, shiftedBy: edgeMove, deliberate: true)
            keeping = false
            takePlace()
        } else {
            keepReader()
        }
        // The header sized in this pass and the layout's correction did not take it up (stress run
        // 47324708378, down-medium-sections: trail `m_-88.0` with no `A`, the rows moved 88 pt): the
        // pass puts the rows back itself, before the frame is drawn.
        if abs(header) > 0.25, !absorbedHeader, direction == .down, followsNewest,
           !spring.isRunning, !collectionView.isDecelerating {
            correctOffset(by: header)
            absorbedHeader = true
        }
        if absorbedHeader {
            absorbedHeader = false
            // The header shrank with the list at its top: the rows stayed and the offset went above the
            // top. The list slides back to its top on its spring, a move of its own.
            if direction == .down, followsNewest, !spring.isRunning, !collectionView.isTracking,
               collectionView.contentOffset.y < newestOffset - 0.5 {
                spring.run(from: collectionView.contentOffset.y)
            }
        }
    }

    /// A `.down` list resting at its newest end (its top) whose list header changes height: the offset
    /// takes up the change, as it does for a row above the reader, so the rows under the header stay
    /// where they are read. Otherwise UIKit moved every row on screen by the change (stress run
    /// 47307589448, down-medium-sections: the lab's tiles header went from 184 to 96 pt and the rows
    /// moved 88 pt). Not while the person scrolls or the list slides: those move the rows anyway. Inside
    /// an update too, unless its anchor places the reader (``placing``): the header redrawn just before
    /// the update (``redrawChrome()``) sizes in that update's pass, and skipping every update left the
    /// change to UIKit (stress run 47314400972: still 88 pt, trail `m_-88.0`, no correction).
    private func absorbsAtTop(_ attributes: UICollectionViewLayoutAttributes) -> Bool {
        if absorbsPastTop(attributes) { return true }
        guard direction == .down, followsNewest, loaded, !placing, !spring.isRunning,
              !collectionView.isTracking, !collectionView.isDecelerating,
              attributes.representedElementCategory == .cell,
              dataSource.itemIdentifier(for: attributes.indexPath) == .listHeader else { return false }
        absorbedHeader = true
        return true
    }

    /// The person pulls the list past its top edge (the offset above the top inset, rubber-banding): the
    /// reader's top is above every view, so none counts as above the reader, and a view above the row
    /// being read that changes height moved that row by its change. The offset takes it up, as for a row
    /// above the reader. Stress run 47393789191, up-fast-edits at offset -44.7: trail `m_+22.0` three
    /// times with no offset move, the row read moved 66 pt; 47393777151, down-medium-sections at offset
    /// -56.7: `m_+64.3` taken up by 64.0, 0.67 pt.
    private func absorbsPastTop(_ attributes: UICollectionViewLayoutAttributes) -> Bool {
        guard loaded, !passReadingFromBottom, let passReading,
              let reading = dataSource.indexPath(for: passReading) else { return false }
        let indexPath = attributes.indexPath
        let before = attributes.representedElementCategory == .cell
            ? indexPath < reading
            : attributes.representedElementKind == UICollectionView.elementKindSectionHeader
                ? indexPath.section <= reading.section : indexPath.section < reading.section
        return PagedListPastTop.absorbs(offset: collectionView.contentOffset.y, insetTop: collectionView.adjustedContentInset.top,
                                        aboveReading: before)
    }

    /// The layer's layout ended: a correction the layout made in UIKit's own work after the pass (its
    /// sample already taken) and UIKit paid there too is settled, not left owed. Left owed, the
    /// person's next step paid it as UIKit's correction, and the next pass undid that step.
    private func didLayoutLayer() {
        defer {
            layerCorrected = 0
            layerMoved = 0
        }
        if layerCorrected == 0 {
            // UIKit paid a cell's own sizing above the reader (`sized`) inside the layer's layout, with no
            // layout correction announced: settled, and the pixel UIKit's snap left it short is put back in
            // the same frame (stress run 47665098872, down-medium-sections mid-fling: `m+84.3,L+84.0`,
            // pending 84.33 left owed, 0.67 pt).
            let owed = ledger.pending
            guard owed * layerMoved > 0, abs(owed - layerMoved) <= 0.5 else { return }
            ledger.settle(layerMoved)
            let short = owed - layerMoved
            if abs(short) > 0.01, abs(short) <= pixel + 0.01 { correctOffset(by: short) }
            return
        }
        guard layerCorrected * layerMoved > 0 else { return }
        ledger.settle(abs(layerMoved) < abs(layerCorrected) ? layerMoved : layerCorrected)
    }

    /// Notes the row being read as this pass leaves the list (``passReading``): the row the frame-shift
    /// measure follows, so the restore keeps the row the measure reads.
    private func takePassReading() {
        guard loaded else { return }
        querying += 1
        let reference = referenceRow()
        passReading = reference?.id
        passReadingFromBottom = reference?.bottom ?? false
        querying -= 1
    }

    private func textSizeChanged() {
        heights.removeAll()
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        keepReader()
        if followsNewest { scrollToNewest() }
    }

    // MARK: Measuring layout shift

    /// The frame-shift measure (``PagedListProbe/frameShift``): the row being read at the end of the
    /// last pass, where it is now, less what the scroll explains. Skipped across a rotation, and
    /// when that row left or moved (a removal or move is not a shift of what is read).
    private func sampleShift(from source: String) {
        guard !updating else { return }
        guard loaded, collectionView.window != nil else {
            // Off screen (or before the first page) nothing is measured, but the interval still ends:
            // left open, a correction owed here took the person's first step on return for UIKit's.
            ledger.reset()
            return
        }
        guard let report = probe?.frameShift else {
            // No measure (the app's lists): the ledger's interval still ends here, as it does when one
            // samples. Its `pending` decides whether an offset move pays UIKit's correction (`pays`,
            // which the next pass holds the reader against): a correction made inside a pass is never
            // paid, and left pending it took the person's next steps the same way for UIKit's, which
            // the pass then undid (review of 39dd5d0c on #45778: the list stuck under the finger).
            ledger.reset()
            return
        }
        let width = collectionView.bounds.width
        querying += 1
        // After an update the measure follows the row the next update's restore keeps first, until a
        // layout pass reads the row being read again: following the first readable row instead, it
        // judged a second update before the next pass by a row that update's restore did not keep
        // (review of #71347, M4: a fling carried the row being read past the top edge).
        let current = source == "update" ? (readingSample() ?? referenceRow()) : referenceRow()
        querying -= 1
        let offsetY = collectionView.contentOffset.y
        defer {
            shiftSample = current.map { ShiftSample(id: $0.id, next: $0.next, gap: $0.gap, bottom: $0.bottom, windowY: $0.windowY, width: width, offsetY: offsetY) }
            if probe?.shiftDetail != nil {
                previousInterval = "\(source):\(trail.joined(separator: ","))/pending=\(ledger.pending)"
            }
            ledger.reset()
            trail.removeAll(keepingCapacity: true)
            unclassifiedMover = ""
        }
        guard let last = shiftSample, abs(last.width - width) < 0.5,
              let indexPath = dataSource.indexPath(for: last.id), let now = windowY(of: last.id, bottom: last.bottom) else { return }
        // A row that left or moved is not a shift of what is read; one that kept its place among its
        // neighbours is measured, as the restore keeps it (``PagedListAnchorPick/keptItsPlace(oldGap:newGap:)``):
        // a row that lands right under the row being read changes their gap by one, and skipping that
        // interval hid a restore that moved the row being read by the new row's height (review of #71347, M1).
        if let next = last.next, let gap = last.gap {
            let starts = sectionStarts()
            guard let nextPath = dataSource.indexPath(for: next),
                  PagedListAnchorPick.keptItsPlace(oldGap: gap, newGap: flat(nextPath, starts) - flat(indexPath, starts)) else { return }
        }
        let shift = (now - last.windowY) + ledger.explained
        report(shift)
        if abs(shift) > 0.5, let detail = probe?.shiftDetail {
            let insets = collectionView.adjustedContentInset
            detail(shift, "from=\(source) moved=\(now - last.windowY) explained=\(ledger.explained) offset=\(offsetY - last.offsetY) "
                + "pending=\(ledger.pending) follows=\(followsNewest) tracking=\(collectionView.isTracking) "
                + "decelerating=\(collectionView.isDecelerating) spring=\(spring.isRunning) arriving=\(arriving) "
                + "insetTop=\(insets.top) insetBottom=\(insets.bottom) gap=\(bottomGap) rows=\(order.count) "
                + "trail=\(trail.joined(separator: ",")) prev=\(previousInterval)"
                + (unclassifiedMover.isEmpty ? "" : " nby=\(unclassifiedMover)"))
        }
    }

    /// One offset move or layout correction for the probe's detail: its kind, the move, and `^` when
    /// it came inside another scroll callback.
    private func note(_ kind: String, _ delta: CGFloat) {
        guard probe?.shiftDetail != nil, trail.count < 24 else { return }
        let nested = kind.hasPrefix("A") ? scrollDepth > 0 : scrollDepth > 1
        trail.append("\(kind)\(nested ? "^" : "")\(String(format: "%+.1f", delta))")
    }

    /// An offset move nothing of the list's explains (`n`): the UIKit frames that made it, and whether the content
    /// size or the insets changed since the last move, to find who moves the offset under a resting reader
    /// (stress run 47375821739, down-medium-inserts: `n+2.3` while the list slid to its newest row).
    private func moverSample(_ delta: CGFloat) -> String {
        let frames = Thread.callStackSymbols.dropFirst(2).compactMap { line -> String? in
            guard let range = line.range(of: #"[-+]\[[^\]]+\]|\$s\S+|_?UI\w+"#, options: .regularExpression) else { return nil }
            let name = String(line[range])
            return name.contains("scrollViewDidScroll") || name.contains("moverSample") ? nil : name
        }.prefix(8)
        let insets = collectionView.adjustedContentInset
        let size = collectionView.contentSize.height
        return "\(String(format: "%+.2f", delta))"
            + "{size\(String(format: "%+.1f", size - lastContentHeight))"
            + ",insetTop\(String(format: "%+.1f", insets.top - lastInsets.top))"
            + ",insetBottom\(String(format: "%+.1f", insets.bottom - lastInsets.bottom))"
            + ",bounds=\(Int(collectionView.bounds.height)),offset=\(String(format: "%.2f", collectionView.contentOffset.y))}"
            + "[\(frames.joined(separator: "<"))]"
    }

    /// The row being read as the last pass saw it (``passReading``), while it is in view, as the measure
    /// follows it: its top, and the next row after it with their distance in rows.
    private func readingSample() -> (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)? {
        guard !(direction == .up && followsNewest), !passReadingFromBottom, let passReading,
              let indexPath = dataSource.indexPath(for: passReading),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath),
              attributes.frame.maxY > readerTop + 0.5, attributes.frame.minY < bottomEdgeY - 0.5 else { return nil }
        let starts = sectionStarts()
        let at = flat(indexPath, starts)
        for item in (at + 1) ..< (at + 4) {
            guard let next = self.indexPath(flat: item, starts) else { break }
            if let id = dataSource.itemIdentifier(for: next), case .row = id {
                return (passReading, id, item - at, false, windowY(attributes))
            }
        }
        return (passReading, nil, nil, false, windowY(attributes))
    }

    /// The row the measure follows: the one the list keeps still. The one being read (its top), or,
    /// for an `.up` list at its newest row, the lowest row on screen (its bottom: the list keeps that
    /// on the bottom edge, and a row there that grows grows upward).
    private func referenceRow() -> (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)? {
        guard direction == .up, followsNewest else { return firstReadable() }
        let bottom = bottomEdgeY
        let starts = sectionStarts()
        var found: (CellID, Int, CGFloat)?
        for attributes in rowsInView().reversed() {
            let indexPath = attributes.indexPath
            guard attributes.frame.minY < bottom - 0.5,
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if let first = found {
                return (first.0, id, flat(indexPath, starts) - first.1, true, first.2)
            }
            found = (id, flat(indexPath, starts), windowY(attributes, bottom: true))
        }
        return found.map { ($0.0, nil, nil, true, $0.2) }
    }

    /// The cells' layout attributes in view, in index order: one rect query of the layout per pass.
    /// Asking the layout for each visible item on its own, as every layout pass notes the row being
    /// read, held the main thread (stress run 47383419372 attempt 2, up-medium-sections: 185 of 501
    /// main-thread samples in that per-item query during layout, and the UI test's query timed out).
    private func rowsInView() -> [UICollectionViewLayoutAttributes] {
        (collectionView.collectionViewLayout.layoutAttributesForElements(in: collectionView.bounds) ?? [])
            .filter { $0.representedElementCategory == .cell }
            .sorted { $0.indexPath < $1.indexPath }
    }

    /// The row being read: the first row whose top is in view. A row cut by the top edge counts as
    /// above the reader, as it does for the layout's correction (``PagedListLayout``) and the anchor's
    /// restore (``Anchor/straddles``), which keep the rows below it still when it changes height; only
    /// when no row's top is in view (one row taller than the list) is the cut row read. Following the
    /// cut row here while the restore kept the row below it measured that row's own growth and the rows
    /// inserted under it as shifts (stress run 46535783801: 22 of 22 cases, 19-148 pt). The stack's
    /// dc56421d, same rule.
    private func firstReadable() -> (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)? {
        let top = readerTop
        let starts = sectionStarts()
        var cut: (CellID, Int, CGFloat)?
        var found: (CellID, Int, CGFloat)?
        for attributes in rowsInView() {
            let indexPath = attributes.indexPath
            guard attributes.frame.maxY > top + 0.5,
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if found == nil, attributes.frame.minY < top - 0.5 {
                if cut == nil { cut = (id, flat(indexPath, starts), windowY(attributes)) }
                continue
            }
            if let first = found {
                return (first.0, id, flat(indexPath, starts) - first.1, false, first.2)
            }
            found = (id, flat(indexPath, starts), windowY(attributes))
        }
        return (found ?? cut).map { ($0.0, nil, nil, false, $0.2) }
    }

    // MARK: Reading ahead

    /// The next page is asked for while the reader is within `readAheadScreens` of the edge, so a
    /// fling meets rows, not a spinner. Checked on every scroll step and after every update (a page
    /// that leaves the reader near the edge asks for the next). The newer edge of a windowed model
    /// reads back from disk the same way.
    private func queueReadAhead() {
        guard !readAheadQueued else { return }
        readAheadQueued = true
        Task { @MainActor [weak self] in
            self?.readAheadQueued = false
            self?.readAheadIfNear()
        }
    }

    private func readAheadIfNear() {
        guard loaded, collectionView.bounds.height > 0 else { return }
        if edge == .more, collectionView.pagedScreensToEdge(direction) < readAheadScreens { loadMore() }
        if newerEdge == .more, collectionView.pagedScreensToNewest(direction) < readAheadScreens { loadNewer() }
    }

    /// Pull to refresh at the top of a `.down` list (nil: none).
    func setRefresh(_ action: (() async -> Void)?) {
        refreshAction = action
        if action != nil, direction == .down, pullToRefresh == nil {
            pullToRefresh = ListPullToRefresh(scrollView: collectionView) { [weak self] in await self?.refreshAction?() }
            collectionView.accessibilityRefresh = { [weak self] in self?.pullToRefresh?.accessibilityRefresh() ?? false }
        } else if action == nil, let pullToRefresh {
            pullToRefresh.detach()
            self.pullToRefresh = nil
            collectionView.accessibilityRefresh = nil
        }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard !stale.isEmpty, case .row(let id)? = dataSource.itemIdentifier(for: indexPath), stale.contains(id),
              let cell = cell as? UICollectionViewCell & PagedListSizingView else { return }
        configure(cell, id)
    }

    // MARK: Prefetching

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard let prefetch else { return }
        let rows = rowItems(at: indexPaths)
        if !rows.isEmpty { prefetch(rows) }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        guard let cancelPrefetch else { return }
        let rows = rowItems(at: indexPaths)
        if !rows.isEmpty { cancelPrefetch(rows) }
    }

    private func rowItems(at indexPaths: [IndexPath]) -> [Item] {
        indexPaths.compactMap { indexPath in
            guard case .row(let id)? = dataSource.itemIdentifier(for: indexPath) else { return nil }
            return items[id]
        }
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrollDepth += 1
        defer { scrollDepth -= 1 }
        let y = scrollView.contentOffset.y
        let delta = y - lastOffsetY
        lastOffsetY = y
        let userMove = scrollView.isTracking || scrollView.isDecelerating || scrollingToTop
        let personMoves = (scrollView.isTracking || scrollView.isDecelerating) && corrections == 0 && ownMoves == 0
            && !updating && collectionView.laying == 0 && collectionView.layingLayer == 0 && !spring.isRunning
        if corrections > 0 {
            // Putting the reader back: not part of the scroll.
            note("c", delta)
        } else if ownMoves > 0 {
            ledger.explain(delta)
            explainedMoves += 1
            note("o", delta)
        } else if updating || collectionView.laying > 0 || collectionView.layingLayer > 0 {
            // Inside an update or a layout pass: the layout's or UIKit's own move (a row above
            // that sized itself, a batch update), never the finger or a fling, which move the
            // offset between passes.
            if !updating, collectionView.laying == 0 { layerMoved += delta }
            note(updating ? "U" : collectionView.laying > 0 ? "L" : "S", delta)
        } else if ledger.pays(delta) {
            // The layout's own correction for a row above that changed height (UIKit may apply
            // several rows' corrections one at a time or together).
            note("p", delta)
        } else if userMove {
            explainedMoves += 1
            let kind = (querying > 0 ? "Q" : "") + (scrollView.isDragging ? "d" : scrollView.isTracking ? "t" : "u")
            if let request = collectionView.offsetRequest {
                // The set asked for the finger's or the fling's step; what it moved beyond that is
                // UIKit's (once per set: a callback nested in the same set is all UIKit's).
                let person = request.serial == countedRequest ? 0 : request.y - request.from
                countedRequest = request.serial
                // UIKit puts the step on the pixel grid: within a pixel of what was asked, that is the
                // step itself (stress run 47335945181: `d-38.5,K+0.2`, the 0.2 counted as a shift).
                let step = abs(delta - person) <= pixel + 0.01 ? delta : person
                ledger.explain(step)
                note(kind, step)
                if abs(delta - step) > 0.01 { note("K", delta - step) }
            } else {
                ledger.explain(delta)
                note(kind, delta)
            }
        } else {
            note("n", delta)
            if probe?.shiftDetail != nil, unclassifiedMover.isEmpty { unclassifiedMover = moverSample(delta) }
        }
        if probe?.shiftDetail != nil {
            lastContentHeight = scrollView.contentSize.height
            lastInsets = scrollView.adjustedContentInset
        }
        pullToRefresh?.scrolled()
        // Only the person's moves decide whether the list follows its newest row: the list's own
        // slide or a correction under a resting finger is not them leaving it.
        if personMoves {
            let wasFollowing = followsNewest
            // At the end of the rows shown is the newest row only when the list holds it: a windowed
            // list's newer-edge spinner is not followed (its rows come from disk, not live).
            followsNewest = distanceToNewest - heldHeight <= 4 && newerEdge == .end
            if !followsNewest { heldHeight = 0 }
            if followsNewest, !wasFollowing { newest.arrived = 0 }
            if onReading != nil, let id = readingRowID() { report(id) }
        }
        updateAway()
        readAheadIfNear()
    }

    /// The row being read, by a hit test at the reader's top edge (cheap enough for every scroll step):
    /// the row there, or the row after it when the top edge cuts it and that row's top shows, as
    /// ``firstReadable()`` reads it. Reporting the cut row here while ``takePlace()`` reports the row
    /// after it made a windowed model see the two alternate (review r2 of #71347, L4).
    private func readingRowID() -> Item.ID? {
        let top = readerTop
        let point = CGPoint(x: collectionView.bounds.midX, y: top + 1)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              case .row(let id)? = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let next = IndexPath(item: indexPath.item + 1, section: indexPath.section)
        guard let cut = collectionView.layoutAttributesForItem(at: indexPath), cut.frame.minY < top - 0.5,
              next.item < collectionView.numberOfItems(inSection: indexPath.section),
              let below = collectionView.layoutAttributesForItem(at: next), below.frame.minY < bottomEdgeY - 0.5,
              case .row(let nextID)? = dataSource.itemIdentifier(for: next) else { return id }
        return nextID
    }

    /// The indicator's "away" state, with hysteresis: away past half a screen, back within a quarter.
    private func updateAway() {
        let screen = collectionView.bounds.height
        guard screen > 0 else { return }
        let distance = collectionView.pagedScreensToNewest(direction)
        let away = newest.isAway ? distance > 0.25 : distance > 0.5
        if away != newest.isAway {
            newest.isAway = away
            onAway?(away)
        }
        if !away, newest.arrived != 0, followsNewest { newest.arrived = 0 }
    }

    /// The top inset moves at runtime (a banner, a search drawer), or the bottom one (an accessory,
    /// the keyboard): the refresh indicator follows it and the rows answer it as in a layout pass.
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        pullToRefresh?.scrolled()
        didLayout()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // The person's finger wins over the list's own slide; rows held for it count as new.
        spring.stop()
        if heldArrivals > 0 {
            newest.arrived += heldArrivals
            heldArrivals = 0
        }
        probe?.scrolling?(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            settleOnNewest()
            takePlace()
            probe?.scrolling?(false)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settleOnNewest()
        takePlace()
        probe?.scrolling?(false)
    }

    /// A scroll that ends at the newest end, after rows arrived there under the finger (they landed
    /// out of view): the list slides on to them. Not from a pull past the top of a `.down` list
    /// (pull to refresh owns that).
    private func settleOnNewest() {
        let offset = collectionView.contentOffset.y
        guard loaded, followsNewest, !spring.isRunning, abs(newestOffset - offset) > 0.5,
              direction == .up || offset > newestOffset else { return }
        if animatesNewest, !UIAccessibility.isReduceMotionEnabled {
            spring.run(from: collectionView.contentOffset.y)
        } else {
            scrollToNewest()
        }
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        spring.stop()
        if heldArrivals > 0 {
            newest.arrived += heldArrivals
            heldArrivals = 0
        }
        heldHeight = 0
        scrollingToTop = true
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        scrollingToTop = false
        followsNewest = direction == .down
        if followsNewest { newest.arrived = 0 }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollingToTop = false
        takePlace()
    }

    // MARK: Swipe actions

    func swipeConfiguration(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let swipeActions, case .row(let id)? = dataSource.itemIdentifier(for: indexPath), let item = items[id] else { return nil }
        // No actions: the row doesn't swipe.
        let actions = swipeActions(item)
        guard !actions.isEmpty else { return nil }
        let contextual = actions.map { action in
            let handler = action.handler
            let enabled = action.isEnabled
            let style: UIContextualAction.Style = action.removesRow && enabled ? .destructive : .normal
            let one = UIContextualAction(style: style, title: action.title) { @MainActor _, _, done in
                // A disabled action closes the swipe and does nothing (it stays, grey, until then).
                guard enabled else { return done(false) }
                handler()
                done(true)
            }
            one.image = UIImage(systemName: action.systemImage)
            one.backgroundColor = enabled ? UIColor(action.tint) : .systemGray3
            one.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
            return one
        }
        let configuration = UISwipeActionsConfiguration(actions: contextual)
        configuration.performsFirstActionWithFullSwipe = allowsFullSwipe && actions[0].isEnabled
        return configuration
    }

    // MARK: Selection

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        selectableItem(at: indexPath) != nil
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        selectableItem(at: indexPath) != nil
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard let item = selectableItem(at: indexPath) else { return }
        onSelect?(item)
    }

    /// The row's id at `indexPath` (nil: an edge, or the list's header or footer).
    func rowID(at indexPath: IndexPath) -> Item.ID? {
        guard case .row(let id)? = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return id
    }

    /// The row at `indexPath` when a tap selects it: rows only, with an `onSelect`, that the screen
    /// lets select (a row holding its own control, a toggle or a menu, takes its own taps).
    private func selectableItem(at indexPath: IndexPath) -> Item? {
        guard onSelect != nil, case .row(let id)? = dataSource.itemIdentifier(for: indexPath), let item = items[id],
              selectable?(item) ?? true else { return nil }
        return item
    }
}
/// Breaks the display link's retain of the controller (``PagedListController/update(sections:edge:newerEdge:)``).
@MainActor
private final class PagedListFrameTick: NSObject {
    weak var controller: (any PagedListFrameTicking)?
    init(_ controller: any PagedListFrameTicking) { self.controller = controller }
    @objc func tick(_ link: CADisplayLink) {
        guard let controller else {
            link.invalidate()
            return
        }
        controller.frameTick()
    }
}

@MainActor
private protocol PagedListFrameTicking: AnyObject {
    func frameTick()
}

extension PagedListController: PagedListFrameTicking {}
#endif
