#if os(iOS)
import os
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
        var sections: [PagedListSection<Item>] = []
        var seen: [String: Int] = [:]
        for item in items {
            let k = key(item)
            if let last = sections.last, last.info == AnyHashable(k) {
                sections[sections.count - 1].items.append(item)
                continue
            }
            let n = seen[k, default: 0] + 1
            seen[k] = n
            sections.append(PagedListSection(n == 1 ? k : "\(k)#\(n)", items: [item], header: header(k), footer: footer(k), info: AnyHashable(k)))
        }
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
    /// Every move of the offset that is not the scroll's, as it happens: the list's own corrections,
    /// UIKit's moves inside an update or a layout pass (a row above the reader that sized, the
    /// layout's `contentOffsetAdjustment`), UIKit's move inside the scroll's own set beyond what that
    /// set asked for, and any move made with no `contentOffset` set at all (a bounds-only set, which
    /// no `contentOffset` key-value observer sees). Called before the `contentOffset` key-value
    /// notification of the set it is part of, if any. So a port's probe that watches `contentOffset`
    /// adds each delta to the offset it last saw: then each notification's move from that offset is
    /// the scroll's alone (the finger, a fling, the list's deliberate moves), and those moves plus
    /// these deltas are the offset's whole move (as the old table's `correcting {}` was). Every move the
    /// list makes is also a `contentOffset` notification; this tells which of them are not the scroll.
    public var offsetCorrected: ((CGFloat) -> Void)?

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
    /// Counts every invalidation that can move a row: a self-sizing, an update, a size change, a whole
    /// relayout. A scroll's own invalidation (the bounds moved, same size) moves none. While it holds,
    /// the rows' frames are the ones the list last read, so the controller reads the row being read and
    /// the reader's place again only when it changes or the reader moved past a row (I8-9).
    private(set) var generation = 0
    /// The context the layout made for a bounds change of the same size (a scroll step).
    private var scrollContext: UICollectionViewLayoutInvalidationContext?

    /// A change the controller makes that the layout may not see as one (a snapshot, a text size).
    func noteChange() {
        generation &+= 1
    }

    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        scrollContext = collectionView.map { $0.bounds.size == newBounds.size } == true ? context : nil
        return context
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        if context !== scrollContext { generation &+= 1 }
        scrollContext = nil
        super.invalidateLayout(with: context)
    }

    override func invalidateLayout() {
        generation &+= 1
        super.invalidateLayout()
    }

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
        guard original.frame.minY < readerTop - 0.5 else { return context }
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
        sizing.fit(attributes, textSize: traitCollection.preferredContentSizeCategory) { super.preferredLayoutAttributesFitting($0) }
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
        sizing.fit(attributes, textSize: traitCollection.preferredContentSizeCategory) { super.preferredLayoutAttributesFitting($0) }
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
        sizing.fit(attributes, textSize: traitCollection.preferredContentSizeCategory) { super.preferredLayoutAttributesFitting($0) }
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
    /// The height known for this width and text size (the view's own: during a text size change a
    /// cell can still carry the old one, and its measure is of that size).
    var knownHeight: ((CGFloat, UIContentSizeCategory) -> CGFloat?)?
    var measured: ((CGFloat, CGFloat, UIContentSizeCategory) -> Void)?
    /// Every size the view gives the layout, with the attributes the layout had for it: UIKit may
    /// move the offset for it outside a layout pass (a cell it prepares ahead of the scroll).
    var sized: ((UICollectionViewLayoutAttributes, CGFloat) -> Void)?
    /// Whether the value this view draws is its row's value now (nil: not a row). A value drawn in place
    /// redraws every cell that holds an old one; a cell it misses draws the new value as it shows.
    var isCurrent: (() -> Bool)?
    /// Draws the row's value now into this view (a row's cell; nil otherwise).
    var redraw: (() -> Void)?

    func fit(_ attributes: UICollectionViewLayoutAttributes, textSize: UIContentSizeCategory,
             measure: (UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let width = attributes.size.width
        if let height = knownHeight?(width, textSize) {
            let fitted = attributes.copy() as? UICollectionViewLayoutAttributes ?? attributes
            fitted.size = CGSize(width: width, height: height)
            sized?(attributes, height)
            return fitted
        }
        let fitted = measure(attributes)
        measured?(width, fitted.size.height, textSize)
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
public final class PagedListCollectionView: UICollectionView {
    var willLayout: (() -> Void)?
    var didLayout: (() -> Void)?
    /// The host's own work after each layout pass, after the list's (a host that places its rows
    /// against a composer: ``PagedListEngineList``).
    public var onLayout: (() -> Void)?
    /// While set (an update placing the reader), the host's ``onLayout`` waits for the update's restore:
    /// a host that moved the rows inside the pass (a clamp to the content's end, a fold held while it
    /// closes) would otherwise read as the anchored row moving, and the restore would undo the move.
    var defersOnLayout = false
    private var deferredOnLayout = false

    /// Runs the host's work a deferred pass held back.
    func flushOnLayout() {
        defersOnLayout = false
        guard deferredOnLayout else { return }
        deferredOnLayout = false
        onLayout?()
    }
    /// A top edge the host draws over the rows (a header that consumed the safe area): the system's
    /// top edge effect starts under it.
    public var edgeTopInset: CGFloat = 0 {
        didSet { if edgeTopInset != oldValue { safeAreaInsetsDidChange() } }
    }

    public override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = max(insets.top, edgeTopInset)
        return insets
    }
    /// Back in a window (a screen pushed over the list was popped): before the first frame it draws.
    var onWindow: (() -> Void)?

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        nameAsContentScrollView()
        onWindow?()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { handBackContentScrollView() }
    }

    /// The list is its screen's content scroll view for both edges, as Workspaces' and the Feed's own
    /// collections were: the navigation bar's search drawer and scroll edge follow `.top`, the tab
    /// bar's minimize on scroll follows `.bottom`. Told: the library's own host controller (a list with
    /// an accessory) and the first controller above it, the screen (a navigation stack's, a tab's, a
    /// presented one, or a page in a container: never further up, so a container's other pages and its
    /// own screen keep theirs). A controller that names another scroll view that is in its view and on
    /// screen keeps both edges (a chat's keyboard dock), and the walk stops there; another list, or a
    /// view that left the screen, is replaced (the newest list wins, as a search's own list does).
    func nameAsContentScrollView() {
        for controller in contentScrollViewControllers() {
            if Self.namesOwnScrollView(controller, besides: self) { return }
            controller.setContentScrollView(self, for: .top)
            controller.setContentScrollView(self, for: .bottom)
        }
    }

    /// Leaving the window: where a controller names this list, another list still on screen in its
    /// view takes the place (a search list swapped out on an animation), or nothing does.
    private func handBackContentScrollView() {
        for controller in contentScrollViewControllers() {
            let named: [NSDirectionalRectEdge] = [.top, .bottom].filter { controller.contentScrollView(for: $0) === self }
            guard !named.isEmpty else { continue }
            let next = controller.viewIfLoaded.flatMap { Self.otherList(in: $0, besides: self) }
            for edge in named { controller.setContentScrollView(next, for: edge) }
        }
    }

    /// The library's host controller (if the list is in one) and the first controller above it. Found
    /// from the window's root down (the deepest controller whose view holds the list, through
    /// children and presented controllers), not up the responder chain: a SwiftUI hosting
    /// controller's view doesn't answer `next` with its controller on every system, and the walk up
    /// then named the navigation stack instead of the screen.
    private func contentScrollViewControllers() -> [UIViewController] {
        guard let window, var current = window.rootViewController else { return [] }
        func holds(_ controller: UIViewController) -> Bool {
            controller.viewIfLoaded.map { self.isDescendant(of: $0) } ?? false
        }
        // A presented controller's view isn't in its presenter's: the topmost presented one that
        // holds the list is where the walk starts.
        var presented = current.presentedViewController
        while let next = presented {
            if holds(next) { current = next }
            presented = next.presentedViewController
        }
        guard holds(current) else { return [] }
        var chain = [current]
        while true {
            let candidates = current.children + (current.presentedViewController.map { [$0] } ?? [])
            guard let next = candidates.first(where: holds) else { break }
            chain.append(next)
            current = next
        }
        var found: [UIViewController] = []
        for controller in chain.reversed() {
            found.append(controller)
            if !(controller is PagedListHostController) { break }
        }
        return found
    }

    /// The controller names, for either edge, a scroll view other than `list` that is not a list and
    /// is still on screen in its view: the screen's own choice.
    private static func namesOwnScrollView(_ controller: UIViewController, besides list: UIScrollView) -> Bool {
        [NSDirectionalRectEdge.top, .bottom].contains { edge in
            guard let named = controller.contentScrollView(for: edge), named !== list,
                  !(named is PagedListCollectionView), named.window != nil,
                  let root = controller.viewIfLoaded, named.isDescendant(of: root) else { return false }
            return true
        }
    }

    /// Another list on screen under `view`.
    private static func otherList(in view: UIView, besides list: UIView) -> PagedListCollectionView? {
        if let other = view as? PagedListCollectionView, other !== list, other.window != nil { return other }
        for sub in view.subviews {
            if let hit = otherList(in: sub, besides: list) { return hit }
        }
        return nil
    }

    /// While a set of the offset runs, what it asked for (each outermost set numbered): UIKit may
    /// move the offset further inside it (rows above it sized as they came into view, with the
    /// content moved by as much), which is its correction, not the finger's or the fling's move.
    private(set) var offsetRequest: (serial: Int, from: CGFloat, y: CGFloat)?
    private var requests = 0

    /// `dynamic`: a Swift write (the list's own `contentOffset.y = y`, `+= delta`) goes through Objective-C
    /// dispatch like UIKit's, so the key-value observing setter runs and every `contentOffset` observer (a
    /// port's probe, pull to refresh, accessibility) sees it. Without it Swift called this override directly
    /// and no observer saw the list's moves (I8-10: the reader's put-back after an apply mid-fling, +455 pt).
    @objc public override dynamic var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            #if DEBUG
            offsetSets += 1
            #endif
            // A move no set or bounds set showed (UIKit's own, below either) is told before this set's
            // notification, so a port's observer does not take it for this set's move.
            reconcileOffset()
            let outer = offsetRequest == nil
            if outer {
                requests += 1
                offsetRequest = (requests, super.contentOffset.y, newValue.y)
            }
            // A set inside another set is UIKit's own (a row above that sized as the outer set brought it
            // into view) unless the list makes it on purpose; the list says which.
            let correcting = isCorrecting?(!outer) ?? !outer
            let before = super.contentOffset.y
            let toldBefore = told
            let scrolledBefore = scrolledNested
            settingOffset += 1
            super.contentOffset = newValue
            settingOffset -= 1
            let after = super.contentOffset.y
            // Told at the set's end, before its notification: a correction's whole move, the scroll's
            // only what it moved beyond its ask, less what sets nested in it told already.
            let nested = (told - toldBefore) + (scrolledNested - scrolledBefore)
            tellCorrected((correcting ? after - before : after - newValue.y) - nested)
            // A deliberate move nested in another set is the scroll's: the outer set leaves it to the notification.
            if !outer, !correcting { scrolledNested += newValue.y - before }
            // A set inside a bounds set: the bounds set takes its whole move out of its own.
            if settingOffset == 0 { setMoved += after - before }
            accountedOffset = super.contentOffset.y
            if outer { offsetRequest = nil }
        }
    }

    /// The offset's bounds: a move here outside any `contentOffset` set is one no `contentOffset`
    /// observer sees (``PagedListProbe/offsetCorrected``). Inside a set, the set tells it at its end.
    public override var bounds: CGRect {
        get { super.bounds }
        set {
            let before = super.bounds.origin.y
            let setMovedBefore = setMoved
            let boundsToldBefore = boundsTold
            settingBounds += 1
            super.bounds = newValue
            settingBounds -= 1
            let after = super.bounds.origin.y
            guard settingOffset == 0, abs(after - before) > 0.0001 else { return }
            // Its own move, less the moves of `contentOffset` sets inside it (their notifications and their
            // own tellings show them) and what bounds sets nested in it told already.
            let own = (after - before) - (setMoved - setMovedBefore) - (boundsTold - boundsToldBefore)
            boundsTold += own
            #if DEBUG
            if abs(own) > 0.0001 { unnotifiedMoves += own }
            #endif
            tellCorrected(own)
            if settingBounds == 0 { accountedOffset = super.contentOffset.y }
        }
    }

    /// Told every move of the offset that is not the scroll's (``PagedListProbe/offsetCorrected``).
    /// It must not move the offset itself.
    var offsetCorrected: ((CGFloat) -> Void)?
    /// Whether a set now is a correction, not the scroll (true: one nested in another set): the list's
    /// own correction, an update, a layout pass; never the list's deliberate move.
    var isCorrecting: ((_ nested: Bool) -> Bool)?
    /// Depth of `contentOffset` and `bounds` sets running.
    private var settingOffset = 0
    private var settingBounds = 0
    /// Every delta told so far: a set or bounds set takes what its nested ones told out of its own.
    private var told: CGFloat = 0
    /// What deliberate sets nested in another set moved (the scroll's, not told).
    private var scrolledNested: CGFloat = 0
    /// What outermost `contentOffset` sets moved, and what bounds sets outside any set told: a bounds set
    /// takes both out of its own move.
    private var setMoved: CGFloat = 0
    private var boundsTold: CGFloat = 0
    /// Depth of `contentOffset` sets running, for the list (which of them is its own deliberate move).
    var offsetSetDepth: Int { settingOffset }
    #if DEBUG
    /// Moves no `contentOffset` notification showed (bounds sets outside any set, and moves no setter saw):
    /// tests add them to what an observer saw.
    private(set) var unnotifiedMoves: CGFloat = 0
    #endif
    /// The offset as last accounted for (a set, a bounds set, or a reconcile).
    private var accountedOffset: CGFloat?

    private func tellCorrected(_ delta: CGFloat) {
        guard abs(delta) > 0.0001 else { return }
        told += delta
        offsetCorrected?(delta)
    }

    /// Outside any set: the offset moved since it was last accounted for with no set or bounds set
    /// this view saw. Told as a correction (no `contentOffset` notification showed it either).
    func reconcileOffset() {
        guard settingOffset == 0, settingBounds == 0 else { return }
        let now = super.contentOffset.y
        let was = accountedOffset
        // Accounted before it is told: what the callback reads is already the offset now.
        accountedOffset = now
        guard let was, abs(now - was) > 0.0001 else { return }
        #if DEBUG
        unnotifiedMoves += now - was
        #endif
        tellCorrected(now - was)
    }
    /// VoiceOver's three-finger scroll down at the top refreshes, as it does with `UIRefreshControl`.
    var accessibilityRefresh: (() -> Bool)?

    public override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if direction == .up, accessibilityRefresh?() == true { return true }
        return super.accessibilityScroll(direction)
    }

    /// Inside a layout pass: an offset move now is the layout's or UIKit's own (a self-sized row's
    /// correction, a batch update), never the person's scroll, which moves it between passes.
    private(set) var laying = 0
    /// Inside the layer's layout, which runs `layoutSubviews` and then UIKit's own work after it.
    private(set) var layingLayer = 0

    /// The bounds the visible cells were last laid out for (the end of UIKit's own pass): the visible
    /// items are those of these bounds until the next pass.
    private(set) var laidBounds: CGRect?

    public override func layoutSubviews() {
        reconcileOffset()
        laying += 1
        defer { laying -= 1 }
        willLayout?()
        super.layoutSubviews()
        laidBounds = bounds
        didLayout?()
        if defersOnLayout { deferredOnLayout = true } else { onLayout?() }
    }

    /// The layer's layout ended (the outermost one): UIKit's own work after `layoutSubviews` is done.
    var didLayoutLayer: (() -> Void)?

    public override func layoutSublayers(of layer: CALayer) {
        layingLayer += 1
        defer { layingLayer -= 1 }
        super.layoutSublayers(of: layer)
        reconcileOffset()
        if layingLayer == 1 { didLayoutLayer?() }
    }

    #if DEBUG
    /// Runs of the offset's setter (tests: one per write).
    private(set) var offsetSets = 0
    #endif

    #if DEBUG
    /// A finger on the list in a unit test, which cannot touch the screen: the list reads as tracking,
    /// so a set of the offset is handled as the person's step (and each pass holds the reader as under
    /// a drag). Off, it is UIKit's own.
    var tracksInTests = false
    public override var isTracking: Bool { tracksInTests || super.isTracking }
    /// A fling still coasting in a unit test: the list reads as decelerating.
    var deceleratesInTests = false
    public override var isDecelerating: Bool { deceleratesInTests || super.isDecelerating }
    #endif
}

extension PagedListController where Row == EmptyView {
    /// A list whose rows `engine` lays out and draws (``PagedListEngineList``).
    convenience init<E: PagedListRowEngine>(direction: PagedListDirection, engine: E) where E.ID == Item.ID {
        let link = PagedListEngineLink()
        // Weak: the engine owns this list (a screen's transcript holds both).
        let hooks = Engine(cell: { [weak engine] id, indexPath, view in engine?.cell(for: id, at: indexPath, in: view) },
                           willApply: { [weak engine] in engine?.willApply() },
                           redraw: { [weak engine] ids in engine?.redraw(ids) ?? .inPlace })
        self.init(direction: direction, appearance: .plain, row: { _ in EmptyView() }, edgeView: { _, _ in AnyView(EmptyView()) },
                  engine: hooks, engineLayout: engine.pagedLayout, link: link)
        engine.attach(link)
    }
}

/// The delegate methods that make UICollectionView install its context-menu interaction: a list with
/// no menu answers none (``PagedListController/responds(to:)``).
nonisolated(unsafe) private let pagedListMenuSelectors: Set<Selector> = [
    #selector(UICollectionViewDelegate.collectionView(_:contextMenuConfigurationForItemsAt:point:)),
    #selector(UICollectionViewDelegate.collectionView(_:willDisplayContextMenu:animator:)),
    #selector(UICollectionViewDelegate.collectionView(_:willEndContextMenuInteraction:animator:)),
]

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
    private let layout: UICollectionViewLayout
    /// The list's own layout (nil when an engine brings its own, ``PagedListRowEngine``).
    private let listLayout: PagedListLayout?
    /// The engine that lays out and draws the rows, when the screen brings one.
    private let engine: Engine?
    /// How the engine's layout talks back (the engine holds it weakly: the list keeps it).
    private let engineLink: PagedListEngineLink?
    /// A row engine's hooks, typed by the list's ids.
    struct Engine {
        /// Nil once the engine is gone (the list's own empty cell stands in).
        let cell: (Item.ID, IndexPath, UICollectionView) -> UICollectionViewCell?
        let willApply: () -> Void
        let redraw: ([Item.ID]) -> PagedListRedraw<Item.ID>
    }
    /// A host owns the newest end (``PagedListEngineList``): its insets, the bottom edge, following
    /// the newest row and jumping to it. The list keeps a reader away from it in place and counts
    /// arrivals; it never moves to the newest end itself.
    let hostFollows: Bool
    /// The host moves the rows on purpose (``PagedListEngineList/holdsPlace``): no place is kept.
    private(set) var hostHoldsPlace = false
    /// Collection view callbacks for the screen (``PagedListEngineList/delegate``).
    weak var forward: (any UICollectionViewDelegate & UICollectionViewDataSourcePrefetching)?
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
    /// A finger began to drag the list (``PagedList/pagedOnDragBegan(_:)``).
    var onDragBegan: (() -> Void)?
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
    /// The screen's room under the last row (``PagedList/pagedBottomInset(_:)``). A plain list (no
    /// host) sets it as its bottom inset here; a host adds it to the accessory's.
    var bottomRoom: CGFloat = 0
    /// The plain list's bottom inset is the room (this set it).
    private var ownsBottomRoom = false

    /// A plain list's bottom inset: the screen's room while it has one, given back (to 0, once) when it
    /// goes; otherwise the screen's own inset stays.
    func applyBottomRoom() {
        let owns = bottomRoom > 0
        guard owns || ownsBottomRoom else { return }
        ownsBottomRoom = owns
        let inset = owns ? bottomRoom : 0
        guard abs(collectionView.contentInset.bottom - inset) > 0.25 else { return }
        collectionView.contentInset.bottom = inset
        collectionView.verticalScrollIndicatorInsets.bottom = inset
    }
    /// Screens ahead of the edge at which the next page is asked for.
    var readAheadScreens: CGFloat = 2
    /// Rows keep their measured height while their value is the same; off for rows whose height
    /// depends on state outside the item.
    var cachesHeights = true
    /// Rows drawn by the screen's own UIKit content (``PagedList/pagedUIKitRows(_:height:)``) at the
    /// height it gives, with no hosting view and no SwiftUI sizing pass; nil: SwiftUI rows (`row`).
    /// A plain list only.
    var uikitContent: ((Item) -> any UIContentConfiguration)?
    var uikitHeight: ((Item, CGFloat) -> CGFloat?)?
    /// A row's shape (``PagedList/pagedHeightShape(_:)``): rows of one shape share a measured height
    /// at a width and text size. Nil: each row's own.
    var heightShape: ((Item, UIContentSizeCategory) -> AnyHashable?)?
    /// A long press's menu for a row, built from the row's value as it opens (nil: no menu).
    var contextMenu: ((Item) -> UIMenu?)? {
        didSet {
            // UICollectionView installs its context-menu interaction only for a delegate that answers
            // its menu methods (``responds(to:)``): ask it again when the list gains or loses a menu.
            answersMenus = contextMenu != nil
            // UIKit sends no end for a menu open when the list stops answering its menu methods.
            if contextMenu == nil, menuOpen { menuClosed() }
            guard (oldValue == nil) != (contextMenu == nil), collectionView.delegate === self else { return }
            collectionView.delegate = nil
            collectionView.delegate = self
        }
    }
    /// Rows this accepts show the delete control while the list edits (the screen's EditButton),
    /// which reveals their trailing swipe actions (nil: the list doesn't edit).
    var canEdit: ((Item) -> Bool)?
    /// Rows `canEdit` accepted when their cells were filled (``refreshEditAccessories()``).
    private var editableIDs: Set<Item.ID> = []
    /// A reorder waits while the person scrolls and slides at rest at the top
    /// (``PagedList/pagedHoldsReorders(_:)``).
    var holdsReorders = false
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
    /// Section headers' and footers' heights as measured, for the text, info, width and text size they were
    /// measured with.
    private var headHeights: [HeadKey: CGFloat] = [:]
    private struct HeadKey: Hashable {
        var id: String
        var footer: Bool
        var text: String
        var info: AnyHashable?
        var width: CGFloat
        var textSize: UIContentSizeCategory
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
    ///
    /// One table per text size (the cell's own, ``PagedListSizing``): a text size change and back
    /// measures nothing again (WS-18), and at most ``keptTextSizes`` tables are kept, the sizes most
    /// recently shown.
    ///
    /// A row the list stops showing keeps its height: a search or a filter that hides most rows and
    /// is then cleared measures none of them again (review of #72461: pruning by the rows shown made
    /// every row measure again after a search, at accessibility sizes a SwiftUI sizing pass each).
    /// Each table is bounded instead: past ``heightCap(rows:)`` entries, the ones used longest ago go.
    private var heights: [HeightTable: [Item.ID: KnownHeight]] = [:]
    /// One table per text size and per width mode: a row showing its delete control (edit mode) is
    /// narrower, so its height is kept apart from the full-width one, and toggling edit mode back and
    /// forth measures nothing again.
    private struct HeightTable: Hashable {
        let size: UIContentSizeCategory
        let narrowed: Bool
    }
    private struct KnownHeight {
        let width: CGFloat
        let height: CGFloat
        let item: Item
        /// When it was last stored or read (``heightClock``): the least recently used go first.
        var used: Int
    }
    /// Counts each store and read of a height, for ``KnownHeight/used``.
    private var heightClock = 0
    /// Heights by row shape (``heightShape``), per table, with the width they were measured at: a
    /// row with no height of its own takes its shape's at that exact width. A few shapes a list;
    /// past ``shapeCap`` a table starts again. Dropped with the text size's table (``keep(textSize:)``).
    private var shapeHeights: [HeightTable: [AnyHashable: (width: CGFloat, height: CGFloat)]] = [:]
    static var shapeCap: Int { 64 }
    private static var shapeLog: Logger { Logger(subsystem: "dev.cmux.mobile", category: "PagedList") }
    /// Rows that took their shape's height (tests).
    private(set) var shapeHits = 0
    #if DEBUG
    /// The shapes whose height a second row was measured against, per table, and the height
    /// expected for a shape being checked now (debug only: a shape function that promises one height
    /// for rows that draw another shows in the test logs, at no cost in release).
    private var shapesChecked: [HeightTable: Set<ShapeAtWidth>] = [:]
    private struct ShapeAtWidth: Hashable {
        let shape: AnyHashable
        let width: CGFloat
    }
    private var shapeChecks: [HeightTable: [AnyHashable: (width: CGFloat, height: CGFloat)]] = [:]
    /// ``redrawStaleCells()`` asks rows' heights and measures without ``PagedListSizing/measured``:
    /// a shape's check waits for a layout pass's measure.
    private var sizingStaleCells = false
    /// Rows measured at another height than their shape's (debug; tests).
    private(set) var shapeMismatches = 0
    #endif
    /// The most heights a text size's table keeps: four times the rows the list holds, and at least
    /// ``minHeightCap``, so a windowed list's table stays bounded with its window (MEM-CAP).
    static func heightCap(rows: Int) -> Int { max(4 * rows, minHeightCap) }
    static var minHeightCap: Int { 1000 }
    /// Heights kept at `size` (tests).
    func heightCount(at size: UIContentSizeCategory) -> Int {
        (heights[HeightTable(size: size, narrowed: false)]?.count ?? 0) + (heights[HeightTable(size: size, narrowed: true)]?.count ?? 0)
    }
    /// The text sizes whose heights are kept, the one shown last at the end.
    private var textSizes: [UIContentSizeCategory] = []
    static var keptTextSizes: Int { 3 }
    /// Rows SwiftUI measured, and (when set) which (tests: a row with a known height measures nothing).
    private(set) var rowMeasures = 0
    var measuredIDs: [Item.ID]?
    /// What the list holds back: the latest update while it is off screen, applied as it comes back
    /// (a hidden list is never diffed or laid out), and the latest reorder while the person scrolls,
    /// applied when it rests (``holdsReorders``).
    private var heldAway: Pending?
    private var heldReorder: Pending? {
        didSet { if heldReorder == nil { stopWatchingForRest() } }
    }
    private struct Pending {
        var sections: [PagedListSection<Item>]
        var edge: PagedListEdge
        var newerEdge: PagedListEdge
    }
    /// The held reorder's backstop: a tap that stops a coast can end it with no end callback, so the
    /// list looks for rest every 0.1 s while a reorder waits (WorkspacesListController's).
    private var restTimer: Timer?

    isolated deinit {
        // A controller gone with a reorder still held: its rest check stops with it.
        restTimer?.invalidate()
        // A list gone mid-scroll: the screen's completion still runs once (the row is no longer held).
        let ended = seek
        seek = nil
        ended?.completion?(.notHeld)
        let waiting = waitingSeek
        waitingSeek = nil
        waitingTimer?.invalidate()
        waiting?.completion?(.notHeld)
    }
    /// A scroll's end callbacks run (UIKit still reads as scrolling in them): the list is at rest.
    private var endingScroll = false
    /// Updates held off screen, reorders held while scrolling, held reorders applied at rest, and
    /// reorders that slid at the top (tests).
    private(set) var heldAwayUpdates = 0
    private(set) var heldReorders = 0
    /// Updates whose new rows all land above the reader, held with the order while the list moved (tests).
    private(set) var heldArrivalsAbove = 0
    private(set) var restedReorders = 0
    private(set) var slidReorders = 0
    /// A scroll the screen asked for (``PagedListControl``), while it runs.
    private var seek: Seek?
    /// Counts the scrolls asked for (``scroll(to:at:animated:completion:)``): a completion that asks
    /// for another one, even one that ends at once, supersedes the scroll it ended.
    private var seekRequests = 0
    /// A finger, the status bar or the newest-rows jump ends the running scroll: a scroll its
    /// completion asks for is refused (``interruptSeek()``).
    private var interrupting = false
    private struct Seek {
        enum Align { case top, center, bottom }
        var id: CellID
        var align: Align
        var completion: ((PagedListScrollResult) -> Void)?
    }
    private let seekSpring = PagedListScrollSpring()
    /// A scroll asked for a row the list doesn't hold yet (its model is bringing it in): it starts
    /// once an update shows the row, or ends ``PagedListScrollResult/notHeld`` after
    /// ``seekWaitLimit``. While it waits, as while a scroll runs, the list reports no reading row, so a
    /// windowed model doesn't move its window back to the old reader.
    private var waitingSeek: WaitingSeek?
    private struct WaitingSeek {
        var id: Item.ID
        var position: PagedListScrollPosition
        var animated: Bool
        var completion: ((PagedListScrollResult) -> Void)?
        var serial: Int
    }
    private var waitingSerial = 0
    private var waitingTimer: Timer?
    /// How each scroll the screen asked for went: waited, started, ended and why (tests).
    private(set) var seekTrace: [String] = []
    private func note(seekTrace entry: String) {
        #if DEBUG
        seekTrace.append(entry)
        if seekTrace.count > 64 { seekTrace.removeFirst(seekTrace.count - 64) }
        #endif
    }
    /// How long a scroll waits for its row to be held.
    var seekWaitLimit: TimeInterval = 1
    /// The reader is at the newest end: the top of a `.down` list, the bottom of an `.up` one.
    /// An `.up` list that follows stays at the bottom through every layout pass.
    var followsNewest: Bool {
        // A host that never answers (no ``PagedListEngineList/follows``) is away from its newest row:
        // the list keeps the reader and counts arrivals, rather than silently doing neither.
        get { hostFollowing?() ?? (hostFollows ? false : ownFollows) }
        set { ownFollows = newValue }
    }
    private var ownFollows = true
    /// A host's own answer (``PagedListEngineList/follows``): it follows the newest row.
    var hostFollowing: (() -> Bool)?
    /// The host is told when the list cleared ``newest``'s arrivals on the host's own turn to following
    /// (``PagedListEngineList/newestChanged``).
    var onHostNewestChange: (() -> Void)?
    /// The host's answer as the list last saw it (a change is handled once, ``syncHostFollows()``).
    private var sawHostFollow = true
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
    /// A snapshot is being applied and the reader put back: its layout passes are not frames anyone
    /// sees (the frame-shift measure samples once, after it).
    private var updating = false
    /// An update is putting the reader back with its own anchor: the layout passes inside it (the
    /// snapshot's, the restore's) place nothing themselves.
    private var placing = false
    /// Rows are landing at the newest end of an `.up` list (the spring takes it there, not a jump).
    private var arriving = false
    /// Rows are landing at the top of a `.down` list that follows it, which stays there (``pinTop()``).
    private var pinningTop = false
    /// The status bar's scroll to top is running: it moves the list on purpose.
    private var scrollingToTop = false
    private var lastReported: Item.ID?
    private(set) var applies = 0
    /// Snapshot applies (an engine's rows drawn in place apply none).
    private(set) var snapshotApplies = 0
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
    /// The offset set depth the list's deliberate move started at (``PagedListCollectionView/offsetSetDepth``).
    private var ownMoveDepth: Int?
    private var corrections = 0
    /// The offset moves since the last sample and how the measure read each (the probe's detail).
    private var trail: [String] = []
    /// The previous sample's interval as the detail shows it (its source, trail and the correction
    /// UIKit still owed when it was taken): a shift can start in one interval and land in the next.
    private var previousInterval = ""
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
    private(set) var passReading: CellID?
    /// How that pass read it: by its bottom (an `.up` list at its newest end) or by its top. An anchor
    /// taken the other way does not start from it: an `.up` list that reached its newest end after the
    /// pass (a fling's last step) keeps its lowest row's bottom, as Messages does, not the top row's
    /// bottom, which would drop the newest row under the composer by a row that grew (review r2 of
    /// #71347, M2).
    private var passReadingFromBottom = false
    /// What the last full reading of the row being read found (I8-9): while the rows keep their frames
    /// (the layout's ``PagedListLayout/generation``), the same row stays the first readable for every
    /// reader's top edge above `low` and at most `high` (content y), so a pass of a scroll that moves
    /// the reader within a row reads nothing; the next row to cross the top edge reads it again.
    private struct ReadingBand {
        var generation: Int
        var id: CellID
        var low: CGFloat
        var high: CGFloat
        /// The row's frame: its top stays among the visible items, its bottom below the top edge.
        var minY: CGFloat
        var maxY: CGFloat
    }
    private var readingBand: ReadingBand?
    /// Where `kept` stands for (set with it in a layout pass): the generation, the list's bounds, its
    /// top inset (the reader's top edge, ``readerTop``), its origin in the window, and the row being
    /// read. A pass at rest that finds them all the same has nothing to put back and no new place to
    /// take.
    private var keptAt: (generation: Int, bounds: CGRect, insetTop: CGFloat, originY: CGFloat, reading: CellID?)?
    /// Full readings of the row being read (``takePassReading()``) and places captured from the layout
    /// (``takePlace()``): tests count the reading a pass does (I8-9).
    private(set) var passReadings = 0
    private(set) var placeCaptures = 0
    /// In UIKit's own work after a layout pass, inside the layer's layout: the layout's corrections
    /// and the offset's moves (``didLayoutLayer()``).
    private var layerCorrected: CGFloat = 0
    private var layerMoved: CGFloat = 0

    convenience init(direction: PagedListDirection, appearance: PagedListAppearance = .plain, row: @escaping (Item) -> Row,
                     edgeView: @escaping (PagedListEdge, PagedListEnd) -> AnyView) {
        self.init(direction: direction, appearance: appearance, row: row, edgeView: edgeView, engine: nil, engineLayout: nil, link: nil)
    }

    init(direction: PagedListDirection, appearance: PagedListAppearance, row: @escaping (Item) -> Row,
         edgeView: @escaping (PagedListEdge, PagedListEnd) -> AnyView, engine: Engine?, engineLayout: UICollectionViewLayout?,
         link: PagedListEngineLink?) {
        self.direction = direction
        self.appearance = appearance
        self.row = row
        self.edgeView = edgeView
        self.engine = engine
        engineLink = link
        hostFollows = engine != nil
        pinning = direction == .up ? .ridesBottomEdge : .keepsRows
        let box = PagedListLayoutBox()
        let listLayout: PagedListLayout? = engineLayout == nil ? PagedListLayout { index, environment in
            box.section?(index, environment) ?? Self.plainSection(environment)
        } : nil
        self.listLayout = listLayout
        layout = engineLayout ?? listLayout ?? UICollectionViewFlowLayout()
        collectionView = PagedListCollectionView(frame: .zero, collectionViewLayout: layout)
        super.init()
        box.section = { [weak self] index, environment in self?.layoutSection(index, environment) }
        listLayout?.corrected = { [weak self] delta, attributes in self?.layoutCorrected(delta, attributes) }
        link?.correctedHandler = { [weak self] delta, attributes in self?.layoutCorrected(delta, attributes) }
        link?.sizedHandler = { [weak self] attributes, height in self?.rowSized(attributes, height) }
        link?.followsHandler = { [weak self] in self?.followsNewest ?? false }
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
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] view, indexPath, id -> UICollectionViewCell? in
            switch id {
            case .row(let rowID):
                if let engine, let cell = engine.cell(rowID, indexPath, view) { return cell }
                // A list cell for the grouped look, and for a list that edits (its delete control).
                let listCell = MainActor.assumeIsolated { self?.usesListCells ?? false }
                return listCell ? view.dequeueConfiguredReusableCell(using: groupedCell, for: indexPath, item: rowID)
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
        seekSpring.target = { [weak self] in
            guard let self else { return 0 }
            return self.seekTarget() ?? self.collectionView.contentOffset.y
        }
        seekSpring.current = { [weak self] in self?.collectionView.contentOffset.y ?? 0 }
        seekSpring.holds = { [weak self] in self?.collectionView.isTracking ?? false }
        seekSpring.apply = { [weak self] y in self?.moveOffset(to: y) }
        seekSpring.finished = { [weak self] _ in self?.endSeek(.arrived) }
        collectionView.onWindow = { [weak self] in self?.cameBack() }
        collectionView.willLayout = { [weak self] in self?.willLayout() }
        collectionView.didLayout = { [weak self] in self?.didLayout() }
        collectionView.didLayoutLayer = { [weak self] in self?.didLayoutLayer() }
        // A set now is a correction, not the scroll: the list's own correction, an update (UIKit's moves
        // inside it), a pass that keeps the reader, or any layout pass; never the list's deliberate move.
        collectionView.isCorrecting = { [weak self] nested in
            guard let self else { return nested }
            // The list's deliberate move is its own set alone: a set UIKit makes inside it is a correction.
            if self.ownMoves > 0 { return self.collectionView.offsetSetDepth != self.ownMoveDepth }
            return (nested || self.corrections > 0 || self.updating || self.keeping
                || self.collectionView.laying > 0 || self.collectionView.layingLayer > 0)
        }
        collectionView.offsetCorrected = { [weak self] delta in self?.probe?.offsetCorrected?(delta) }
        collectionView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: PagedListCollectionView, _: UITraitCollection) in
            self?.textSizeChanged()
        }
    }

    /// The layout moved the offset for a row above the reader that changed height: the shift measure
    /// pays UIKit's matching move with it.
    private func layoutCorrected(_ delta: CGFloat, _ attributes: UICollectionViewLayoutAttributes) {
        ledger.corrected(delta, item: ledgerKey(attributes))
        if !updating, collectionView.laying == 0, collectionView.layingLayer > 0 { layerCorrected += delta }
        note(collectionView.laying > 0 ? "AL" : collectionView.layingLayer > 0 ? "AS" : "A", delta)
    }

    // MARK: Rows

    private func configure(_ cell: UICollectionViewCell & PagedListSizingView, _ id: Item.ID) {
        guard let item = items[id] else { return }
        if let uikitContent, appearance == .plain {
            // The screen's UIKit row: its content view is reused in place, its height is the screen's.
            cell.configurationUpdateHandler = nil
            cell.contentConfiguration = uikitContent(item)
            cell.backgroundConfiguration = .clear()
            var sizing = PagedListSizing()
            sizing.sized = { [weak self] attributes, height in self?.rowSized(attributes, height) }
            let height = uikitHeight
            // The screen's height is for the full width: a row showing its delete control (narrower
            // content) is measured instead.
            sizing.knownHeight = { [weak self] width, _ in
                guard let self, !self.showsDeleteControl(id) else { return nil }
                return height?(item, width)
            }
            sizing.measured = { [weak self] _, _, _ in self?.rowMeasures += 1 }
            // A new value for the row draws again in place, as a hosted row does: its content and its
            // height are the new value's (the value-only update redraws the cells that hold an old one,
            // and one whose height changed sizes inside the update that keeps the reader).
            sizing.isCurrent = { [weak self] in self?.items[id] == item }
            sizing.redraw = { [weak self, weak cell] in
                guard let self, let cell else { return }
                self.configure(cell, id)
            }
            setEditAccessory(cell, item, id)
            cell.sizing = sizing
            return
        }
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
        sizing.isCurrent = { [weak self] in self?.items[id] == item }
        sizing.redraw = { [weak self, weak cell] in
            guard let self, let cell else { return }
            self.configure(cell, id)
        }
        if cachesHeights {
            sizing.knownHeight = { [weak self] width, size in
                guard let self else { return nil }
                let table = HeightTable(size: size, narrowed: self.showsDeleteControl(id))
                // The row's own height first, then its shape's.
                if let known = self.heights[table]?[id], known.width == width, known.item == item {
                    self.heightClock += 1
                    self.heights[table]?[id]?.used = self.heightClock
                    return known.height
                }
                // The value's shape at this text size (a row whose lines may wrap at a size has none there).
                guard let shape = self.heightShape?(item, size), let known = self.shapeHeights[table]?[shape],
                      known.width == width else { return nil }
                #if DEBUG
                if !self.sizingStaleCells,
                   self.shapesChecked[table, default: []].insert(ShapeAtWidth(shape: shape, width: width)).inserted {
                    // The second row of this shape is measured, and checked against it (`measured`).
                    self.shapeChecks[table, default: [:]][shape] = known
                    return nil
                }
                #endif
                self.shapeHits += 1
                return known.height
            }
            // The value this cell draws: a measure is of it, whatever the row's value is by then.
            sizing.measured = { [weak self] width, height, size in
                guard let self else { return }
                self.rowMeasures += 1
                self.measuredIDs?.append(id)
                self.keep(textSize: size)
                self.heightClock += 1
                let table = HeightTable(size: size, narrowed: self.showsDeleteControl(id))
                self.heights[table, default: [:]][id] = KnownHeight(width: width, height: height, item: item, used: self.heightClock)
                self.boundHeights(at: table)
                guard let shape = self.heightShape?(item, size) else { return }
                #if DEBUG
                if let expected = self.shapeChecks[table]?[shape], expected.width == width {
                    self.shapeChecks[table]?[shape] = nil
                    if abs(expected.height - height) > 0.5 {
                        self.shapeMismatches += 1
                        let text = "PagedList: a row of shape \(shape) measured \(height) pt, its shape \(expected.height) pt (width \(width), \(size.rawValue)): the screen's pagedHeightShape promises one height for rows that draw another"
                        Self.shapeLog.error("\(text, privacy: .public)")
                    }
                }
                #endif
                if self.shapeHeights[table, default: [:]].count >= Self.shapeCap, self.shapeHeights[table]?[shape] == nil {
                    self.shapeHeights[table] = [:]
                    #if DEBUG
                    self.shapesChecked[table] = nil
                    self.shapeChecks[table] = nil
                    #endif
                }
                self.shapeHeights[table, default: [:]][shape] = (width, height)
            }
        } else {
            sizing.measured = { [weak self] _, _, _ in self?.rowMeasures += 1 }
        }
        setEditAccessory(cell, item, id)
        cell.sizing = sizing
    }

    /// While the list edits, a row it may edit shows the delete control, which reveals its trailing
    /// swipe actions (a list cell's: a plain list that edits uses them too).
    private func setEditAccessory(_ cell: UICollectionViewCell, _ item: Item, _ id: Item.ID) {
        guard let listCell = cell as? UICollectionViewListCell else { return }
        let editable = canEdit?(item) ?? false
        if editable { editableIDs.insert(id) } else { editableIDs.remove(id) }
        listCell.accessories = editable ? [.delete(displayed: .whenEditing)] : []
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
        sizing.knownHeight = { [weak self] width, size in
            self?.headHeights[HeadKey(id: id, footer: footer, text: text, info: info, width: width, textSize: size)]
        }
        sizing.measured = { [weak self] width, height, size in
            guard let self else { return }
            self.keep(textSize: size)
            self.headHeights[HeadKey(id: id, footer: footer, text: text, info: info, width: width, textSize: size)] = height
        }
        view.sizing = sizing
    }

    /// A section of the list: the screen's sections in the list's look, with a header and a footer
    /// when they have one; the edges and the list's own header and footer plain and ungrouped.
    private func layoutSection(_ index: Int, _ environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        guard case .rows(_, let header, let footer)? = dataSource.sectionIdentifier(for: index) else {
            return Self.plainSection(environment)
        }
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
        if let sectionSpacing {
            // The gap between the screen's sections, none above the first.
            let first = shape.firstIndex { if case .rows = $0.key { true } else { false } }
            section.contentInsets.top = index == first ? 0 : sectionSpacing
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
    private func sectionStarts() -> [Int] {
        var starts: [Int] = []
        var at = 0
        for section in 0 ..< collectionView.numberOfSections {
            starts.append(at)
            at += collectionView.numberOfItems(inSection: section)
        }
        return starts
    }

    private func flat(_ indexPath: IndexPath, _ starts: [Int]) -> Int {
        indexPath.section < starts.count ? starts[indexPath.section] + indexPath.item : indexPath.item
    }

    private func indexPath(flat: Int, _ starts: [Int]) -> IndexPath? {
        guard flat >= 0, let section = starts.lastIndex(where: { $0 <= flat }) else { return nil }
        let item = flat - starts[section]
        return item < collectionView.numberOfItems(inSection: section) ? IndexPath(item: item, section: section) : nil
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
    func update(sections given: [PagedListSection<Item>], edge newEdge: PagedListEdge, newerEdge newNewerEdge: PagedListEdge = .end) {
        // Off screen (a screen pushed over the list): the latest update waits and applies as the list
        // comes back, before the first frame it draws; a hidden list is never diffed or laid out.
        if loaded, collectionView.window == nil {
            heldAway = Pending(sections: given, edge: newEdge, newerEdge: newNewerEdge)
            heldAwayUpdates += 1
            // The latest update supersedes a reorder held from before: only it applies on return.
            heldReorder = nil
            return
        }
        heldAway = nil
        var slides = false
        if holdsReorders, loaded, isReorder(given) {
            if isMoving {
                // The rows keep their places under the finger (their values and the headers' text
                // update in place); the order lands in one pass when the list rests.
                heldReorder = Pending(sections: given, edge: newEdge, newerEdge: newNewerEdge)
                heldReorders += 1
                watchForRest()
                apply(sections: shownSections(withValuesOf: given), edge: newEdge, newerEdge: newNewerEdge, slides: false)
                return
            }
            // At rest at the top, the rows slide to their new places (none with Reduce Motion); below
            // it, the row being read stays put.
            slides = isAtRestAtTop && !UIAccessibility.isReduceMotionEnabled
            if slides { slidReorders += 1 }
        } else if holdsReorders, loaded, isMoving, !followsNewest, arrivesOnlyAboveReader(given) {
            // Rows that arrive above the reader while the list moves (a busy Mac's row from a page not
            // read yet moving to the top) wait with the order, as a reorder does, and land when the
            // list rests; the rows shown take their values in place. WorkspacesListController held every
            // such move until rest (it held every row, so each was a reorder to it).
            heldReorder = Pending(sections: given, edge: newEdge, newerEdge: newNewerEdge)
            heldArrivalsAbove += 1
            watchForRest()
            apply(sections: shownSections(withValuesOf: given), edge: newEdge, newerEdge: newNewerEdge, slides: false)
            return
        }
        // Not a pure reorder of the rows shown: rows arrived or left (they apply at once, with the
        // order they come in, as WorkspacesListController did), or the order is the shown one again
        // (nothing is left to hold).
        heldReorder = nil
        apply(sections: given, edge: newEdge, newerEdge: newNewerEdge, slides: slides)
    }

    /// Shows `given`. `slides`: a reorder at rest at the top, animated by the collection view, with
    /// no reader to keep and no new rows.
    private func apply(sections given: [PagedListSection<Item>], edge newEdge: PagedListEdge,
                       newerEdge newNewerEdge: PagedListEdge, slides: Bool) {
        syncHostFollows()
        // The diffable data source raises on a repeated id (a row or a section): a source that sends
        // one twice shows it once (the first).
        var seen = Set<Item.ID>()
        var seenSections = Set<String>()
        var newSections: [(key: PagedListSectionKey, ids: [Item.ID])] = []
        var newHeads: [String: Head] = [:]
        var newOrder: [Item.ID] = []
        var next: [Item.ID: Item] = [:]
        var changed: [CellID] = []
        querying += 1
        var stillQuerying = true
        defer { if stillQuerying { querying -= 1 } }
        for section in given where seenSections.insert(section.id).inserted {
            var ids: [Item.ID] = []
            ids.reserveCapacity(section.items.count)
            for item in section.items where seen.insert(item.id).inserted {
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
        // An engine draws its own edge rows: its edges only say when to read.
        let newShowsEdge = engine == nil && (newEdge != .end || edgeHasEndView)
        let newShowsNewerEdge = engine == nil && newNewerEdge != .end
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
        // Only rows' values changed (nothing came, went or moved; no header, footer or edge changed):
        // the rows on screen take their new value in place, as WorkspacesListController did. No
        // snapshot, no diff, no layout pass here and no anchor: a row whose height changes asks the
        // layout again on its own, which keeps the reader as for any row that sizes (the layout's
        // correction above the reader's top edge, `keepReader` at rest, `holdAcrossPass` under a
        // scroll). A `reconfigureItems` snapshot for each live value re-solved the list's layout and
        // put the reader back on every update, a busy Mac's every tick.
        // Except an `.up` list on its newest row under a finger, a fling or its slide: no pass then keeps
        // its newest row's bottom (UIKit keeps a resized cell's top), so the snapshot path below
        // anchors it from the bottom as before.
        let keepsNewestBottom = direction == .up && followsNewest
            && (collectionView.isTracking || collectionView.isDecelerating || spring.isRunning)
        // Not on a row engine list: the engine draws its own rows in place (`engine.redraw`).
        if loaded, engine == nil, !rowsChanged, !slides, changedHeads.isEmpty, !edgeChanged, !newerEdgeChanged, !keepsNewestBottom {
            let shown = items
            items = next
            if redrawStaleCells() {
                applies += 1
                inPlaceApplies += 1
                return
            }
            // A row on screen changed height with its new value: it sizes inside this update, through
            // the snapshot path below, which keeps the reader (its anchor and restore) in every state:
            // at rest, under a finger or a fling, mid-slide. Left to UIKit's own self-sizing, the size
            // landed outside any pass, when UIKit chose, and moved the rows read (stress 1aa7d27c: every
            // `edits` case shifted 2-12 pt, in slide frames).
            items = shown
            resizedValueApplies += 1
        }
        // A few rows came or went out of view (a busy Mac's row from a page not read yet moving to the
        // top, under a scroll): an edit of the shown snapshot, the reader kept by the update itself.
        if loaded, rowsChanged, !slides,
           applyMembershipOutOfView(newSections: newSections, newOrder: newOrder, next: next, newShape: newShape,
                                    newHeads: newHeads, changedHeads: changedHeads, heldNewest: heldNewest,
                                    edges: EdgeChange(shows: newShowsEdge, showsNewer: newShowsNewerEdge,
                                                      changed: edgeChanged, newerChanged: newerEdgeChanged),
                                    beginApply: { stillQuerying = false; querying -= 1 }) {
            return
        }
        fullApplies += 1
        let distanceBefore = distanceToNewest

        // Rows that arrived at the newest end: the rows now on the newest side of the old newest row.
        let oldNewest = newestID(in: order)
        var arrivals = 0
        if !slides, loaded, heldNewest, let oldNewest, oldNewest != newestID(in: newOrder), let at = newOrder.firstIndex(of: oldNewest) {
            arrivals = direction == .down ? at : newOrder.count - 1 - at
        }
        let animates = animatesNewest && !UIAccessibility.isReduceMotionEnabled
        // A finger on the list, or a fling still moving it, holds the rows under it: rows that arrive
        // then land out of view, and slide in when the finger lifts or the fling ends at the newest
        // end (the spring never fights the scroll).
        let follows = followsNewest && !collectionView.isTracking && !collectionView.isDecelerating
        // A `.down` list following its newest row at rest stays at its top: the new rows show there,
        // the ones read move down under them, as UIKit's table did. Holding the old rows and sliding to
        // the new top left the list off its top for each arrival, and UIKit's own offset restore inside
        // the apply moved it by the new rows' height first: the list counted itself away from its newest
        // row (its window shrank) and, with a row a second, never got back (I8-7, the Feed's trace:
        // `rest move 0->242` inside the apply, then away at 363-455 pt).
        let pinsTop = direction == .down && !hostFollows && follows && arrivals > 0 && !spring.isRunning
        // Mid-slide (the indicator's jump to the top), it keeps the rows in place and the slide goes on
        // to the new top; an `.up` one slides to the new bottom (the rows below the reader are new).
        let slidesDown = direction == .down && follows && arrivals > 0 && animates && !pinsTop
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
        // A host that follows the newest row keeps it on its bottom edge itself: only a reader away
        // from it is kept here.
        // A host that holds the place moves the rows itself (a fold closing): a change of content is
        // left to it, but rows that came or went above the reader (an older page) are still kept.
        let keeps = hostFollows ? (!followsNewest && (!hostHoldsPlace || rowsChanged)) : (!follows || slidesDown || holdsForSlide)
        let anchor = !slides && (rowsChanged || !changed.isEmpty || !changedHeads.isEmpty || edgeResized) && loaded && keeps
            ? captureAnchor(fromBottom: direction == .up && followsNewest) : nil
        items = next
        order = newOrder
        shape = newShape
        heads = newHeads
        showsEdge = newShowsEdge
        showsNewerEdge = newShowsNewerEdge
        // Rows that leave keep their heights (a cleared filter measures none again), within the cap.
        if rowsChanged { for table in heights.keys { boundHeights(at: table); boundAbsentHeights(at: table) } }
        if rowsChanged, !editableIDs.isEmpty { editableIDs = editableIDs.filter { next[$0] != nil } }
        if !changedHeads.isEmpty || headHeights.count > 2 * Self.keptTextSizes * max(16, newHeads.count) {
            headHeights = headHeights.filter { key, _ in
                newHeads[key.id].map { key.text == (key.footer ? $0.footer : $0.header) && key.info == $0.info } ?? false
            }
        }

        var snapshot = NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>()
        for (key, ids) in keys {
            snapshot.appendSections([key])
            snapshot.appendItems(ids, toSection: key)
        }
        let present = Set(dataSource.snapshot().itemIdentifiers)
        var reconfigure = changed.filter { present.contains($0) }
        var reload: [CellID] = []
        if let engine {
            // The engine draws changed rows in place itself, or says which the snapshot redraws. Only
            // rows in both the old and the new list: reconfiguring one the new list leaves out traps.
            let changedIDs: [Item.ID] = changed.compactMap { (cell: CellID) -> Item.ID? in
                if case .row(let id) = cell { return id }
                return nil
            }
            let redraw = changedIDs.isEmpty ? PagedListRedraw<Item.ID>.inPlace : engine.redraw(changedIDs)
            reconfigure = redraw.reconfigure.map { CellID.row($0) }.filter { present.contains($0) && next[rowKey($0)] != nil }
            reload = redraw.reload.map { CellID.row($0) }.filter { present.contains($0) && next[rowKey($0)] != nil }
            // A row named in both is reloaded (a new cell): the snapshot raises on one in both lists.
            if !reload.isEmpty {
                let reloaded = Set(reload)
                reconfigure.removeAll { reloaded.contains($0) }
            }
        }
        if edgeChanged, present.contains(.edge), newShowsEdge { reconfigure.append(.edge) }
        if newerEdgeChanged, present.contains(.newerEdge), newShowsNewerEdge { reconfigure.append(.newerEdge) }
        snapshot.reconfigureItems(reconfigure)
        snapshot.reloadItems(reload)
        applies += 1
        // The new rows' move to the newest end is the slide (or, without motion, the jump) below,
        // the list's own: the layout pass doesn't pin them first. A host moves to them itself.
        arriving = !hostFollows && direction == .up && follows && arrivals > 0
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
        // A host's own pass work (its insets, a clamp to the end) runs after the restore below: from
        // here, so passes inside the snapshot apply or a header's redraw wait too.
        collectionView.defersOnLayout = hostFollows && anchor != nil
        // The engine's layout takes the new rows now, after the place was taken from the old ones.
        engine?.willApply()
        // A reorder at rest at the top slides on the collection view's own move animation (the place
        // is taken again after it).
        if slides || pinsTop { kept = nil }
        // UIKit's move of the offset inside the apply (it keeps the old first row) is not the reader
        // leaving the top: the indicator's away state waits for the pin below.
        pinningTop = pinsTop
        // The rows change: what the passes read of them before is read again (I8-9).
        (layout as? PagedListLayout)?.noteChange()
        if engine == nil || rowsChanged || !reconfigure.isEmpty || !reload.isEmpty {
            // No diff animation: a page lands out of view, or under a reader who stays put; rows that
            // arrive at the newest end slide in on the list's spring below.
            snapshotApplies += 1
            dataSource.apply(snapshot, animatingDifferences: slides)
        } else {
            // The same rows, drawn again in place by the engine (a streamed token): no batch update
            // over every visible cell, only the layout again for the heights that changed.
            layout.invalidateLayout()
        }
        if pinsTop { pinTop() }
        if !changedHeads.isEmpty { redrawHeads(Set(changedHeads)) }
        collectionView.layoutIfNeeded()
        if pinsTop { pinTop() }
        pinningTop = false
        arriving = false
        // Rows that came or went: put the reader back now, also mid-fling (an `.up` list's older page
        // lands above a reader who is still scrolling into it).
        if anchor != nil { restores += 1 }
        let used = anchor.flatMap { restore($0) }
        collectionView.flushOnLayout()
        let landingTrail = probe?.landingDetail == nil ? "" : trail.joined(separator: ",")
        placing = false
        // The update placed the reader with its own anchor: the place kept from before it is older
        // (taken a pass earlier, its reading row from the pass before that) and may keep another row,
        // which then moves the row this restore kept by whatever the update changed between the two
        // (stress run 46594251393, STRESS-down-fast-huge: a landing moved the reader 203 pt). The
        // place is taken again from where the update left the reader.
        if used != nil { kept = nil }
        keepReader()
        if !loaded, direction == .up, !hostFollows { scrollToNewest() }
        updating = false
        if arrivals > 0, followsNewest, !follows, !hostFollows {
            heldHeight += max(0, distanceToNewest - distanceBefore)
        }
        loaded = true
        // The state this update leaves is what the next frame draws: measure it once, here. A slide
        // at the top is the reorder itself, seen by the reader, not a shift of what they read; so are
        // new rows at the top of a `.down` list that stays there.
        if slides || pinsTop { shiftSample = nil }
        sampleShift(from: "update")
        if arrivals > 0, hostFollows {
            // The host follows the newest row (it moves there itself), or the reader is away: they count.
            if !followsNewest { newest.arrived += arrivals }
        } else if pinsTop {
            // At the top, with the new rows above the ones read: nothing to slide to, nothing to count.
            updateAway()
        } else if arrivals > 0 {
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
        // A scroll the screen asked for whose row left the list ends here.
        if let seek, dataSource.indexPath(for: seek.id) == nil {
            note(seekTrace: "seek row left on an update")
            endSeek(.notHeld)
        }
        // One that waited for its row starts once the row is here.
        startWaitingSeek()
    }

    /// A row cell's id (only called for `.row`).
    private func rowKey(_ id: CellID) -> Item.ID {
        guard case .row(let rowID) = id else { preconditionFailure("not a row") }
        return rowID
    }

    /// Whether `.end` shows a row (an end label).
    var edgeHasEndView = false

    /// Updates that changed only rows' values, drawn in place (tests).
    private(set) var inPlaceApplies = 0
    /// Value-only updates that changed a row's height on screen, sized inside the snapshot path (tests).
    private(set) var resizedValueApplies = 0
    /// Updates where a few rows came or went out of view, applied as an edit of the shown snapshot
    /// (``applyMembershipOutOfView``), and the ones that took the whole snapshot and anchor (tests).
    private(set) var membershipApplies = 0
    private(set) var fullApplies = 0
    /// Updates that put the reader back after their layout pass: the full path's restore from its
    /// anchor, and an out-of-view edit whose own offset missed the row being read (tests).
    private(set) var restores = 0
    /// The paging edges an update shows (``applyMembershipOutOfView``): whether each shows, and
    /// whether its state changed.
    private struct EdgeChange {
        var shows: Bool
        var showsNewer: Bool
        var changed: Bool
        var newerChanged: Bool
    }

    /// Rows came or went, every one of them out of view: above the reader's top edge or below the
    /// viewport, as a busy Mac's row from a page not read yet moves to the top while the person reads
    /// further down, or as a windowed model's move drops a hundred rows above the reader and brings
    /// a hundred below. A paging edge that comes, goes or changes state out of view goes with them
    /// (the spinner of a window that left the newest rows), and so does a rows section that comes or
    /// goes out of view (a group the window left or reached). The shown snapshot is edited (those
    /// rows, sections and edges inserted, deleted or redrawn, nothing rebuilt), and the update itself keeps the
    /// reader: its own offset puts the row being read where it was, set before the pass that lays
    /// the rows out, so no second pass and no restore. Any number of rows: the plan checks each one,
    /// and the edit costs what changed. A full snapshot, its diff, a pass at the old offset and the
    /// restore after cost 11.6 ms an update under the rig's scroll (ws-500-live8), and a window move
    /// took that path twice (listperf f39333fa). Returns false, changing nothing, for anything else
    /// (a row, edge or section on screen, a move, a row that changes section, rows the list follows to
    /// its newest end): the
    /// full path takes those.
    private func applyMembershipOutOfView(newSections: [(key: PagedListSectionKey, ids: [Item.ID])], newOrder: [Item.ID],
                                          next: [Item.ID: Item], newShape: [SectionShape], newHeads: [String: Head],
                                          changedHeads: [String], heldNewest: Bool, edges: EdgeChange,
                                          beginApply: () -> Void) -> Bool {
        // Sections may come or go out of view (``membershipPlan``); the ones that stay keep their order.
        // A row engine lays its own rows out: its updates take the full path.
        guard engine == nil, seek == nil, !spring.isRunning, !scrollingToTop, !(direction == .up && followsNewest) else { return false }
        let removed = order.filter { next[$0] == nil }
        let inserted = newOrder.filter { items[$0] == nil }
        let count = removed.count + inserted.count
        guard count > 0 else { return false }
        // Nothing else moved: the rows both lists hold keep their order.
        guard order.lazy.filter({ next[$0] != nil }).elementsEqual(newOrder.lazy.filter({ self.items[$0] != nil })) else { return false }
        // Rows that arrive at the newest end of a list that follows it slide in or wait for the finger:
        // the full path.
        var arrivals = 0
        if heldNewest, let oldNewest = newestID(in: order), oldNewest != newestID(in: newOrder),
           let at = newOrder.firstIndex(of: oldNewest) {
            arrivals = direction == .down ? at : newOrder.count - 1 - at
        }
        guard arrivals == 0 || !followsNewest else { return false }
        guard let plan = membershipPlan(newSections: newSections, removed: removed, inserted: inserted, next: next, edges: edges) else { return false }

        items = next
        order = newOrder
        shape = newShape
        heads = newHeads
        showsEdge = edges.shows
        showsNewerEdge = edges.showsNewer
        for table in heights.keys { boundHeights(at: table); boundAbsentHeights(at: table) }
        if !editableIDs.isEmpty { editableIDs = editableIDs.filter { next[$0] != nil } }
        if !changedHeads.isEmpty {
            headHeights = headHeights.filter { key, _ in
                newHeads[key.id].map { key.text == (key.footer ? $0.footer : $0.header) && key.info == $0.info } ?? false
            }
        }
        applies += 1
        membershipApplies += 1
        note("@m\(count)", 0)
        beginApply()
        updating = true
        placing = true
        // The update's own offset, set before the pass that lays the rows out: the row being read where
        // it was on screen, from the layout's frame for it after the edit (the rows that came or went
        // are all above it or below the viewport). UIKit does not ask the layout's target offset for a
        // snapshot applied without animation (kit units at 44d6b2a6: every such update missed).
        let readOffset = plan.readOffset
        dataSource.apply(plan.snapshot, animatingDifferences: false)
        querying += 1
        let placed = layout.layoutAttributesForItem(at: plan.readAfter)?.frame.minY
        querying -= 1
        if let placed, abs(placed - readOffset - collectionView.contentOffset.y) > 0.01 {
            collectionView.contentOffset.y = placed - readOffset
        }
        if !changedHeads.isEmpty { redrawHeads(Set(changedHeads)) }
        redrawStaleCells()
        collectionView.layoutIfNeeded()
        // A row sized in the pass: put the row back, and count it (a restore).
        querying += 1
        let miss = dataSource.indexPath(for: plan.reading.id)
            .flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame }
            .map { $0.minY - collectionView.contentOffset.y - readOffset }
        querying -= 1
        if let miss, abs(miss) > 0.25 {
            restores += 1
            correctOffset(by: miss)
        }
        placing = false
        updating = false
        kept = nil
        keepReader()
        sampleShift(from: "update")
        if arrivals > 0 { newest.arrived += arrivals }
        reportShift(plan.reading)
        queueReadAhead()
        return true
    }

    /// The edit of the shown snapshot for ``applyMembershipOutOfView``, and the row being read with
    /// where it is on screen; nil when a row that comes or goes is in view (or has no place to go).
    private func membershipPlan(newSections: [(key: PagedListSectionKey, ids: [Item.ID])], removed: [Item.ID],
                                inserted: [Item.ID], next: [Item.ID: Item], edges: EdgeChange)
        -> (snapshot: NSDiffableDataSourceSnapshot<PagedListSectionKey, CellID>, reading: Anchor.Row,
            readAfter: IndexPath, readOffset: CGFloat)? {
        querying += 1
        defer { querying -= 1 }
        let top = readerTop
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height
        func cellFrame(_ cell: CellID) -> CGRect? {
            dataSource.indexPath(for: cell).flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame }
        }
        func frame(_ id: Item.ID) -> CGRect? { cellFrame(.row(id)) }
        func outOfView(_ rect: CGRect) -> Bool { rect.maxY <= top + 0.5 || rect.minY >= bottom }
        let shown = dataSource.snapshot()
        // A rows section's span on screen: its header's top (else its first row's) to its footer's
        // bottom (else its last row's).
        func span(_ key: PagedListSectionKey) -> CGRect? {
            guard case .rows(_, let header, let footer) = key, let index = shown.indexOfSection(key) else { return nil }
            var rects: [CGRect] = []
            let ids = shown.itemIdentifiers(inSection: key)
            for (kind, shows) in [(UICollectionView.elementKindSectionHeader, header), (UICollectionView.elementKindSectionFooter, footer)] where shows {
                if let rect = collectionView.layoutAttributesForSupplementaryElement(ofKind: kind, at: IndexPath(item: 0, section: index))?.frame { rects.append(rect) }
            }
            rects += [ids.first, ids.last].compactMap { $0.flatMap(cellFrame) }
            guard let first = rects.first else { return nil }
            return rects.dropFirst().reduce(first) { $0.union($1) }
        }
        // The rows' sections: the ones both lists hold keep their order; one that leaves does so out of
        // view (its header and footer too), and one that comes lands out of view, next to a section
        // that stays (a windowed model's move that drops a section above the reader, or reaches one
        // below, as Workspaces' groups do: listperf 49866f18 took the full path for those).
        let oldKeys = shown.sectionIdentifiers.filter { if case .rows = $0 { true } else { false } }
        let newKeys = newSections.map(\.key)
        let oldSet = Set(oldKeys)
        let newSet = Set(newKeys)
        guard oldKeys.filter(newSet.contains) == newKeys.filter(oldSet.contains) else { return nil }
        let leaving = oldKeys.filter { !newSet.contains($0) }
        for key in leaving {
            guard let rect = span(key), outOfView(rect) else { return nil }
        }
        // Where each new section lands: under the section before it that stays, and above the one
        // after it; each side the list shows is out of view.
        for (at, key) in newKeys.enumerated() where !oldSet.contains(key) {
            let before = newKeys[..<at].last(where: oldSet.contains).flatMap(span)?.maxY
            let after = newKeys[(at + 1)...].first(where: oldSet.contains).flatMap(span)?.minY
            let sides = [before, after].compactMap { $0 }
            guard !sides.isEmpty, sides.allSatisfy({ $0 <= top + 0.5 }) || sides.allSatisfy({ $0 >= bottom }) else { return nil }
        }
        // A row that leaves from the viewport, or comes into it, is the reader's to see: the full path.
        for id in removed {
            guard let rect = frame(id), outOfView(rect) else { return nil }
        }
        let insertedSet = Set(inserted)
        for section in newSections where oldSet.contains(section.key) {
            for (at, id) in section.ids.enumerated() where insertedSet.contains(id) {
                // Where it lands: on the next row the list holds now, else under the one before it.
                let after = section.ids[(at + 1)...].first { items[$0] != nil && next[$0] != nil }
                let before = section.ids[..<at].last { items[$0] != nil && next[$0] != nil }
                guard let y = after.flatMap(frame)?.minY ?? before.flatMap(frame)?.maxY,
                      y <= top + 0.5 || y >= bottom else { return nil }
            }
        }
        // The row being read: the first one on screen under the reader's top edge that stays.
        var read: (IndexPath, CellID, CGRect)?
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let id = dataSource.itemIdentifier(for: indexPath), case .row(let rowID) = id, next[rowID] != nil,
                  let rect = collectionView.layoutAttributesForItem(at: indexPath)?.frame, rect.maxY > top + 0.5 else { continue }
            read = (indexPath, id, rect)
            break
        }
        guard let read else { return nil }
        let (readIP, readID, readFrame) = read
        var snapshot = shown
        // No row that stays changes section (the order alone does not say: the last row of one section
        // can become the first of the next).
        for section in newSections {
            let stays = section.ids.lazy.filter { self.items[$0] != nil }
            for id in [stays.first, stays.last].compactMap({ $0 }) where snapshot.sectionIdentifier(containingItem: .row(id)) != section.key {
                return nil
            }
        }
        snapshot.deleteItems(removed.map { CellID.row($0) })
        if !leaving.isEmpty { snapshot.deleteSections(leaving) }
        // Each new section goes under the one before it in the new order, else above the first that stays.
        for (at, key) in newKeys.enumerated() where !oldSet.contains(key) {
            if at > 0 {
                snapshot.insertSections([key], afterSection: newKeys[at - 1])
            } else {
                guard let after = newKeys.first(where: oldSet.contains) else { return nil }
                snapshot.insertSections([key], beforeSection: after)
            }
        }
        for section in newSections where !inserted.isEmpty {
            // Last first, a run of new rows at a time: each run goes before the row after it, which
            // the snapshot holds (a window move's hundred rows below are one run, one insert).
            var successor: CellID?
            var run: [CellID] = []
            func flush() {
                guard !run.isEmpty else { return }
                let rows = Array(run.reversed())
                if let successor {
                    snapshot.insertItems(rows, beforeItem: successor)
                } else {
                    snapshot.appendItems(rows, toSection: section.key)
                }
                run = []
            }
            for id in section.ids.reversed() {
                if insertedSet.contains(id) {
                    run.append(.row(id))
                } else {
                    flush()
                    successor = .row(id)
                }
            }
            flush()
        }
        // The paging edges: one that comes, goes or changes state does so out of view, or the full
        // path takes the update. A `.down` list has its newer edge on top, an `.up` one its older.
        let rowSections = newSections.map(\.key)
        guard let firstSection = rowSections.first, let lastSection = rowSections.last else { return nil }
        for (key, shows, changed) in [(PagedListSectionKey.edge, edges.shows, edges.changed),
                                      (.newerEdge, edges.showsNewer, edges.newerChanged)] {
            let cell: CellID = key == .edge ? .edge : .newerEdge
            let onTop = (key == .edge) == (direction == .up)
            let showed = snapshot.indexOfSection(key) != nil
            if showed, !shows {
                guard let rect = cellFrame(cell), outOfView(rect) else { return nil }
                snapshot.deleteSections([key])
            } else if !showed, shows {
                // Where it lands: above the first row the list keeps, or under the last.
                let rows = (onTop ? newSections.first?.ids : newSections.last?.ids) ?? []
                let kept = rows.filter { self.items[$0] != nil }
                // The row the reader reads stays and is on screen, so the list's first row that stays
                // is above the viewport's bottom and its last below its top: the edge lands out of view
                // when that row's outer side is (new rows next to it push it further out).
                guard let edgeRow = onTop ? kept.first : kept.last, let rect = frame(edgeRow) else { return nil }
                let y = onTop ? rect.minY : rect.maxY
                guard y <= top + 0.5 || y >= bottom else { return nil }
                if onTop { snapshot.insertSections([key], beforeSection: firstSection) } else { snapshot.insertSections([key], afterSection: lastSection) }
                snapshot.appendItems([cell], toSection: key)
            } else if showed, shows, changed {
                guard let rect = cellFrame(cell), outOfView(rect) else { return nil }
                snapshot.reconfigureItems([cell])
            }
        }
        guard let section = snapshot.sectionIdentifier(containingItem: readID),
              let sectionIndex = snapshot.indexOfSection(section),
              let item = snapshot.itemIdentifiers(inSection: section).firstIndex(of: readID) else { return nil }
        let reading = Anchor.Row(id: readID, index: flat(readIP, sectionStarts()), windowY: collectionView.convert(CGPoint(x: 0, y: readFrame.minY), to: nil).y)
        return (snapshot, reading, IndexPath(item: item, section: sectionIndex), readFrame.minY - collectionView.contentOffset.y)
    }

    /// Cells that came into view still drawing an old value (tests: the redraw below missed a cell).
    private(set) var staleOnDisplay = 0

    /// Draws the new value into every row cell that holds an old one: the cells on screen and the ones
    /// the collection view prepared ahead of the scroll (its subviews too, sized again off screen, so
    /// none comes into view at its old value's height). A row with no cell draws it as it is filled.
    /// Returns false when a row on screen, or one UIKit holds above the viewport (prepared ahead of an
    /// upward scroll), now draws at another height: it sizes inside an update that keeps the reader,
    /// not on its own, when UIKit chooses. Rows below the viewport size on their own (nothing read is
    /// under them). A height known for the new value is read from the cache; otherwise the cell is
    /// measured, a changed row at a time.
    @discardableResult
    private func redrawStaleCells() -> Bool {
        var keepsHeights = true
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height
        sizingStaleCells = true
        defer { sizingStaleCells = false }
        for case let cell as UICollectionViewCell & PagedListSizingView in collectionView.subviews
        where cell.sizing.isCurrent?() == false {
            cell.sizing.redraw?()
            guard keepsHeights, !cell.isHidden, cell.frame.minY < bottom else { continue }
            let width = cell.bounds.width
            let height = cell.sizing.knownHeight?(width, cell.traitCollection.preferredContentSizeCategory)
                ?? cell.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                withHorizontalFittingPriority: .required,
                                                verticalFittingPriority: .fittingSizeLevel).height
            if abs(height - cell.bounds.height) > 0.25 { keepsHeights = false }
        }
        return keepsHeights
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
        let y = bottom ? attributes.frame.maxY : attributes.frame.minY
        // A host's list is measured in its own visible bounds: a page the host's ancestors move or
        // scale whole (a push, a tab grid's zoom into a card) moves nothing the reader reads in it.
        if hostFollows { return y - collectionView.contentOffset.y }
        return collectionView.convert(CGPoint(x: 0, y: y), to: nil).y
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
            guard survivors.count > 1 else { return true }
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
        let reading = collectionView.isTracking || collectionView.isDecelerating || scrollingToTop || seek != nil
        guard loaded, !reading, !followsNewest, !hostHoldsPlace, !spring.isRunning, collectionView.window != nil else {
            kept = nil
            return
        }
        // Nothing moved since the place was taken (the rows kept their frames, the list its bounds, its
        // top inset and its place in the window): there is nothing to put back and the place is the same
        // (I8-9).
        if kept != nil, let at = keptAt, isFreshPass, at.generation == layoutGeneration, at.reading == passReading,
           at.bounds == collectionView.bounds, at.insetTop == collectionView.adjustedContentInset.top,
           at.originY == originY { return }
        if let kept { restore(kept) }
        takePlace()
    }

    /// The list's origin (content y 0) in the window: it moves with the scroll and with the list.
    private var originY: CGFloat { collectionView.convert(CGPoint.zero, to: nil).y }

    /// A layout pass whose visible cells are laid out for the bounds as they are now.
    private var isFreshPass: Bool { collectionView.laying > 0 && collectionView.laidBounds == collectionView.bounds }

    /// The layout's count of the changes that can move a row (``PagedListLayout/generation``). nil for
    /// a layout that does not count them: every pass then reads in full.
    private var layoutGeneration: Int? { (layout as? PagedListLayout)?.generation }

    /// Remembers where the reader is now.
    private func takePlace() {
        // The row being read as the list is now: a place taken at the end of a scroll (its last step
        // can carry the row the last pass read past the top edge) or inside a pass (before the pass's
        // own reading) would keep a row the restore no longer reads.
        takePassReading()
        let generation = layoutGeneration
        kept = nil
        if !followsNewest {
            placeCaptures += 1
            kept = captureAnchor()
        }
        keptAt = nil
        if kept != nil, isFreshPass, let generation, layoutGeneration == generation {
            keptAt = (generation: generation, bounds: collectionView.bounds, insetTop: collectionView.adjustedContentInset.top,
                      originY: originY, reading: passReading)
        }
        if case .row(let id)? = kept?.id {
            probe?.readingID = AnyHashable(id)
            report(id)
        }
    }

    private func report(_ id: Item.ID) {
        // A scroll the screen asked for (running, or waiting for its row) owns the reader until it ends.
        guard let onReading, id != lastReported, seek == nil, waitingSeek == nil else { return }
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
        let depth = ownMoveDepth
        ownMoveDepth = collectionView.offsetSetDepth
        collectionView.contentOffset.y = y
        ownMoveDepth = depth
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

    /// Puts a `.down` list that follows its newest row back at its top after UIKit's own offset
    /// restore inside an update moved it (it keeps the old first row): a correction, as the reader
    /// never left the top.
    private func pinTop() {
        let delta = newestOffset - collectionView.contentOffset.y
        guard abs(delta) > 0.01 else { return }
        correctOffset(by: delta)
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
        // A host owns its newest end (``PagedListEngineList``): it jumps there itself and says so
        // (``hostMovedReader()``); the list never moves the offset behind its back.
        guard !hostFollows else { return }
        interruptSeek()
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

    private func holdAcrossPass() {
        guard let hold = passHold else { return }
        passHold = nil
        guard let indexPath = dataSource.indexPath(for: hold.id), let cell = collectionView.cellForItem(at: indexPath) else { return }
        let delta = (cell.frame.minY - collectionView.contentOffset.y) - hold.top
        if abs(delta) > 0.25 { correctOffset(by: delta) }
    }

    /// Each layout pass: a short `.up` list sits at the bottom; an `.up` list that follows its newest
    /// row stays on it (keyboard, rotation, a row that grew); otherwise the bottom edge's move is
    /// answered as `pinning` says, and the reader is kept.
    private func didLayout() {
        syncHostFollows()
        guard !keeping, !laying else {
            passHold = nil
            return
        }
        laying = true
        defer {
            laying = false
            // Only a pass of the list's own layout: a pass run from the inset callback comes before
            // UIKit's own follow-up move of the offset (the same rule as #73462's).
            if collectionView.laying > 0 {
                geometryAtPass = (collectionView.bounds.size, collectionView.adjustedContentInset)
            }
        }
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
        if hostFollows {
            // The host owns the insets, the bottom edge and the newest end: only a reader away from it
            // is kept (rows above that sized themselves, a layout that landed off the main thread).
            guard places else { return }
            keepReader()
            return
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
    }

    /// The layer's layout ended: a correction the layout made in UIKit's own work after the pass (its
    /// sample already taken) and UIKit paid there too is settled, not left owed. Left owed, the
    /// person's next step paid it as UIKit's correction, and the next pass undid that step.
    private func didLayoutLayer() {
        defer {
            layerCorrected = 0
            layerMoved = 0
        }
        guard layerCorrected * layerMoved > 0 else { return }
        ledger.settle(abs(layerMoved) < abs(layerCorrected) ? layerMoved : layerCorrected)
    }

    /// Notes the row being read as this pass leaves the list (``passReading``): the row the frame-shift
    /// measure follows, so the restore keeps the row the measure reads.
    private func takePassReading() {
        guard loaded, !readingHolds() else { return }
        passReadings += 1
        querying += 1
        defer { querying -= 1 }
        readingBand = nil
        guard direction == .down || !followsNewest else {
            let reference = referenceRow()
            passReading = reference?.id
            passReadingFromBottom = reference?.bottom ?? false
            return
        }
        // ``referenceRow()``'s own reading for every list but an `.up` one at its newest end.
        let generation = layoutGeneration
        let scan = firstReadableScan()
        passReading = scan.row?.id
        passReadingFromBottom = false
        guard isFreshPass, let generation, layoutGeneration == generation, let found = scan.found,
              let low = readingLow(before: found.indexPath) else { return }
        readingBand = ReadingBand(generation: generation, id: found.id, low: low, high: found.frame.minY + 0.5,
                                  minY: found.frame.minY, maxY: found.frame.maxY)
    }

    /// The last full reading still holds (``ReadingBand``): no row moved since, the reader's top edge
    /// is still past the row before the one read and not past that row's top, and that row is still
    /// among the visible items, which this pass laid out for the bounds as they are.
    private func readingHolds() -> Bool {
        guard let band = readingBand, band.generation == layoutGeneration, passReading == band.id, !passReadingFromBottom,
              direction == .down || !followsNewest, isFreshPass else { return false }
        let top = readerTop
        return top > band.low && top <= band.high && top < band.maxY - 0.5
            && band.minY < collectionView.bounds.maxY - 1
    }

    /// The reader's top edge (content y) past which every row before the item at `indexPath` is above
    /// the reader or cut by the top edge, as ``firstReadable()`` skips them: past the top of the row
    /// right before it, by the same half point (its bottom, for a row under a point tall). Rows stack in
    /// list order, so the rows before that one end above its top. -infinity when no row is before it;
    /// nil when that row has no frame.
    private func readingLow(before indexPath: IndexPath) -> CGFloat? {
        var section = indexPath.section
        var item = indexPath.item - 1
        while section >= 0 {
            while item >= 0 {
                let path = IndexPath(item: item, section: section)
                if case .row? = dataSource.itemIdentifier(for: path) {
                    guard let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { return nil }
                    return min(frame.minY + 0.5, frame.maxY - 0.5)
                }
                item -= 1
            }
            section -= 1
            if section >= 0 { item = collectionView.numberOfItems(inSection: section) - 1 }
        }
        return -.infinity
    }

    /// The text size changed: every row and header sizes again from the new size's table (measured
    /// once per size), and the reader stays put.
    private func textSizeChanged() {
        keep(textSize: collectionView.traitCollection.preferredContentSizeCategory)
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        keepReader()
        if followsNewest, !hostFollows { scrollToNewest() }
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
                + "trail=\(trail.joined(separator: ",")) prev=\(previousInterval)")
        }
    }

    /// One offset move or layout correction for the probe's detail: its kind, the move, and `^` when
    /// it came inside another scroll callback.
    private func note(_ kind: String, _ delta: CGFloat) {
        guard probe?.shiftDetail != nil, trail.count < 24 else { return }
        let nested = kind.hasPrefix("A") ? scrollDepth > 0 : scrollDepth > 1
        trail.append("\(kind)\(nested ? "^" : "")\(String(format: "%+.1f", delta))")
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
        for indexPath in collectionView.indexPathsForVisibleItems.sorted().reversed() {
            guard let attributes = collectionView.layoutAttributesForItem(at: indexPath),
                  attributes.frame.minY < bottom - 0.5,
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if let first = found {
                return (first.0, id, flat(indexPath, starts) - first.1, true, first.2)
            }
            found = (id, flat(indexPath, starts), windowY(attributes, bottom: true))
        }
        return found.map { ($0.0, nil, nil, true, $0.2) }
    }

    /// The row being read: the first row whose top is in view. A row cut by the top edge counts as
    /// above the reader, as it does for the layout's correction (``PagedListLayout``) and the anchor's
    /// restore (``Anchor/straddles``), which keep the rows below it still when it changes height; only
    /// when no row's top is in view (one row taller than the list) is the cut row read. Following the
    /// cut row here while the restore kept the row below it measured that row's own growth and the rows
    /// inserted under it as shifts (stress run 46535783801: 22 of 22 cases, 19-148 pt). The stack's
    /// dc56421d, same rule.
    private func firstReadable() -> (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)? {
        firstReadableScan().row
    }

    /// ``firstReadable()``, with the row whose top is in view that it read (nil when it read the cut
    /// row): its index path and frame, for ``takePassReading()``'s band.
    private func firstReadableScan() -> (row: (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)?,
                                         found: (id: CellID, indexPath: IndexPath, frame: CGRect)?) {
        let top = readerTop
        let starts = sectionStarts()
        var cut: (CellID, Int, CGFloat)?
        var found: (CellID, Int, CGFloat)?
        var foundAt: (id: CellID, indexPath: IndexPath, frame: CGRect)?
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let attributes = collectionView.layoutAttributesForItem(at: indexPath),
                  attributes.frame.maxY > top + 0.5,
                  let id = dataSource.itemIdentifier(for: indexPath), case .row = id else { continue }
            if found == nil, attributes.frame.minY < top - 0.5 {
                if cut == nil { cut = (id, flat(indexPath, starts), windowY(attributes)) }
                continue
            }
            if let first = found {
                return ((first.0, id, flat(indexPath, starts) - first.1, false, first.2), foundAt)
            }
            found = (id, flat(indexPath, starts), windowY(attributes))
            foundAt = (id, indexPath, attributes.frame)
        }
        let row: (id: CellID, next: CellID?, gap: Int?, bottom: Bool, windowY: CGFloat)? = (found ?? cut).map { ($0.0, nil, nil, false, $0.2) }
        return (row, foundAt)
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

    // MARK: Prefetching

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        forward?.collectionView(collectionView, prefetchItemsAt: indexPaths)
        guard let prefetch else { return }
        let rows = rowItems(at: indexPaths)
        if !rows.isEmpty { prefetch(rows) }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        forward?.collectionView?(collectionView, cancelPrefetchingForItemsAt: indexPaths)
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

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        pullToRefresh?.willEndDragging(targetContentOffset: targetContentOffset)
        forward?.scrollViewWillEndDragging?(scrollView, withVelocity: velocity, targetContentOffset: targetContentOffset)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrollDepth += 1
        defer { scrollDepth -= 1 }
        let y = scrollView.contentOffset.y
        let delta = y - lastOffsetY
        // The layout's own correction (paid from the ledger below): never a host's move.
        var paid = false
        lastOffsetY = y
        let userMove = scrollView.isTracking || scrollView.isDecelerating || scrollingToTop
        var personMoves = (scrollView.isTracking || scrollView.isDecelerating) && corrections == 0 && ownMoves == 0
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
            paid = true
            note("p", delta)
        } else if userMove {
            explainedMoves += 1
            let kind = (querying > 0 ? "Q" : "") + (scrollView.isDragging ? "d" : scrollView.isTracking ? "t" : "u")
            if let request = collectionView.offsetRequest {
                // The set asked for the finger's or the fling's step; what it moved beyond that is
                // UIKit's (once per set: a callback nested in the same set is all UIKit's).
                let person = request.serial == countedRequest ? 0 : request.y - request.from
                countedRequest = request.serial
                ledger.explain(person)
                note(kind, person)
                if abs(delta - person) > 0.01 { note("K", delta - person) }
            } else {
                ledger.explain(delta)
                note(kind, delta)
            }
        } else {
            // A move no one in the list made: a screen's scroll from code, VoiceOver, an auto-scroller.
            // The reader's, as a finger's is: reorders wait until it rests (``isMoving``).
            lastUnexplainedMove = CACurrentMediaTime()
            // It decides whether the list follows its newest row as a finger's does: left as it was,
            // a list scrolled from code down from its top still followed its newest row, and every
            // row that arrived took the follow path (I7-6 probe 9f2d4695: 329 updates in 22 s).
            // Only the reader's: not UIKit's own move for a keyboard, an inset, a frame or a content
            // size that changed since the last pass, nor one inside the list's slide, arrival, seek or
            // owed corrections (#73462's `isReadersMoveAtRest`, the same predicate).
            if isReadersMoveAtRest(delta), !arriving {
                personMoves = true
                // The place kept is where the reader moved the list now: the next pass takes it again,
                // not puts the old one back (that undid each step of a scroll from code once the list
                // stopped following; #73462's `placeStale`).
                kept = nil
            }
            note("n", delta)
        }
        pullToRefresh?.scrolled()
        // Only the person's moves decide whether the list follows its newest row: the list's own
        // slide or a correction under a resting finger is not them leaving it.
        if hostFollows, !userMove, !paid, corrections == 0, ownMoves == 0, !updating, !keeping,
           collectionView.laying == 0, collectionView.layingLayer == 0, querying == 0 {
            // The host moved the rows on purpose (a jump, Find, the keyboard, its insets): the
            // reader's place is kept from here, never put back where it was.
            takePlace()
        }
        if personMoves, hostFollows {
            if onReading != nil, let id = readingRowID() { report(id) }
        } else if personMoves {
            let wasFollowing = followsNewest
            // At the end of the rows shown is the newest row only when the list holds it: a windowed
            // list's newer-edge spinner is not followed (its rows come from disk, not live).
            followsNewest = distanceToNewest - heldHeight <= 4 && newerEdge == .end
            if !followsNewest { heldHeight = 0 }
            if followsNewest, !wasFollowing { newest.arrived = 0 }
            if onReading != nil, let id = readingRowID() { report(id) }
        }
        if !pinningTop { updateAway() }
        readAheadIfNear()
        forward?.scrollViewDidScroll?(scrollView)
        // The host decides in its own scroll handling whether the reader left the newest row.
        syncHostFollows()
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
        // A host sets the insets and places the rows for them itself (``hostMovedReader()``).
        if !hostFollows { didLayout() }
        forward?.scrollViewDidChangeAdjustedContentInset?(scrollView)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // The person's finger wins over the list's own slide and a scroll the screen asked for; rows
        // held for it count as new.
        interruptSeek()
        spring.stop()
        if heldArrivals > 0 {
            newest.arrived += heldArrivals
            heldArrivals = 0
        }
        probe?.scrolling?(true)
        onDragBegan?()
        forward?.scrollViewWillBeginDragging?(scrollView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            rest()
            if !hostFollows { settleOnNewest() }
            takePlace()
            probe?.scrolling?(false)
        }
        forward?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        pullToRefresh?.endedDecelerating()
        rest()
        if !hostFollows { settleOnNewest() }
        takePlace()
        probe?.scrolling?(false)
        forward?.scrollViewDidEndDecelerating?(scrollView)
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
        if let should = forward?.scrollViewShouldScrollToTop?(scrollView), !should { return false }
        interruptSeek()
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
        if !hostFollows {
            followsNewest = direction == .down
            if followsNewest { newest.arrived = 0 }
        }
        takePlace()
        forward?.scrollViewDidScrollToTop?(scrollView)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollingToTop = false
        rest()
        takePlace()
        forward?.scrollViewDidEndScrollingAnimation?(scrollView)
    }

    // MARK: A host's newest end (PagedListEngineList)

    /// The host's following changed since the list last looked: back on the newest row the arrivals
    /// are seen and no place is kept; away from it, the place is taken where the reader is.
    func syncHostFollows() {
        guard let hostFollowing else { return }
        let follows = hostFollowing()
        guard follows != sawHostFollow else { return }
        sawHostFollow = follows
        if follows {
            let cleared = newest.arrived != 0
            newest.arrived = 0
            kept = nil
            // Read after the host's own scroll handling (where it decided it follows again): it hears
            // the cleared count here, not at the next step that may never come.
            if cleared { onHostNewestChange?() }
        } else if !collectionView.isTracking, !collectionView.isDecelerating {
            takePlace()
        }
    }

    /// The host moves the rows on purpose while set; cleared, the place is taken where they are.
    func setHostHoldsPlace(_ holds: Bool) {
        guard hostHoldsPlace != holds else { return }
        hostHoldsPlace = holds
        if holds { kept = nil } else { takePlace() }
    }

    /// The host moved the rows on purpose (a jump, the keyboard): its following is read again (a jump
    /// to the newest row clears the arrivals even when it moved no offset, so no scroll step read it),
    /// and the place is taken again here.
    func hostMovedReader() {
        syncHostFollows()
        guard loaded, !collectionView.isTracking, !collectionView.isDecelerating else { return }
        takePlace()
    }

    /// Where row `id` is in the list now.
    func indexPath(of id: Item.ID) -> IndexPath? { dataSource.indexPath(for: .row(id)) }

    // MARK: Forwarded to the screen

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        // A cell prepared ahead of the scroll before its row's value changed in place
        // (``redrawStaleCells()``) and missed by it draws the value the row has now.
        if let row = cell as? UICollectionViewCell & PagedListSizingView, row.sizing.isCurrent?() == false,
           let id = rowID(at: indexPath) {
            staleOnDisplay += 1
            configure(row, id)
        }
        // A row that comes into view shows its delete control as ``canEdit`` says now.
        if canEdit != nil || !editableIDs.isEmpty { refreshEditAccessory(cell, at: indexPath) }
        forward?.collectionView?(collectionView, willDisplay: cell, forItemAt: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        forward?.collectionView?(collectionView, didEndDisplaying: cell, forItemAt: indexPath)
    }

    // MARK: Text sizes

    /// `size` is shown: its table stays, and past ``keptTextSizes`` the size shown longest ago is
    /// dropped (rows and headers).
    private func keep(textSize size: UIContentSizeCategory) {
        if textSizes.last == size { return }
        textSizes.removeAll { $0 == size }
        textSizes.append(size)
        guard textSizes.count > Self.keptTextSizes else { return }
        let dropped = textSizes.removeFirst()
        heights = heights.filter { $0.key.size != dropped }
        shapeHeights = shapeHeights.filter { $0.key.size != dropped }
        #if DEBUG
        shapesChecked = shapesChecked.filter { $0.key.size != dropped }
        shapeChecks = shapeChecks.filter { $0.key.size != dropped }
        #endif
        headHeights = headHeights.filter { $0.key.textSize != dropped }
    }

    /// Drops the heights used longest ago at `size` once its table passes ``heightCap(rows:)``,
    /// down to three quarters of it, so a sort runs once per many measures.
    private func boundHeights(at key: HeightTable) {
        let cap = Self.heightCap(rows: items.count)
        guard let table = heights[key], table.count > cap else { return }
        let keep = cap - cap / 4
        let kept = table.sorted { $0.value.used > $1.value.used }.prefix(keep)
        heights[key] = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// Rows the list no longer holds keep their height (and the value it was measured for) up to
    /// ``absentHeightCap(rows:)`` per text size, the ones used longest ago going first: a cleared
    /// filter measures nothing again, and a windowed model's spilled values are not kept here past it.
    private func boundAbsentHeights(at key: HeightTable) {
        guard let table = heights[key], table.count > items.count else { return }
        let cap = Self.absentHeightCap(rows: items.count)
        let absent = table.filter { items[$0.key] == nil }
        guard absent.count > cap else { return }
        var kept = table
        for (id, _) in absent.sorted(by: { $0.value.used < $1.value.used }).prefix(absent.count - (cap - cap / 4)) {
            kept[id] = nil
        }
        heights[key] = kept
    }
    /// The most heights kept for rows the list no longer holds: as many as it holds, at least 250.
    static func absentHeightCap(rows: Int) -> Int { max(rows, 250) }

    // MARK: Holding updates

    /// The list cells: the grouped look's, and a list that edits (their delete control).
    private var usesListCells: Bool { appearance == .insetGrouped || canEdit != nil }

    /// A finger on the list, a fling, or a move no one in the list made, outside a scroll's own end
    /// callbacks.
    private var isMoving: Bool {
        menuOpen || seek != nil || scrollingToTop || spring.isRunning
            || (!endingScroll && (collectionView.isTracking || collectionView.isDecelerating || movedFromOutside))
    }

    /// A move of the offset at rest that the list didn't make and UIKit didn't make for a geometry
    /// change: the list's size and insets are as its last pass left them, no slide or seek runs, no
    /// correction is owed. A screen's scroll from code, VoiceOver's, a rig's display link.
    private func isReadersMoveAtRest(_ delta: CGFloat) -> Bool {
        abs(delta) > 0.01 && loaded && collectionView.window != nil && !spring.isRunning && seek == nil
            && querying == 0 && !scrollingToTop && abs(ledger.pending) < 0.5
            && collectionView.bounds.size == geometryAtPass.size && collectionView.adjustedContentInset == geometryAtPass.insets
    }
    /// The list's size and insets at its last own layout pass.
    private var geometryAtPass: (size: CGSize, insets: UIEdgeInsets) = (.zero, .zero)

    /// The offset moved in the last ``outsideMoveWindow`` by no one in the list: no finger, no fling,
    /// no correction, slide or layout of its own (a screen's scroll from code, VoiceOver, an
    /// auto-scroller, the list rig). That scroll is the reader's, as a finger's is: reorders wait until
    /// it rests, as WorkspacesListController's did. Without it, a live reorder landed mid-scroll on
    /// PagedList under such a scroll (listperf scrolls from code) and never on the list it replaced. The
    /// 0.1 s rest check lands what waited.
    private var movedFromOutside: Bool {
        CACurrentMediaTime() - lastUnexplainedMove < Self.outsideMoveWindow
    }
    /// When the offset last moved by no one in the list (``scrollViewDidScroll(_:)``).
    private var lastUnexplainedMove: CFTimeInterval = -.infinity
    static var outsideMoveWindow: CFTimeInterval { 0.1 }
    /// A row's context menu is open (from `willDisplayContextMenu` until it closes): reorders wait.
    private(set) var menuOpen = false

    /// On screen, at rest, at the top of the list.
    private var isAtRestAtTop: Bool {
        collectionView.window != nil && !isMoving && seek == nil
            && collectionView.contentOffset.y + collectionView.adjustedContentInset.top <= 0.5
    }

    /// `given` holds the rows shown, no more and no fewer, in another order or other sections (a row
    /// into or out of Needs You, a pin): a reorder. A value-only change is not one.
    private func isReorder(_ given: [PagedListSection<Item>]) -> Bool {
        let ids = given.flatMap { $0.items.map(\.id) }
        guard ids.count == order.count, Set(ids) == Set(order) else { return false }
        if ids != order { return true }
        let shown: [(String, Int)] = shape.compactMap { part in
            if case .rows(let id, _, _) = part.key { (id, part.count) } else { nil }
        }
        let next = given.map { ($0.id, $0.items.count) }
        return !shown.elementsEqual(next) { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    /// `given` has the sections shown, in their order, and rows the list does not show, every one before
    /// the row being read (above the reader's top edge, out of view); rows it no longer has are out of
    /// view too. Held while the list moves, it lands at rest like a reorder.
    private func arrivesOnlyAboveReader(_ given: [PagedListSection<Item>]) -> Bool {
        let shownSections = shape.compactMap { part -> String? in
            if case .rows(let id, _, _) = part.key { id } else { nil }
        }
        guard given.map(\.id) == shownSections else { return false }
        var position: [Item.ID: Int] = [:]
        var arrivals: [Item.ID] = []
        for section in given {
            for item in section.items where position[item.id] == nil {
                position[item.id] = position.count
                if items[item.id] == nil { arrivals.append(item.id) }
            }
        }
        guard !arrivals.isEmpty else { return false }
        querying += 1
        defer { querying -= 1 }
        let top = readerTop
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height
        // The row being read: the first one on screen under the reader's top edge that stays.
        var reading: Int?
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard case .row(let id)? = dataSource.itemIdentifier(for: indexPath), let at = position[id],
                  let rect = collectionView.layoutAttributesForItem(at: indexPath)?.frame, rect.maxY > top + 0.5 else { continue }
            reading = at
            break
        }
        guard let reading, arrivals.allSatisfy({ (position[$0] ?? reading) < reading }) else { return false }
        for id in order where position[id] == nil {
            guard let indexPath = dataSource.indexPath(for: .row(id)),
                  let rect = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
                  rect.maxY <= top + 0.5 || rect.minY >= bottom else { return false }
        }
        return true
    }

    /// The sections as shown, with `given`'s values for their rows and their headers: what a held
    /// reorder draws until the list rests.
    private func shownSections(withValuesOf given: [PagedListSection<Item>]) -> [PagedListSection<Item>] {
        var values: [Item.ID: Item] = [:]
        var givenHeads: [String: Head] = [:]
        for section in given {
            givenHeads[section.id] = Head(header: section.header, footer: section.footer, info: section.info)
            for item in section.items { values[item.id] = item }
        }
        var sections: [PagedListSection<Item>] = []
        var at = 0
        for part in shape {
            guard case .rows(let id, _, _) = part.key else { continue }
            let ids = order[at ..< min(order.count, at + part.count)]
            at += part.count
            let head = givenHeads[id] ?? heads[id]
            sections.append(PagedListSection(id, items: ids.compactMap { values[$0] ?? items[$0] },
                                             header: head?.header, footer: head?.footer, info: head?.info))
        }
        return sections
    }

    /// The list rests (a scroll's end callback): a held reorder lands now.
    private func rest() {
        endingScroll = true
        applyHeldReorder()
        endingScroll = false
    }

    private func applyHeldReorder() {
        guard let held = heldReorder, !isMoving else { return }
        // Away: the rest check sleeps until the list comes back (``cameBack()`` applies it).
        guard collectionView.window != nil else {
            stopWatchingForRest()
            return
        }
        heldReorder = nil
        restedReorders += 1
        update(sections: held.sections, edge: held.edge, newerEdge: held.newerEdge)
    }

    private func watchForRest() {
        guard restTimer == nil else { return }
        // A run-loop timer in the common modes, not the main queue: code that spins the run loop from
        // inside a main-queue block (a test host, a modal) never drains that queue.
        // The controller stops it once the reorder lands (``heldReorder``); a controller gone first
        // leaves a timer that does nothing until the run loop drops it with the list.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyHeldReorder() }
        }
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    private func stopWatchingForRest() {
        restTimer?.invalidate()
        restTimer = nil
    }

    /// Back on screen: the update held while away applies before the first frame.
    private func cameBack() {
        guard let held = heldAway else {
            // A reorder held under a fling when the screen was pushed lands before the first frame too.
            if heldReorder != nil {
                if isMoving { watchForRest() } else { applyHeldReorder() }
            }
            return
        }
        heldAway = nil
        update(sections: held.sections, edge: held.edge, newerEdge: held.newerEdge)
    }

    // MARK: Scrolling from the screen

    /// Lets `control` scroll this list and read it.
    func attach(_ control: PagedListControl<Item.ID>?) {
        guard control !== attachedControl else { return }
        // A control another list has attached since is that list's now: leave it alone.
        if let old = attachedControl, old.owner === self {
            // A control the screen replaced or removed no longer moves or reads this list.
            old.scroll = nil
            old.bottom = nil
            old.frame = nil
            old.focus = nil
        }
        attachedControl = control
        guard let control else { return }
        control.owner = self
        control.scroll = { [weak self] id, position, animated, completion in
            guard let self else {
                completion?(.notHeld)
                return
            }
            self.scroll(to: id, at: position, animated: animated, completion: completion)
        }
        control.bottom = { [weak self] in self?.visibleBottom ?? .infinity }
        control.frame = { [weak self] id in self?.frame(of: id) }
        control.focus = { [weak self] id in self?.accessibilityFocus(id) ?? false }
    }

    /// Posts VoiceOver's focus move (`.layoutChanged`); tests read what was posted.
    var postLayoutChanged: (Any) -> Void = { UIAccessibility.post(notification: .layoutChanged, argument: $0) }

    /// Moves VoiceOver to row `id`'s cell (``PagedListControl/accessibilityFocus(_:)``): false when
    /// the list doesn't hold the row or has no cell for it.
    func accessibilityFocus(_ id: Item.ID) -> Bool {
        guard let indexPath = dataSource.indexPath(for: .row(id)) else { return false }
        if collectionView.cellForItem(at: indexPath) == nil { collectionView.layoutIfNeeded() }
        guard let cell = collectionView.cellForItem(at: indexPath) else { return false }
        postLayoutChanged(cell)
        return true
    }

    /// The control the screen attached (``attach(_:)``).
    private weak var attachedControl: PagedListControl<Item.ID>?

    /// Where the visible area ends, from the list's top edge.
    var visibleBottom: CGFloat { collectionView.bounds.height - collectionView.adjustedContentInset.bottom }

    /// Row `id`'s frame from the list's top edge (nil: not held).
    func frame(of id: Item.ID) -> CGRect? {
        guard let indexPath = dataSource.indexPath(for: .row(id)),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
        return frame.offsetBy(dx: 0, dy: -collectionView.contentOffset.y)
    }

    /// Scrolls row `id` to `position` (``PagedListControl/scrollTo(_:at:animated:completion:)``). The
    /// move is the list's own (the shift measure explains it, ``moveOffset(to:)``); the reader isn't
    /// put back while it runs, and the place it ends at is kept. Animated, it rides a spring whose
    /// target is read each frame, so rows that land or size themselves on the way retarget it.
    func scroll(to id: Item.ID, at position: PagedListScrollPosition, animated: Bool,
                completion: ((PagedListScrollResult) -> Void)?) {
        seekRequests += 1
        let request = seekRequests
        // A new scroll replaces a waiting one without reporting the old reader in between.
        endWaitingSeek(.interrupted, reports: false)
        endSeek(.interrupted)
        // The ended scroll's completion asked for another one (running, or already ended): that one
        // wins, this one ends here.
        if seekRequests != request {
            note(seekTrace: "seek \(id) superseded")
            completion?(.interrupted)
            return
        }
        // The person's finger, the newest-rows slide, the status bar's scroll to top, or a path that
        // just interrupted a scroll (its completion asking again): they own the offset now.
        if interrupting || collectionView.isTracking || spring.isRunning || scrollingToTop {
            note(seekTrace: "seek \(id) refused: interrupting \(interrupting) tracking \(collectionView.isTracking) spring \(spring.isRunning) top \(scrollingToTop)")
            completion?(.interrupted)
            return
        }
        guard collectionView.window != nil else {
            note(seekTrace: "seek \(id) off screen")
            completion?(.notHeld)
            return
        }
        guard loaded, dataSource.indexPath(for: .row(id)) != nil else {
            // Not held yet (a windowed model reading it back from disk): wait for it, bounded.
            waitingSerial += 1
            let serial = waitingSerial
            waitingSeek = WaitingSeek(id: id, position: position, animated: animated, completion: completion, serial: serial)
            // A run-loop timer in the common modes, not a main-queue block: it fires during a
            // tracking loop and a nested run loop too (a main-queue block waits for the outer one).
            let timer = Timer(timeInterval: seekWaitLimit, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.waitingSeek?.serial == serial else { return }
                    self.endWaitingSeek(.notHeld)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            waitingTimer = timer
            note(seekTrace: "wait \(id)")
            return
        }
        collectionView.layoutIfNeeded()
        let align: Seek.Align
        switch position {
        case .top: align = .top
        case .center: align = .center
        case .visible:
            guard let frame = frame(of: id) else {
                completion?(.notHeld)
                return
            }
            let top = collectionView.adjustedContentInset.top
            if frame.minY < top - 0.5 || frame.height > visibleBottom - top {
                align = .top
            } else if frame.maxY > visibleBottom + 0.5 {
                align = .bottom
            } else {
                // It shows already: nothing moves.
                completion?(.arrived)
                return
            }
        }
        // The screen moves the list: the newest-rows slide and a fling stop where they are.
        spring.stop()
        if heldArrivals > 0 {
            newest.arrived += heldArrivals
            heldArrivals = 0
        }
        // Not following before the fling stops: an end callback UIKit runs inside the stop must not
        // start the newest-rows slide beside this scroll.
        heldHeight = 0
        followsNewest = false
        kept = nil
        if collectionView.isDecelerating { collectionView.setContentOffset(collectionView.contentOffset, animated: false) }
        spring.stop()
        seek = Seek(id: .row(id), align: align, completion: completion)
        if animated, !UIAccessibility.isReduceMotionEnabled {
            seekSpring.run(from: collectionView.contentOffset.y)
            return
        }
        // A jump: rows on the way size themselves as they come into view, so the place is read again
        // until it holds.
        for _ in 0 ..< 4 {
            guard let y = seekTarget(), abs(y - collectionView.contentOffset.y) > 0.25 else { break }
            moveOffset(to: y)
            collectionView.layoutIfNeeded()
        }
        let off = seekTarget().map { abs($0 - collectionView.contentOffset.y) > 0.5 } ?? false
        if off { note(seekTrace: "seek \(id) jump off by \(seekTarget().map { $0 - collectionView.contentOffset.y } ?? 0)") }
        endSeek(off ? .interrupted : .arrived)
    }

    /// Where the running scroll puts the offset now (nil: its row left the list).
    private func seekTarget() -> CGFloat? {
        guard let seek, let indexPath = dataSource.indexPath(for: seek.id),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
        let insets = collectionView.adjustedContentInset
        let visible = collectionView.bounds.height - insets.top - insets.bottom
        let y: CGFloat = switch seek.align {
        case .top: frame.minY - insets.top
        case .center: frame.midY - insets.top - visible / 2
        case .bottom: frame.maxY - insets.top - visible
        }
        return min(max(y, -insets.top), maxOffsetY)
    }

    /// Ends the running scroll, once: the list follows its newest row if it ended there, keeps the
    /// place it ended at, and tells the screen how it ended.
    private func endSeek(_ result: PagedListScrollResult) {
        guard let ended = seek else { return }
        seek = nil
        seekSpring.stop()
        followsNewest = distanceToNewest <= 4 && newerEdge == .end
        if followsNewest { newest.arrived = 0 }
        updateAway()
        takePlace()
        readAheadIfNear()
        let held = dataSource.indexPath(for: ended.id) != nil
        note(seekTrace: "seek \(ended.id) ended \(result) held \(held)")
        ended.completion?(result == .arrived && !held ? .notHeld : result)
        // A reorder held while the scroll ran lands now (unless the completion started another).
        applyHeldReorder()
    }

    /// Ends the running scroll because the person or the list takes the offset: a scroll asked from
    /// its completion is refused (``PagedListScrollResult/interrupted``).
    private func interruptSeek() {
        interrupting = true
        defer { interrupting = false }
        endWaitingSeek(.interrupted)
        endSeek(.interrupted)
    }

    /// Starts the scroll that waited for its row, once the list holds the row.
    private func startWaitingSeek() {
        guard let waiting = waitingSeek, loaded, collectionView.window != nil,
              dataSource.indexPath(for: .row(waiting.id)) != nil else { return }
        waitingSeek = nil
        waitingTimer?.invalidate()
        waitingTimer = nil
        note(seekTrace: "wait \(waiting.id) held")
        scroll(to: waiting.id, at: waiting.position, animated: waiting.animated, completion: waiting.completion)
    }

    /// Ends the scroll that waits for its row, once.
    private func endWaitingSeek(_ result: PagedListScrollResult, reports: Bool = true) {
        guard let ended = waitingSeek else { return }
        waitingSeek = nil
        waitingTimer?.invalidate()
        waitingTimer = nil
        note(seekTrace: "wait \(ended.id) ended \(result)")
        // The reader is the list's again: report where it is (not when another scroll takes over).
        if reports, seek == nil, let id = readingRowID() { report(id) }
        ended.completion?(result)
    }

    /// A scroll the screen asked for runs (tests).
    var isSeeking: Bool { seek != nil }
    /// A scroll waits for its row to be held (tests).
    var isWaitingToSeek: Bool { waitingSeek != nil }

    // MARK: Context menu and editing

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let contextMenu, indexPaths.count == 1, case .row(let id)? = dataSource.itemIdentifier(for: indexPaths[0]),
              let item = items[id], let menu = contextMenu(item) else { return nil }
        // Built once, as the press begins, from the row's value then. Reorders wait while it is open
        // (``menuOpen``), so the row under the finger keeps its place; the row's id names the menu.
        return UIContextMenuConfiguration(identifier: "\(id)" as NSString, previewProvider: nil) { _ in menu }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration,
                        animator: (any UIContextMenuInteractionAnimating)?) {
        menuOpened()
    }

    /// A list with no ``contextMenu`` answers none of the menu methods, so UICollectionView installs
    /// no context-menu interaction of its own over rows that carry their own SwiftUI `.contextMenu`.
    nonisolated override func responds(to selector: Selector!) -> Bool {
        if !answersMenus, let selector, pagedListMenuSelectors.contains(selector) { return false }
        return super.responds(to: selector)
    }
    /// Whether ``contextMenu`` is set, readable from ``responds(to:)`` (UIKit asks on the main thread).
    nonisolated(unsafe) private var answersMenus = false

    /// A row's menu opened: reorders wait until it closes.
    func menuOpened() { menuOpen = true }

    func collectionView(_ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
                        animator: (any UIContextMenuInteractionAnimating)?) {
        guard let animator else {
            menuClosed()
            return
        }
        animator.addCompletion { [weak self] in self?.menuClosed() }
    }

    /// The menu closed: a reorder held while it was open lands.
    func menuClosed() {
        menuOpen = false
        applyHeldReorder()
    }

    /// The screen's EditButton: rows ``canEdit`` accepts show their delete control.
    func setEditing(_ editing: Bool) {
        refreshEditAccessories()
        let editing = editing && canEdit != nil
        guard collectionView.isEditing != editing else { return }
        collectionView.isEditing = editing
        // The delete control narrows a row's content: rows size again (from heights measured in the
        // same mode), and the reader stays put.
        guard loaded, !editableIDs.isEmpty else { return }
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        keepReader()
    }

    /// Whether row `id` shows its delete control now (edit mode, a row ``canEdit`` accepts).
    private func showsDeleteControl(_ id: Item.ID) -> Bool {
        collectionView.isEditing && editableIDs.contains(id)
    }

    /// `resizes`: a visible row whose control changed sizes again now (never from `willDisplay`, which
    /// runs inside a layout pass: a cell about to show is sized by that pass).
    private func refreshEditAccessory(_ cell: UICollectionViewCell, at indexPath: IndexPath, resizes: Bool = false) {
        guard let listCell = cell as? UICollectionViewListCell, let id = rowID(at: indexPath), let item = items[id] else { return }
        let editable = canEdit?(item) ?? false
        if editable { editableIDs.insert(id) } else { editableIDs.remove(id) }
        guard editable == listCell.accessories.isEmpty else { return }
        listCell.accessories = editable ? [.delete(displayed: .whenEditing)] : []
        // Its width changes in edit mode: it sizes again from the matching height table.
        if resizes, collectionView.isEditing, loaded {
            var snapshot = dataSource.snapshot()
            if snapshot.indexOfItem(.row(id)) != nil {
                snapshot.reconfigureItems([.row(id)])
                dataSource.apply(snapshot, animatingDifferences: false)
            }
        }
    }

    /// A screen's `canEdit` that now answers differently for a row on screen (a permission revoked)
    /// shows or hides that row's delete control at once, without a new value for the row.
    private func refreshEditAccessories() {
        guard canEdit != nil || !editableIDs.isEmpty else { return }
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell) else { continue }
            refreshEditAccessory(cell, at: indexPath, resizes: true)
        }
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
#endif
