#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import OSLog
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard
private let restoreLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-list")

/// One item of the Workspaces list, as plain values: a row's whole input, so
/// the list reconfigures exactly the items whose value changed.
enum WorkspacesListItem: Equatable {
    /// "Needs You", "Pinned", "Workspaces" / "Recent": a title that scrolls with the rows.
    case title(String)
    /// Every Mac is offline (All Macs, no search), in the words the page shows.
    case asleep(WorkspacesList.AllOfflineNote)
    /// A Mac workspace group's header.
    case group(WorkspaceGroupHeaderModel)
    /// Group by Folder: a folder's header over its loose rows.
    case folder(WorkspaceFolderHeaderModel)
    /// One Mac's folded line (offline, not linked, or failed).
    case fold(WorkspaceFoldLineModel)
    case row(WorkspaceRowModel)
    /// Placeholder rows under the Mac lines while a Mac links.
    case loading

    var isRow: Bool {
        if case .row = self { return true }
        return false
    }

    /// Whether a cell filled from `other` shows what one filled from this would: equal values,
    /// or two rows that differ only in what no row draws (`WorkspaceRowModel.looksLike`).
    func looksLike(_ other: WorkspacesListItem) -> Bool {
        if case let .row(mine) = self, case let .row(theirs) = other { return mine.looksLike(theirs) }
        return self == other
    }
}

struct WorkspaceGroupHeaderModel: Equatable {
    var group: MacWorkspaceGroup
    var macID: String
    var count: Int
    var canEdit: Bool
}

struct WorkspaceFolderHeaderModel: Equatable {
    var folder: String
    var count: Int
}

struct WorkspaceFoldLineModel: Equatable {
    var fold: WorkspaceInbox.Fold
    var isOpen: Bool
    /// Filtered to this Mac: its rows alone, no line.
    var showsLine: Bool
    var typeSize: DynamicTypeSize
    var canReconnect: Bool
    var sameNames: MacNameDisambiguation
}

/// A view that reads the minute clock in its own body, so a tick redraws it and not the list
/// that holds it (a Mac line's "Last seen 4m ago").
struct OnMinute<Content: View>: View {
    let content: (Date) -> Content
    var body: some View { content(SurfaceMinuteClock.workspaces.now) }
}

/// The Workspaces list's sections and items, as the collection shows them.
struct WorkspacesListModel: Equatable {
    var sections: [ListSectionIDs] = []
    var items: [String: WorkspacesListItem] = [:]
    /// Which model this is (the inbox memo's build), and, for a model updated from another one
    /// with the same sections, that model's version and the items it changed: the list applies
    /// those items alone instead of comparing every section and item.
    var version = 0
    /// Which value this is: every model the owner builds or updates takes the next number
    /// (`nextSerial`), so the list knows a model it is handed a second time. 0: not numbered.
    var serial = 0
    var patchedFrom: Int?
    var patchedItems: Set<String> = []
    /// Of a patched model: the items that moved within their section (the rest kept their order).
    var patchedMoves: Set<String> = []
    /// The pages of workspaces the list was asked to show (`WorkspacesListPages`; nil: all of
    /// them), whether workspaces after them were left out, and the first row of each page after
    /// the first one shown.
    var pageWindow: Range<Int>?
    var hasMore = false
    var pageBreaks: [String] = []

    @MainActor private static var serials = 0
    /// The number of the next model built (`serial`).
    @MainActor static func nextSerial() -> Int {
        serials += 1
        return serials
    }
    /// The rows of workspaces before the pages shown, in them and after them (all 0 with no
    /// pages): where the pages are in the whole list (`WorkspacesListGeometry`).
    var rowsBefore = 0
    var rowsHeld = 0
    var rowsAfter = 0

    static func == (a: Self, b: Self) -> Bool { a.sections == b.sections && a.items == b.items }

    static func rowID(_ workspaceID: String) -> String { "ws.\(workspaceID)" }
}

/// A row cell's SwiftUI content.
typealias WorkspaceListRowCellContent = EquatableView<WorkspaceListRow>

/// What the list's owner gives the collection: each item's SwiftUI content
/// and its menu and swipe actions, all read on demand, and the refresh.
@MainActor
struct WorkspacesCollectionActions {
    /// A row's content (a concrete view, so a reused row cell updates its graph in place).
    var row: (WorkspaceRowModel) -> WorkspaceListRowCellContent
    /// Every other item's content (titles, group headers, Mac lines, placeholders).
    var content: (String, WorkspacesListItem) -> AnyView
    /// A row's or a group header's long-press menu, built when it opens.
    var menu: (String, WorkspacesListItem) -> UIMenu?
    /// A row's trailing swipe actions (nil: none).
    var swipe: (String, WorkspacesListItem) -> UISwipeActionsConfiguration?
    /// Pull to refresh (live only).
    var refresh: (() async -> Void)?
    /// A finger began to scroll the list (a pressed row's warm ahead lets go).
    var scrollBegan: (() -> Void)? = nil
    /// Show these pages of workspaces (`WorkspacesListPages`): the next one near the list's end,
    /// the one before near its start, without the ones far from the screen.
    var page: ((Range<Int>) -> Void)? = nil
    /// The page that holds a row of the whole list, counted over the rows that draw (the scroll
    /// indicator dragged to a place outside the pages shown).
    var pageOfRow: ((Int) -> Int)? = nil
    /// The list's model with these pages, now, and the owner shows them from here on: the pages
    /// under the screen in the frame it reaches them (`WorkspacesIndicatorMode.length`). Nil:
    /// the owner shows no pages (every workspace at once).
    var modelForPages: ((Range<Int>) -> WorkspacesListModel?)? = nil
    /// Whether the list moves too fast to read (the store's): the list says so as it scrolls, and
    /// holds a change of structure while it does (`holdsForFastScroll`).
    var motion: ListMotion? = nil
}

/// Scrolls the Workspaces list from its owner (the close popover, a fold
/// opening below the fold) and reads where its visible area ends.
@MainActor
final class WorkspacesListControl {
    weak var controller: WorkspacesListController?

    /// Brings an item to the top or the bottom of the visible area, then runs `completion`.
    func scrollTo(_ itemID: String, atTop: Bool, animated: Bool, completion: (() -> Void)? = nil) {
        guard let controller else { completion?(); return }
        controller.scrollTo(itemID, atTop: atTop, animated: animated, completion: completion)
    }

    /// Where the list's visible area ends (above the tab bar), in the list's space.
    var visibleBottom: CGFloat { controller?.visibleBottom ?? .infinity }

    /// Reveal Workspace in List: the item scrolls to the middle and flashes once. `pages`: the
    /// pages to show for an item outside the ones shown; it is in the middle from the pass that
    /// brings them.
    func reveal(_ itemID: String, showing pages: Range<Int>? = nil) {
        if let pages { controller?.reveal(itemID, showing: pages) } else { controller?.reveal(itemID) }
    }

    /// Where an item's content is drawn now (its cell, less the item's insets), in `view`'s
    /// space; nil when it is not on screen.
    func rowFrame(_ itemID: String, in view: UIView) -> CGRect? {
        controller?.rowFrame(itemID, in: view)
    }
}

/// The Workspaces list (SPEC 11.1) as a UIKit collection view: a plain list
/// layout, a diffable data source keyed by stable section and item ids, and
/// each item's SwiftUI content in a `UIHostingConfiguration`. A live update
/// applies at most one snapshot per run-loop turn and reconfigures only the
/// items whose value changed, so it costs O(changed rows); the SwiftUI List it
/// replaced re-diffed and re-laid out every row on each Mac tree update.
struct WorkspacesCollection: UIViewRepresentable {
    let model: WorkspacesListModel
    let actions: WorkspacesCollectionActions
    let control: WorkspacesListControl
    /// Rows came or went in the store (the list animates that).
    let membershipKey: Int

    func makeCoordinator() -> WorkspacesListController {
        WorkspacesListController(control: control)
    }

    func makeUIView(context: Context) -> WorkspacesCollectionView {
        context.coordinator.makeView()
    }

    func updateUIView(_ view: WorkspacesCollectionView, context: Context) {
        // A person's change (pin, group, filter) comes in an animated transaction.
        let animated = context.transaction.animation != nil && !context.transaction.disablesAnimations
        context.coordinator.update(model: model, actions: actions, animated: animated, membershipKey: membershipKey)
        // Room under the last row for the New Task button that floats over the list's bottom (the
        // keyboard's, while it is up: `setBottomRoom`).
        context.coordinator.setBottomRoom(context.environment.cmuxMobileFloatingBottomRoom)
        // The connection banner's slot over the list's top (`cmuxMobileBanner`): the list runs
        // under the bars, so the banner's SwiftUI safe-area inset never reaches it (T40).
        context.coordinator.setBannerInset(context.environment.cmuxMobileBannerInset)
    }
}

/// The list's collection view: its screen's content scroll view, so the
/// navigation bar's scroll edge, the search drawer and the tab bar's
/// minimize on scroll follow it.
final class WorkspacesCollectionView: UICollectionView {
    /// VoiceOver's three-finger scroll down at the top refreshes, as it does with `UIRefreshControl`.
    var accessibilityRefresh: (() -> Bool)?
    /// After each layout pass (the live structure's settle: `WorkspacesListController.settleShownCells`).
    var didLayout: (() -> Void)?
    /// Shows the indicator that stands in for the list's for a moment; false when the list's own is in use.
    var flashOwnIndicator: (() -> Bool)?

    /// The scroll view whose indicator stands in for the list's (`WorkspacesIndicatorProxy`): it
    /// says itself which touches are its own.
    weak var indicatorProxy: UIView?
    /// The indicator the app draws, while it takes a finger (`WorkspacesScrollKnob`).
    weak var ownIndicator: UIView?

    override func flashScrollIndicators() {
        if flashOwnIndicator?() == true { return }
        super.flashScrollIndicators()
    }

    /// A touch on an indicator that stands in for the list's is that indicator's. Hit testing goes
    /// by the order the subviews were added in, and the cells come after it, so the list would
    /// give it to a cell.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let indicatorProxy, let hit = indicatorProxy.hitTest(convert(point, to: indicatorProxy), with: event),
           self.point(inside: point, with: event) {
            return hit
        }
        if let ownIndicator, !ownIndicator.isHidden, ownIndicator.isUserInteractionEnabled, ownIndicator.frame.contains(point),
           self.point(inside: point, with: event) {
            return ownIndicator
        }
        return super.hitTest(point, with: event)
    }

    /// Inside the list's own layout pass (its rows may not change there).
    private(set) var isLayingOut = false

    override func layoutSubviews() {
        // Through `didLayout` too: an offset it sets is still inside this pass.
        isLayingOut = true
        defer { isLayingOut = false }
        #if DEBUG
        ListApplyProbe.shared.phase("ws.layout") { super.layoutSubviews() }
        #else
        super.layoutSubviews()
        #endif
        didLayout?()
    }

    /// The list joined or left a window (its keyboard inset is measured again).
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
        guard window != nil else { return }
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let controller = next as? UIViewController {
                controller.setContentScrollView(self, for: .top)
                controller.setContentScrollView(self, for: .bottom)
                break
            }
            responder = next
        }
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if direction == .up, accessibilityRefresh?() == true { return true }
        return super.accessibilityScroll(direction)
    }
}

/// Each item's height as SwiftUI measured it, for its value, the list's
/// width and the text size: a cell that comes on screen with a value it was
/// measured at before takes that height without a SwiftUI sizing pass (it
/// cost most of the main thread while scrolling). One cache per text size, so a
/// size the person switches back to keeps its heights (WS-18). Bounded by the
/// list's items at each size the person used (`prune`).
@MainActor
final class WorkspacesHeightCache {
    struct Key {
        var id: String
        var item: WorkspacesListItem
    }

    private struct Entry {
        var item: WorkspacesListItem
        var width: CGFloat
        var height: CGFloat
    }

    /// The heights measured at one text size.
    private struct Sized {
        var entries: [String: Entry] = [:]
        /// Row heights by shape: below the accessibility sizes a row is two
        /// single-line texts, so its height depends on its icon, not its words.
        var shapes: [String: (width: CGFloat, height: CGFloat)] = [:]
    }

    private var sizes: [UIContentSizeCategory: Sized] = [:]
    /// The list's text size, for a caller that names none (a cell names its own: its traits
    /// change with the person's text size before the list applies its next model).
    var textSize: UIContentSizeCategory = .large
    private(set) var hits = 0

    func height(_ key: Key, width: CGFloat, size: UIContentSizeCategory? = nil) -> CGFloat? {
        guard let height = known(key, width: width, size: size) else { return nil }
        hits += 1
        return height
    }

    /// As `height`, for a caller that sizes no cell with it (the list's length): not counted.
    func known(_ key: Key, width: CGFloat, size: UIContentSizeCategory? = nil) -> CGFloat? {
        // A Mac line's "Last seen 4m ago" moves on in its own view (`OnMinute`) with no new
        // value, so its height is measured each time, never cached (a few lines, one per Mac).
        if case .fold = key.item { return nil }
        let size = size ?? textSize
        guard let sized = sizes[size] else { return nil }
        if let shape = shape(key.item, size: size), let known = sized.shapes[shape], known.width == width {
            return known.height
        }
        guard let entry = sized.entries[key.id], entry.width == width, entry.item == key.item else { return nil }
        return entry.height
    }

    func store(_ key: Key, width: CGFloat, height: CGFloat, size: UIContentSizeCategory? = nil) {
        if case .fold = key.item { return }
        let size = size ?? textSize
        if let shape = shape(key.item, size: size) {
            sizes[size, default: Sized()].shapes[shape] = (width, height)
        } else {
            sizes[size, default: Sized()].entries[key.id] = Entry(item: key.item, width: width, height: height)
        }
    }

    /// Drops the heights of items the list no longer has, at every text size: a closed
    /// workspace's height never stays for the session.
    func prune(keeping ids: Set<String>) {
        for (size, sized) in sizes {
            sizes[size]?.entries = sized.entries.filter { ids.contains($0.key) }
        }
    }

    /// The items with a height of their own at `size` (tests).
    func entryIDs(at size: UIContentSizeCategory) -> Set<String> {
        guard let entries = sizes[size]?.entries else { return [] }
        return Set(entries.keys)
    }

    /// A row's shape: what its height depends on below the accessibility sizes
    /// (one line each for the name and the status, or the name alone). Nil at accessibility sizes,
    /// where the name and the status wrap to two lines: measured per row.
    private func shape(_ item: WorkspacesListItem, size: UIContentSizeCategory) -> String? {
        guard case let .row(model) = item, !size.isAccessibilityCategory else { return nil }
        let icon = model.workspace.icon ?? ""
        let iconKind = icon.isEmpty ? "none" : (WorkspaceSwatch.isSymbol(icon) ? "symbol" : "emoji")
        // One line (compact, or a blank status line that the row leaves out) or two.
        let oneLine = !WorkspaceRow.showsStatusLine(model.workspace, status: model.status, macName: model.macName, compact: model.compact)
        return "row.\(iconKind)\(oneLine ? ".compact" : "")"
    }
}

/// A list cell that takes its height from the cache when its value was measured before.
/// A plain cell, not a `UICollectionViewListCell`: a list cell asks its
/// hosting view for the separator's leading inset on every layout, a SwiftUI
/// layout pass per cell (a third of the main thread while scrolling). The list
/// layout still gives it swipe actions; it draws its own hairline.
final class WorkspacesListCell: UICollectionViewCell {
    var heights: WorkspacesHeightCache?
    var key: WorkspacesHeightCache.Key?
    /// The plain list's separator end, from the trailing edge.
    static let separatorTrailing: CGFloat = 16
    /// The keys of a live structure apply's slides and fades (`LiveCompensation.screenSpace`).
    static let liveAnimationPrefix = "live."
    /// A hairline under a row, from the rows' text column to 16 pt from the trailing edge.
    var showsSeparator = false {
        didSet { hairline.isHidden = !showsSeparator }
    }
    private let hairline = UIView()
    /// Whether the cell has a row's background (the theme's) or the clear one; nil: none set yet.
    var hasRowBackground: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        hairline.backgroundColor = .separator
        hairline.isUserInteractionEnabled = false
        hairline.isHidden = true
        addSubview(hairline)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        // A reused cell draws another row: a slide or fade left from the row it drew goes.
        for key in layer.animationKeys() ?? [] where key.hasPrefix(Self.liveAnimationPrefix) {
            layer.removeAnimation(forKey: key)
        }
        layer.masksToBounds = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 1 pt, as the plain list's separator measured on the iOS 26.5 simulator (3 px at 3x).
        let height: CGFloat = 1
        let size = DynamicTypeSize(traitCollection.preferredContentSizeCategory) ?? .large
        let leading = CmuxMobileListColumn.plain(size).text
        // To 16 pt from the trailing edge, where the plain list's separator ended
        // (measured: 1062 px from x = 96 px at 3x, 48 px short of the edge).
        hairline.frame = CGRect(x: leading, y: bounds.height - height, width: max(0, bounds.width - leading - Self.separatorTrailing), height: height)
        bringSubviewToFront(hairline)
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let width = attributes.size.width
        #if DEBUG
        ListApplyProbe.shared.count("ws.cell.fit")
        #endif
        // The cell's own text size: its traits follow the person's text size at once.
        let size = traitCollection.preferredContentSizeCategory
        if let key, let heights, let height = heights.height(key, width: width, size: size) {
            let fitted = attributes.copy() as? UICollectionViewLayoutAttributes ?? attributes
            fitted.size = CGSize(width: width, height: height)
            return fitted
        }
        let fitted = super.preferredLayoutAttributesFitting(attributes)
        #if DEBUG
        ListApplyProbe.shared.count("ws.cell.measure")
        #endif
        if let key, let heights { heights.store(key, width: width, height: fitted.size.height, size: size) }
        return fitted
    }
}

/// The Workspaces list's layout: the plain list, plus the offset a live structure apply asks for
/// (`WorkspacesLiveStructure`, `LiveCompensation.layoutTarget`): UIKit asks the layout where the
/// offset ends after an update, inside the update's own animation.
final class WorkspacesListLayout: UICollectionViewCompositionalLayout {
    /// While a live apply runs: the offset that keeps the row being read where it was on screen.
    var anchorTarget: (() -> CGFloat?)?
    /// Updates whose end offset the anchor set (tests).
    private(set) var anchoredTargets = 0

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        if let y = anchorTarget?() {
            anchoredTargets += 1
            return CGPoint(x: proposedContentOffset.x, y: y)
        }
        return super.targetContentOffset(forProposedContentOffset: proposedContentOffset)
    }

    /// Gives the layout the height of items it has not sized: the way a cell that comes on screen
    /// tells it (its preferred attributes), without the cell. A list row keeps the system's
    /// estimate until then, shorter than a row, so every row below an unsized one is laid out
    /// too high and the list is too short (`WorkspacesIndicatorMode.length` needs both right).
    /// Returns how many it took.
    func presize(_ items: [(attributes: UICollectionViewLayoutAttributes, height: CGFloat)]) -> Int {
        var taken = 0
        for (original, height) in items {
            guard let preferred = original.copy() as? UICollectionViewLayoutAttributes else { continue }
            preferred.size.height = height
            guard shouldInvalidateLayout(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original) else { continue }
            invalidateLayout(with: invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original))
            taken += 1
        }
        return taken
    }
}

@MainActor
final class WorkspacesListController: NSObject, UICollectionViewDelegate {
    /// How a live structure apply (`WorkspacesLiveStructure` on) keeps the rows on screen in place
    /// while it animates (the P1b prototype compares them; `screenSpace` is the one it ships on).
    enum LiveCompensation: String, CaseIterable, CustomStringConvertible {
        /// The snapshot and the offset at once, neither animated; then each row whose place on
        /// screen changed slides there from where it was, a row that came fades in, and a row that
        /// went fades out where it was. A row that kept its place on screen has no animation, and
        /// the list's bounds never animate.
        case screenSpace
        /// The snapshot and the offset in one `UIView.animate`: the moved cells and the list's
        /// bounds animate together, so a row that did not move should stay put on screen. Under a
        /// real finger they fall out of step: the stress rig (diag 3, 2026-12-04) saw the row being
        /// read drawn up to 57 pt off its place while the cell's position animation ran and the
        /// list's bounds animation had been dropped or stacked differently.
        case animationBlock
        /// The snapshot animated, then the offset set at once (the naive order: rows that did not
        /// move jump by the change and slide back).
        case afterApply
        /// The snapshot animated; the layout answers UIKit's end-offset question with the anchor's.
        case layoutTarget
        var description: String { rawValue }
    }

    private let control: WorkspacesListControl
    private var layout: WorkspacesListLayout?
    /// Where the list is among all its rows, and sending it to a place among them (`app`, `proxy`).
    let listPlace = WorkspacesListPlace()
    /// The list's scroll indicator, drawn by the app (`devswitch.workspaces.knob`, `app`).
    let knob = WorkspacesScrollKnob()
    /// The system's indicator of an empty scroll view over the list (`devswitch.workspaces.knob`, `proxy`).
    let proxy = WorkspacesIndicatorProxy()
    /// Whose scroll indicator the list shows, read with each model it is given.
    private(set) var indicatorMode = WorkspacesIndicatorMode.standard
    /// `WorkspacesIndicatorMode.length`: the room the layout keeps for the rows not held.
    let length = WorkspacesListLength()
    /// Tests: the live structure switch, whatever the defaults say.
    var liveStructureOverride: Bool?
    var liveCompensation: LiveCompensation = .screenSpace
    var isLiveStructure: Bool { liveStructureOverride ?? WorkspacesLiveStructure.isOn }
    /// A live structure change's animation (UIKit's own update length).
    static let structureDuration: TimeInterval = 0.3
    /// Live structure applies: animated, and the ones that applied with no animation (Reduce Motion
    /// counted apart: there no structure change animates, by the person's choice).
    private(set) var liveAnimatedCount = 0
    private(set) var unanimatedStructureCount = 0
    private(set) var reduceMotionStructureCount = 0
    /// `screenSpace` applies: rows on screen that slid to a new place, rows that faded in, and rows
    /// that left the screen drawn out by a copy of them (tests).
    private(set) var liveSlidRows = 0
    private(set) var liveFadedInRows = 0
    private(set) var liveLeavingRows = 0
    /// Rows that left the screen with no copy to draw them out (the snapshot gave none).
    private(set) var liveLeavingRowsNotCopied = 0
    /// Whether a leaving row's copy is made after the apply (the default) or, with
    /// `devswitch.workspaces.liveCopies` = `before`, before it (`applyInScreenSpace`).
    private static var copiesAfterApply: Bool {
        UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + "workspaces.liveCopies") != "before"
    }
    /// Cells `settleShownCells` found off their row's laid-out frame after a live apply, and the
    /// first one (tests).
    private(set) var settledCells = 0
    /// Of `settledCells`, the ones a layout pass after the apply found (`WorkspacesCollectionView.didLayout`).
    private(set) var settledInLayout = 0
    private(set) var firstSettledCell = ""
    /// A leaving row's copy's layer is named this and the row's id (the bench reads where each is drawn).
    static let leavingCopyName = "live.copy."
    /// Copies of leaving rows still in the list, and when each one's animation ends (each goes then).
    private var leavingCopies: [(view: UIView, ends: CFTimeInterval, id: String, gone: Bool)] = []
    /// How far `restore` has moved the copies with the offset, in all (`CopyCarry` reads the part since it began).
    private var copyOffsetCarried: CGFloat = 0
    /// `restore` calls inside one another (a layout pass of the outer one can run another): the outermost moves the copies.
    private var restoreDepth = 0
    /// Times a row's cell took over from its copy as the list brought the row back on screen (tests).
    private(set) var copyTakeovers = 0
    /// Rows off screen given their new height as their value changed (`presizeChanged`; tests).
    private(set) var presizedChangedCount = 0
    /// Copies of leaving rows still in the list (tests).
    var leavingCopiesShown: Int { leavingCopies.count }
    /// While `applyInScreenSpace` runs.
    private var inLiveApply = false
    /// Where each copy still in the list is laid out, in the list's content (tests).
    var leavingCopyFrames: [CGRect] { leavingCopies.map(\.view.frame) }
    /// Times a copy was moved with the offset that keeps the row being read in place (tests).
    private(set) var leavingCopiesMoved = 0
    /// Keys of the `screenSpace` animations: each one its own key, so one that starts while another
    /// runs adds to it (it retargets from where the row is drawn) instead of replacing it.
    private var liveAnimationSerial = 0
    private(set) var collectionView: WorkspacesCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<String, String>?
    private var actions: WorkspacesCollectionActions?
    /// The shown items' values (what the cells were configured from).
    private var items: [String: WorkspacesListItem] = [:]
    private var shownSections: [ListSectionIDs] = []
    /// The latest model, applied once per run-loop turn.
    private var pending: WorkspacesListModel?
    private var pendingAnimated = false
    private var applyScheduled = false
    private var membershipKey: Int?
    /// Pull to refresh under the search field (`ListPullToRefresh` says why not `UIRefreshControl`).
    private var pullToRefresh: ListPullToRefresh?
    /// When the list last moved (`scrollViewDidScroll`): a change that lands while it moves
    /// applies without animation (`isScrolling`).
    private var lastScrolled: CFTimeInterval = -.infinity
    /// Animated snapshots applied, and the ones held to a plain apply because the list was
    /// moving (tests and the rig read them).
    private(set) var animatedApplyCount = 0
    private(set) var unanimatedWhileScrollingCount = 0
    /// Snapshots and reconfigures applied (tests and the rig read them).
    private(set) var applyCount = 0
    /// Passes that applied waiting changes (one per run-loop turn however many updates came).
    private(set) var applyPasses = 0
    /// Passes that applied only a model's changed items (tests).
    private(set) var patchedApplyCount = 0
    /// The items the last pass redrew in place (tests).
    private(set) var lastReconfigured: [String] = []
    private var shownVersion = 0
    /// The number of the model shown (`WorkspacesListModel.serial`), and the times the owner
    /// handed that model over again (`length`; tests, the bench).
    private var shownSerial = 0
    private(set) var sameModelCount = 0
    private var pendingItems: Set<String>?
    private var pendingMoves: Set<String> = []
    private var lastMovedCount = 0
    private var lastWasPatched = false
    /// Passes that moved a patched model's moved items alone (tests).
    private(set) var movedApplyCount = 0
    /// Applies that kept the row being read in place (tests).
    private(set) var anchoredApplyCount = 0
    private(set) var reconfigureCount = 0

    init(control: WorkspacesListControl) {
        self.control = control
        super.init()
        control.controller = self
    }

    // MARK: Building the view

    func makeView() -> WorkspacesCollectionView {
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.backgroundColor = .clear
        config.headerMode = .none
        // The cells draw their own hairline: a list separator asks each cell's
        // hosting view for its leading alignment, a SwiftUI layout pass per cell.
        config.showsSeparators = false
        // Trailing only: a rightward swipe from the leading edge belongs to the team sidebar.
        config.leadingSwipeActionsConfigurationProvider = nil
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            self?.swipeActions(at: indexPath)
        }
        let listConfig = config
        let layout = WorkspacesListLayout { [weak self] index, environment in
            let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: environment)
            // The room for the rows of the pages not held (`WorkspacesListLength`): none unless
            // the list is as long as all its rows.
            let room: (top: CGFloat, bottom: CGFloat) = MainActor.assumeIsolated { self?.length.room(forSection: index) } ?? (top: 0, bottom: 0)
            // The gap SwiftUI's plain List drew between sections (`listSectionSpacing(4)`).
            section.contentInsets = NSDirectionalEdgeInsets(top: (index == 0 ? 0 : Self.sectionSpacing) + room.top, leading: 0,
                                                            bottom: room.bottom, trailing: 0)
            return section
        }
        self.layout = layout
        indicatorMode = WorkspacesIndicatorMode.current
        let view = WorkspacesCollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .onDrag
        view.contentInsetAdjustmentBehavior = .automatic
        // A row is a button (its press fill); the cell itself does not select.
        view.allowsSelection = false
        view.delegate = self
        view.accessibilityIdentifier = "workspaces.list"
        view.didLayout = { [weak self] in
            guard let self else { return }
            // After every pass: the content's length is the layout's then (an apply, a row sized).
            self.askForPages()
            self.restWithinEnd()
            self.knob.place()
            self.proxy.sync()
            self.measureRoomSoon()
            // Every list, live structure or not: after the row being read is put back (`restore`),
            // UIKit can leave a cell a pass behind its row's laid-out frame, and that frame drew the
            // row one row off for a frame before it snapped back (±61 pt on the volatility bench's
            // strict check, thousands of times a minute under a busy Mac, 2026-12-16).
            self.settleShownCells(inLayout: true)
        }

        // Rows reuse row cells only: a reused cell keeps its SwiftUI graph and updates it in place.
        let rowCell = UICollectionView.CellRegistration<WorkspacesListCell, String> { [weak self] cell, _, id in
            self?.configure(cell, id)
        }
        let otherCell = UICollectionView.CellRegistration<WorkspacesListCell, String> { [weak self] cell, _, id in
            self?.configure(cell, id)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: view) { [weak self] collectionView, indexPath, id in
            let isRow = MainActor.assumeIsolated { self?.items[id]?.isRow ?? false }
            return isRow ? collectionView.dequeueConfiguredReusableCell(using: rowCell, for: indexPath, item: id)
                : collectionView.dequeueConfiguredReusableCell(using: otherCell, for: indexPath, item: id)
        }
        collectionView = view
        observeKeyboard()
        view.onWindowChange = { [weak self] in self?.remeasureBottomInset() }
        listPlace.attach(to: view)
        listPlace.pageOfRow = { [weak self] row in self?.actions?.pageOfRow?(row) ?? row / WorkspacesListPages.size }
        listPlace.ask = { [weak self] pages in self?.showPages(pages) }
        listPlace.refresh(indicatorMode)
        knob.attach(to: view)
        view.ownIndicator = knob.touchView
        knob.geometry = { [weak self] in self?.listPlace.geometry() }
        knob.seek = { [weak self] place in self?.listPlace.seek(place) }
        knob.grabbed = { [weak self] in self?.actions?.scrollBegan?() }
        knob.refreshMode(indicatorMode == .app)
        proxy.attach(to: view)
        view.indicatorProxy = proxy.view
        proxy.geometry = { [weak self] in self?.listPlace.geometry() }
        proxy.seek = { [weak self] place in self?.listPlace.seek(place) }
        proxy.grabbed = { [weak self] in self?.actions?.scrollBegan?() }
        proxy.refreshMode(indicatorMode == .proxy)
        view.flashOwnIndicator = { [weak self] in
            guard let self else { return false }
            return self.knob.flash() || self.proxy.flash()
        }
        #if DEBUG
        ListApplyProbe.shared.shownRows["workspaces"] = { [weak self] in self?.shownRowsForProbe() ?? [] }
        ListApplyProbe.shared.listView["workspaces"] = { [weak view] in view }
        ListApplyProbe.shared.seek["workspaces"] = { [weak self] place in self?.seekForBench(place) }
        ListApplyProbe.shared.indicator["workspaces"] = { [weak self] in self?.indicatorForBench() }
        ListApplyProbe.shared.indicatorHeld["workspaces"] = { [weak self] in self?.indicatorIsHeld() ?? false }
        #endif
        return view
    }

    #if DEBUG
    /// The row cells on screen and the workspace each was filled with (the volatility bench).
    private func shownRowsForProbe() -> [ListApplyProbe.ShownRow] {
        guard let collectionView else { return [] }
        return collectionView.visibleCells.compactMap { cell -> ListApplyProbe.ShownRow? in
            guard let cell = cell as? WorkspacesListCell, let indexPath = collectionView.indexPath(for: cell),
                  let id = dataSource?.itemIdentifier(for: indexPath), items[id]?.isRow == true else { return nil }
            guard let last = shown[ObjectIdentifier(cell)], last.id == id, case let .row(model) = last.item else {
                return ListApplyProbe.ShownRow(id: id, value: nil)
            }
            return ListApplyProbe.ShownRow(id: id, value: AnyHashable(model.workspace))
        }
    }
    #endif

    /// Fills a cell with its item's current value, and remembers what it shows.
    private func configure(_ cell: WorkspacesListCell, _ id: String) {
        #if DEBUG
        ListApplyProbe.shared.count("ws.cell.configure")
        ListApplyProbe.shared.phase("ws.cell") { fill(cell, id) }
        #else
        fill(cell, id)
        #endif
    }

    private func fill(_ cell: WorkspacesListCell, _ id: String) {
        guard let item = items[id], let actions else { return }
        cell.heights = heights
        cell.key = WorkspacesHeightCache.Key(id: id, item: item)
        if case let .row(model) = item {
            cell.contentConfiguration = UIHostingConfiguration { actions.row(model) }
                .margins(.all, Self.margins(item))
                .minSize(width: nil, height: 0)
        } else {
            cell.contentConfiguration = UIHostingConfiguration { actions.content(id, item) }
                .margins(.all, Self.margins(item))
                .minSize(width: nil, height: 0)
        }
        // Only when it changes: setting a cell's background, the same one too, makes UIKit
        // invalidate the layout around it, once for every row a busy Mac redraws. The cell says
        // which it has: two backgrounds of the theme's color never compare equal (the color is
        // made anew, a dynamic one, each time it is read).
        // Every item draws the page's color under it, a header too: a header that slides to the
        // place of a row that went covers that row's fading copy, as a row does. Drawn clear, its
        // title showed over the copy's text for the length of the slide.
        if cell.hasRowBackground != true {
            var background = UIBackgroundConfiguration.clear()
            background.backgroundColor = theme.colors.bg.uiColor
            cell.backgroundConfiguration = background
            cell.hasRowBackground = true
        }
        // Rows draw the separator under them from the text column; titles, group
        // headers, Mac lines and placeholders draw none (as the SwiftUI list did).
        cell.showsSeparator = item.isRow
        shown[ObjectIdentifier(cell)] = (id, item)
    }

    /// Where an item's content is drawn now (`WorkspacesListControl.rowFrame`).
    func rowFrame(_ itemID: String, in view: UIView) -> CGRect? {
        guard let collectionView, collectionView.window != nil, let item = items[itemID],
              let indexPath = dataSource?.indexPath(for: itemID), let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        let margins = Self.margins(item)
        let flipped = cell.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let insets = UIEdgeInsets(top: margins.top, left: flipped ? margins.trailing : margins.leading,
                                  bottom: margins.bottom, right: flipped ? margins.leading : margins.trailing)
        return cell.convert(cell.bounds.inset(by: insets), to: view)
    }

    /// Each item's measured height for its value, width and text size.
    private let heights = WorkspacesHeightCache()
    /// The measured heights (tests).
    var heightCache: WorkspacesHeightCache { heights }

    /// What each cell was last filled with: a prepared cell that missed a
    /// change is filled again when it comes on screen.
    private var shown: [ObjectIdentifier: (id: String, item: WorkspacesListItem)] = [:]

    /// The space between sections, as the SwiftUI list had it.
    static let sectionSpacing: CGFloat = 4

    /// Each item's insets in its cell, as the SwiftUI list's row insets were.
    static func margins(_ item: WorkspacesListItem) -> EdgeInsets {
        switch item {
        case .row: EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 20)
        case .title: EdgeInsets(top: 14, leading: 0, bottom: 2, trailing: 20)
        case .group: EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 20)
        case .folder: EdgeInsets(top: 10, leading: 0, bottom: 2, trailing: 20)
        case .fold: EdgeInsets(top: 10, leading: 0, bottom: 4, trailing: 20)
        case .asleep: EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        case .loading: EdgeInsets()
        }
    }

    // MARK: Updates

    /// The connection banner's room the list carries: its first line rests under the banner.
    private var bannerInset = BannerContentInset()

    // MARK: Keyboard

    /// The list's bottom inset with no keyboard: room for the New Workspace button over its bottom.
    private var bottomRoom: CGFloat = 0
    /// The keyboard's end frame from its last notification, in screen coordinates (nil: none up).
    private var keyboardEnd: CGRect?

    /// The list owns its bottom inset, the keyboard's included: its frame ignores the keyboard
    /// (`WorkspacesList`), so the keyboard never resizes it. SwiftUI resized it in the keyboard's
    /// spring, and on iOS 27 a search field gaining focus (the bar sliding away and the keyboard
    /// rising at once) drew the list 164 pt up for a third of a second: the rows ran under the bar
    /// and the status bar, then snapped back (Aziz's iPhone, 2026-12-15).
    func setBottomRoom(_ room: CGFloat) {
        guard abs(room - bottomRoom) > 0.25 else { return }
        bottomRoom = room
        applyBottomInset()
    }

    private func observeKeyboard() {
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    /// The keyboard rises, changes height or goes down: the list's bottom inset follows it, in the
    /// keyboard's own animation, so the last rows stay reachable above it.
    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        guard let info = note.userInfo else { return }
        let hides = note.name == UIResponder.keyboardWillHideNotification
        keyboardEnd = hides ? nil : (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval ?? 0
        let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? UIView.AnimationCurve.easeInOut.rawValue
        guard duration > 0, collectionView?.window != nil else { return applyBottomInset() }
        UIView.animate(withDuration: duration, delay: 0, options: UIView.AnimationOptions(rawValue: UInt(curve) << 16)) {
            self.applyBottomInset()
        }
    }

    /// The docked keyboard's height over the list's bottom, less what UIKit already adds to the list's
    /// bottom inset (the tab bar's safe area, which the keyboard covers), as the Feed measures it; 0 with
    /// none (hidden, or floating on an iPad).
    private func keyboardOverlap(_ list: UIScrollView) -> CGFloat {
        guard let end = keyboardEnd, let window = list.window else { return 0 }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.minY < window.bounds.maxY - 0.5, frame.maxY >= window.bounds.maxY - 1 else { return 0 }
        let listBottom = list.convert(list.bounds, to: window).maxY
        let system = list.adjustedContentInset.bottom - list.contentInset.bottom
        return max(0, listBottom - frame.minY - system)
    }

    /// The safe area changed (a rotation, the list back in a window): the bottom inset is measured
    /// again at the end of the run-loop turn, once the new safe area is in.
    private func remeasureBottomInset() {
        guard !bottomInsetScheduled else { return }
        bottomInsetScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bottomInsetScheduled = false
                self.applyBottomInset()
            }
        }
    }

    private var bottomInsetScheduled = false

    private func applyBottomInset() {
        guard let list = collectionView else { return }
        let inset = max(bottomRoom, keyboardOverlap(list))
        guard abs(list.contentInset.bottom - inset) > 0.25 else { return }
        list.contentInset.bottom = inset
        list.verticalScrollIndicatorInsets.bottom = inset
    }

    func setBannerInset(_ inset: CGFloat) {
        guard let collectionView else { return }
        bannerInset.apply(inset, to: collectionView, animated: true)
    }

    func update(model: WorkspacesListModel, actions: WorkspacesCollectionActions, animated: Bool, membershipKey: Int) {
        self.actions = actions
        indicatorMode = WorkspacesIndicatorMode.current
        listPlace.refresh(indicatorMode)
        knob.refreshMode(indicatorMode == .app)
        proxy.refreshMode(indicatorMode == .proxy)
        configureRefresh(actions.refresh != nil)
        // Rows coming or going animate; a live reorder or a content change does not.
        if let previous = self.membershipKey, previous != membershipKey { pendingAnimated = true }
        self.membershipKey = membershipKey
        if animated { pendingAnimated = true }
        // A model updated from the one shown (or from the one already waiting), with the same
        // sections: only its changed items need applying. Anything else compares the whole list.
        let base = pending?.version ?? shownVersion
        if let from = model.patchedFrom, from == base, pending == nil || pendingItems != nil {
            pendingItems = (pendingItems ?? []).union(model.patchedItems)
            pendingMoves.formUnion(model.patchedMoves)
        } else {
            pendingItems = nil
            pendingMoves = []
        }
        // `length`: the model the list shows already. `showNow` took it from the owner in the
        // frame the screen reached its pages, and the owner's next pass hands the same one over:
        // nothing to apply. (Real flings, 10 down and 10 up, 2026-12-06: one apply more a page
        // turn than the list with no room kept, 505 and 479 against 448 and 438.)
        if indicatorMode == .length, pending == nil, deferredSections == nil, model.serial != 0, model.serial == shownSerial {
            pendingAnimated = false
            sameModelCount += 1
            return
        }
        pending = model
        if shownSections.isEmpty, !model.sections.isEmpty {
            // The list's first items, over a list that draws nothing: the page's placeholder rows or
            // its empty state (SwiftUI, over this list) go in the update that brought them, so these
            // apply in it too, and that one frame has both or neither, never the band empty between
            // (T42: the Mac line and the list's placeholder rows came a run-loop turn later, faded in
            // from transparent, and six frames showed nothing). `applyOrder` shows them unanimated.
            applyPending()
            return
        }
        guard !applyScheduled else { return }
        applyScheduled = true
        // Every write of this run-loop turn (a burst from the Mac) becomes one apply.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.applyPending() }
        }
    }

    private func applyPending() {
        applyScheduled = false
        if let next = pending, holdsForFastScroll(next, now: ProcessInfo.processInfo.systemUptime) {
            watchForSlow()
            return
        }
        stopWatchingForSlow()
        applyPasses += 1
        #if DEBUG
        let started = CACurrentMediaTime()
        let configured = reconfigureCount
        defer { noteApply(started: started, configuredBefore: configured) }
        #endif
        heights.textSize = collectionView?.traitCollection.preferredContentSizeCategory ?? .large
        guard let next = pending, let dataSource else { return }
        pending = nil
        // The layout passes inside the apply see the new rows at the old offset (`applyingRows`):
        // the list asks for pages once the row being read is back in place.
        applyingRows = true
        defer {
            applyingRows = false
            fillUnderScreen()
            askForPages()
        }
        // (Before the ask above.) A place the scroll indicator was dragged to shows once its pages are in.
        defer { listPlace.applied() }
        // Other pages (`askForPages`): the rows on screen stay where they are, with no animation,
        // as rows leave or come far above and below them.
        let pagesMoved = pageWindow != next.pageWindow
        // Reveal in List for a row outside the pages shown (`reveal(_:showing:)`): this model
        // brings it. (Other pages without it: the owner showed something else, and it is let go.)
        let revealing = revealAfterPages.flatMap { next.items[$0] != nil ? $0 : nil }
        if revealing != nil || pagesMoved { revealAfterPages = nil }
        // Until this model shows, the rows on screen are the last window's (`readingAnchor`).
        shownPagesStart = pageWindow?.lowerBound ?? 0
        defer { shownPagesStart = pageWindow?.lowerBound ?? 0 }
        #if DEBUG
        let places = next.pageWindow.map { ($0.lowerBound * WorkspacesListPages.size)..<($0.upperBound * WorkspacesListPages.size) }
        ListApplyProbe.shared.pageWindow["workspaces"] = places
        if pagesMoved || hasMore != next.hasMore, let places { ListApplyProbe.shared.onPage?("workspaces", places, next.hasMore) }
        #endif
        pageWindow = next.pageWindow
        hasMore = next.hasMore
        pageBreaks = next.pageBreaks
        listPlace.pageWindow = next.pageWindow
        let rowsCame = listPlace.rows.held != next.rowsHeld
        listPlace.rows = (next.rowsBefore, next.rowsHeld, next.rowsAfter)
        // `length`: the room for the rows of the pages this model does not hold is the layout's
        // from this apply on, and settled after it. How far into the rows held the list is now
        // is kept when other pages come with none of the rows on screen among them.
        let snapshotsBefore = applyCount
        let intoHeld = collectionView.map { $0.contentOffset.y - length.laidOut.before }
        roomSettled = false
        keepRoom(for: next, pagesMoved: pagesMoved, rowsCame: rowsCame)
        defer {
            if !roomSettled { settleRoom(rowsChanged: applyCount != snapshotsBefore, keepingReader: !jumpingToPages && revealing == nil) }
        }
        let changedItems = pendingItems
        let movedItems = pendingMoves
        lastMovedCount = movedItems.count
        lastWasPatched = changedItems != nil
        pendingItems = nil
        pendingMoves = []
        shownVersion = next.version
        shownSerial = next.serial
        var animated = pendingAnimated && !UIAccessibility.isReduceMotionEnabled && collectionView?.window != nil
        pendingAnimated = false
        let live = isLiveStructure
        if live {
            // Live structure: every structure change animates, a live one from the Mac and one
            // under a moving list too (Reduce Motion aside); the rows on screen stay in place.
            animated = !UIAccessibility.isReduceMotionEnabled && collectionView?.window != nil
        } else if animated, isScrolling(now: CACurrentMediaTime()) {
            // Never an animated whole-list snapshot under a moving list (a new workspace or a Needs
            // You change from a busy Mac, mid-scroll): it animated every row, and the frame it ran
            // in dropped. The change shows at once instead; at rest, rows still animate in.
            animated = false
            unanimatedWhileScrollingCount += 1
        }
        // Rows a page brings or takes are off screen: nothing to animate, live structure or not
        // (its animated apply copies and slides the rows on screen, a frame or two of work a
        // page change does not need).
        if pagesMoved { animated = false }
        // The first list shows at once (`applyOrder`).
        if shownSections.isEmpty { animated = false }
        if animated { animatedApplyCount += 1 }
        #if DEBUG
        ListApplyProbe.shared.applied("workspaces")
        #endif
        let sections: [ListSectionIDs]
        let plan: ListApplyPlan
        // A reorder a scroll holds back: the list still shows `shownSections`, and the model has
        // moved on from the order it held. A patched model's own moves are then not the edit from
        // what is shown: its whole order is the target, diffed against `shownSections`.
        let held = deferredSections != nil
        if let changedItems, !shownSections.isEmpty {
            // The shown sections, with only the moved items in new places: the changed items alone
            // are compared and redrawn (O(changed)).
            sections = movedItems.isEmpty && !held ? shownSections : next.sections
            plan = ListApplyPlan(orderChanged: held ? sections != shownSections : !movedItems.isEmpty, membershipChanged: false,
                                 reconfigure: changedItems.filter { id in
                                     guard let before = items[id], let after = next.items[id] else { return false }
                                     return !Self.keepsCell(before, after)
                                 })
            patchedApplyCount += 1
        } else {
            sections = ListSectionIDs.unique(next.sections)
            plan = Self.timed("ws.plan") {
                ListApplyPlan.make(old: shownSections, oldItems: items, new: sections, newItems: next.items, same: Self.keepsCell)
            }
        }
        if indicatorMode == .length, pagesMoved || rowsCame {
            // The rows this model brings: the layout has no height for them yet.
            for id in next.items.keys where items[id] == nil { heightsWaiting.insert(id) }
        }
        items = next.items
        lastReconfigured = plan.reconfigure
        // Rows came or went: the heights of rows the list no longer has go, at every text size.
        if plan.membershipChanged {
            heights.prune(keeping: Set(next.items.keys))
            selfSized.formIntersection(next.items.keys)
            heightsWaiting.formIntersection(next.items.keys)
        }
        let now = CACurrentMediaTime()
        // A live reorder while the person scrolls (finger down or coasting) waits for the scroll
        // to rest: the rows update in place, and the order catches up in one apply at rest
        // (`applyDeferredOrder`). Rows coming or going, and a row into or out of Needs You (a
        // change of a section's rows), apply at once. Moving a row of a long list re-lays out
        // every row between its places, a frame's budget on a busy Mac's every tick.
        // Live structure holds nothing: the order shows on the next frame, mid-scroll too.
        if !live, plan.orderChanged, !plan.membershipChanged, !shownSections.isEmpty, isScrolling(now: now),
           changedItems != nil || Self.sameRows(shownSections, sections) {
            deferredSections = sections
            deferredReorderCount += 1
            #if DEBUG
            ListApplyProbe.shared.onHeld?("workspaces")
            #endif
            noteReorderCounts()
            watchForRest()
            reconfigureShown(plan.reconfigure, keepingReader: true)
            return
        }
        // At rest, or the model's order is the one shown again: nothing stays held.
        deferredSections = nil
        guard !plan.isEmpty || dataSource.snapshot().numberOfSections == 0 && !sections.isEmpty else { return }
        if plan.orderChanged, !plan.membershipChanged, !shownSections.isEmpty, isAtRestAtTop() {
            // At the top, at rest: a row moving to the top slides there.
            animated = !UIAccessibility.isReduceMotionEnabled
        }
        if animated, !live, rowsAboveReaderChange(to: sections) {
            // A row came, went or moved above the screen. Animated, the collection view moves its
            // offset for the rows above inside the animation while the cells take their new
            // places at once: the rows on screen jumped by up to a row and eased back (a busy
            // 10,000-row Mac, parked mid-list, 2026-12-05). Nothing of the change is on screen
            // to animate: it applies at once, with the row being read kept where it is.
            animated = false
            unanimatedAboveReaderCount += 1
        }
        // Other pages: where the rows on screen were, to check after the apply that they stayed.
        // (Not for pages the scroll indicator was dragged to: the list goes to other rows there.)
        // (Nor for pages the list was sent to with no row of them on screen: `fillUnderScreen`.)
        // (Nor for the pages of a row to reveal: the list goes to that row.)
        let pageAnchor = pagesMoved && !topAfterPages && !listPlace.isSeeking && !jumpingToPages && revealing == nil ? readingAnchor() : nil
        // The first page coming back for a tap on the status bar replaces every row on screen:
        // what was drawn fades out over the list as it scrolls up to its top (`showTop`), so
        // the rows never cut from one set to another in one frame.
        let topCover = pagesMoved && topAfterPages ? coverForTop() : nil
        pagesChanging = pagesMoved
        // A live apply redraws the changed rows on screen in its own pass (`applyInScreenSpace`).
        let redrawnInApply = applyOrder(sections, plan: plan, moved: changedItems != nil && !held ? movedItems : nil,
                                        animated: animated, live: live, redraw: plan.reconfigure)
        pagesChanging = false
        settleRoom(rowsChanged: applyCount != snapshotsBefore, keepingReader: !jumpingToPages && revealing == nil)
        if pagesMoved, !jumpingToPages, !topAfterPages, revealing == nil, let intoHeld { stayInRowsHeld(intoHeld) }
        if pagesMoved { notePageApply(pageAnchor) }
        if pagesMoved, topAfterPages, let collectionView {
            topAfterPages = false
            showTop(of: collectionView)
            if let topCover { fadeTopCover(topCover) }
        } else {
            topCover?.removeFromSuperview()
        }
        if let revealing { showRevealed(revealing) }
        // Changed rows: the cells on screen take their new value in place (only a
        // cell whose height changes asks the layout again); every other cell is
        // filled when it is dequeued or comes on screen. A `reconfigureItems`
        // snapshot re-solved the whole list's layout for each change.
        if !redrawnInApply { reconfigureShown(plan.reconfigure, keepingReader: live || !animated) }
    }

    /// Structure changes that were not animated because they changed the rows above the screen
    /// (tests).
    private(set) var unanimatedAboveReaderCount = 0

    /// Whether `sections` differ from the sections shown in what comes before the first row on
    /// screen (rows, and the headers they sit under). False at the top of the list, where
    /// nothing is above.
    private func rowsAboveReaderChange(to sections: [ListSectionIDs]) -> Bool {
        guard let collectionView, collectionView.window != nil, !shownSections.isEmpty else { return false }
        guard collectionView.contentOffset.y + collectionView.adjustedContentInset.top > 0.5 else { return false }
        // The row being read (`readingAnchor`), not the first cell UIKit holds: that one can sit
        // under the navigation bar, and a row coming between it and the row being read is above
        // the screen too.
        guard let reader = readingAnchor()?.ids.first?.id else { return true }
        func above(_ sections: [ListSectionIDs]) -> [String]? {
            var found: [String] = []
            for section in sections {
                found.append("\u{1F}" + section.id)
                for item in section.items {
                    if item == reader { return found }
                    found.append(item)
                }
            }
            return nil
        }
        guard let before = above(shownSections), let after = above(sections) else { return true }
        return before != after
    }

    /// The list's top after a tap on the status bar brought the first page back
    /// (`scrollViewShouldScrollToTop`): the list starts `topLead` screens below it and scrolls up
    /// to it, as the status bar's own scroll to the top ends (at once with Reduce Motion). The
    /// rows it left were pages away: nothing can scroll past them all in the time a tap takes.
    private func showTop(of collectionView: UICollectionView) {
        let top = -collectionView.adjustedContentInset.top
        collectionView.layoutIfNeeded()
        let range = collectionView.contentSize.height - collectionView.bounds.height
            + collectionView.adjustedContentInset.bottom - top
        let lead = UIAccessibility.isReduceMotionEnabled ? 0 : min(max(0, range), collectionView.bounds.height * Self.topLead)
        collectionView.contentOffset.y = top + lead
        topJumpCount += 1
        #if DEBUG
        ListApplyProbe.shared.onTopJump?("workspaces", lead > 0)
        #endif
        guard lead > 0 else { return }
        collectionView.layoutIfNeeded()
        animatedTopJumpCount += 1
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: top), animated: true)
    }

    /// A picture of the list as drawn now, over it in its superview (nil: Reduce Motion, or no
    /// picture). Nothing under it is hidden: the rows the list shows next are drawn beneath it.
    private func coverForTop() -> UIView? {
        guard !UIAccessibility.isReduceMotionEnabled, let collectionView, let host = collectionView.superview,
              let cover = collectionView.snapshotView(afterScreenUpdates: false) else { return nil }
        cover.frame = collectionView.frame
        cover.isUserInteractionEnabled = false
        host.insertSubview(cover, aboveSubview: collectionView)
        topCovers += 1
        #if DEBUG
        ListApplyProbe.shared.onCrossfade?("workspaces", Self.structureDuration)
        #endif
        return cover
    }

    private func fadeTopCover(_ cover: UIView) {
        UIView.animate(withDuration: Self.structureDuration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            cover.alpha = 0
        } completion: { _ in
            cover.removeFromSuperview()
        }
    }

    /// Taps on the status bar whose page change faded the rows that were on screen (tests).
    private(set) var topCovers = 0

    /// Screens below the top the list scrolls up from after a tap on the status bar (`showTop`).
    static let topLead: CGFloat = 2
    /// Taps on the status bar that brought the first page back, and the ones that scrolled to
    /// its top (tests).
    private(set) var topJumpCount = 0
    private(set) var animatedTopJumpCount = 0

    /// After an apply that changed the pages: how far the rows on screen moved (the least of
    /// the rows of `before` still listed: one of them may have changed place itself). The rows
    /// that came and went are off screen, so it is 0 unless the list failed to keep its place.
    private func notePageApply(_ before: ReadingAnchor?) {
        pageApplyCount += 1
        defer { noteReorderCounts() }
        guard let collectionView, let dataSource else { return }
        guard let before else { return }
        collectionView.layoutIfNeeded()
        let offset = collectionView.contentOffset.y
        var least: CGFloat?
        var row = ""
        // The rows that were on screen. (`readingAnchor` reads the cells, and a list that moved
        // more than a screen since its last pass, under a finger on the scroll indicator, still
        // has the cells of rows now below the screen.)
        let seen = before.ids.filter { $0.delta < collectionView.bounds.height }
        guard !seen.isEmpty else { return }
        for (id, delta) in seen {
            guard let indexPath = dataSource.indexPath(for: id),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            let moved = (frame.minY - offset) - delta
            if least.map({ abs(moved) < abs($0) }) ?? true { (least, row) = (moved, id) }
        }
        guard let least else {
            // None of the rows on screen is in the new pages: the list shows other rows now.
            pageLostCount += 1
            restoreLog.error("a page change left none of the \(seen.count, privacy: .public) rows on screen listed")
            #if DEBUG
            ListApplyProbe.shared.onPageShift?("workspaces", .infinity, "lost|rows\(seen.count)|\(pageNote(collectionView))")
            #endif
            return
        }
        guard abs(least) > 0.5 else { return }
        pageShiftCount += 1
        pageShiftMax = max(pageShiftMax, abs(least))
        let points = Double(least)
        restoreLog.error("a page change moved the rows on screen \(points, privacy: .public) pt")
        #if DEBUG
        ListApplyProbe.shared.onPageShift?("workspaces", least, "moved|\(row)|\(pageNote(collectionView))")
        #endif
    }

    /// The list's state for a page shift's line: the window, the offset and the content's length
    /// (points), and UIKit's flags (tracking, dragging, decelerating).
    private func pageNote(_ view: UICollectionView) -> String {
        let pages = pageWindow.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "all"
        return "pages\(pages)|y\(Int(view.contentOffset.y))|h\(Int(view.contentSize.height))|t\(view.isTracking ? 1 : 0)d\(view.isDragging ? 1 : 0)c\(view.isDecelerating ? 1 : 0)"
    }

    /// Applies that changed the pages; the ones after which the rows on screen had moved, the
    /// furthest they moved, and the ones that left none of them listed (tests, the rig).
    private(set) var pageApplyCount = 0
    private(set) var pageShiftCount = 0
    private(set) var pageShiftMax: CGFloat = 0
    private(set) var pageLostCount = 0

    /// Shows `sections`: the moved items alone (`moved`, a patched model's, or a few found by
    /// `moves`), or a new snapshot; the row being read stays in place when nothing animates.
    /// `resting`: the held order applied as the scroll ends (UIKit's end callbacks still read as
    /// scrolling then), not a reorder under a moving list.
    /// Returns whether the rows of `redraw` on screen were redrawn in the apply's own layout pass
    /// (a live apply in screen space); otherwise the caller redraws them (`reconfigureShown`).
    @discardableResult
    private func applyOrder(_ sections: [ListSectionIDs], plan: ListApplyPlan, moved: Set<String>?, animated: Bool,
                            resting: Bool = false, live: Bool = false, redraw: [String] = []) -> Bool {
        guard let dataSource else { return false }
        var redrawn = false
        // The first list shows at once: it takes over from what the page drew over an empty list
        // (its placeholder rows, its empty state), which goes in the same frame. Faded in, its rows
        // were near-transparent for their first frames, and the band read empty (T42). Live: every
        // later structure change animates and keeps the rows on screen in place in the same pass.
        let firstList = dataSource.snapshot().numberOfSections == 0
        let animated = animated && !firstList
        if live, animated, let collectionView {
            // A live apply reads the row being read, and where each row on screen sits, from the
            // layout: a pass still pending (the finger moved the list, a row on screen was sized)
            // runs first, so the cells, the layout and the anchor agree. The next frame ran it anyway.
            Self.timed("ws.ls.prelayout") { UIView.performWithoutAnimation { collectionView.layoutIfNeeded() } }
        }
        // (Sent to a place, `showNow`: the offset is the place, and no row on screen stays.)
        let anchor = (animated && !live) || jumpingToPages ? nil : readingAnchor()
        if plan.orderChanged || firstList {
            // The rows that changed place: the row kept in place is never one of them (a row that
            // went to the top would take the list there with it).
            var travelled: Set<String> = []
            var snapshot: NSDiffableDataSourceSnapshot<String, String>
            if let moved, !moved.isEmpty, !plan.membershipChanged {
                // The snapshot below moves every row of `moved`, but the rows that travelled are only
                // the ones that changed order. A patch's `moved` also holds each changed row whose
                // index shifted because another row moved past it (a busy Mac: every working agent's
                // spinner title changes a few times a second, so every row on screen can be in it).
                // Skipping those left `restore` no row to keep, and the rows on screen jumped one
                // row's height (61 pt on the stress rig, 2026-12-04).
                travelled = Self.movedItems(from: shownSections, to: sections)
                snapshot = dataSource.snapshot()
                var places: [(section: Int, index: Int, id: String)] = []
                for (s, section) in sections.enumerated() {
                    for (index, id) in section.items.enumerated() where moved.contains(id) { places.append((s, index, id)) }
                }
                // Last first: each moved item goes before the item that follows it in the new
                // order, which is already in its final place.
                for place in places.sorted(by: { ($0.section, $0.index) > ($1.section, $1.index) }) {
                    let items = sections[place.section].items
                    if place.index + 1 < items.count {
                        snapshot.moveItem(place.id, beforeItem: items[place.index + 1])
                    } else if let last = snapshot.itemIdentifiers(inSection: sections[place.section].id).last, last != place.id {
                        snapshot.moveItem(place.id, afterItem: last)
                    }
                }
                movedApplyCount += 1
            } else if !plan.membershipChanged, !shownSections.isEmpty, let moves = Self.moves(from: shownSections, to: sections) {
                // A live reorder (a row went to the top): moved items only, in place.
                travelled = Set(moves.map(\.id))
                snapshot = dataSource.snapshot()
                for move in moves {
                    if let before = move.before {
                        snapshot.moveItem(move.id, beforeItem: before)
                    } else {
                        snapshot.deleteItems([move.id])
                        snapshot.appendItems([move.id], toSection: move.section)
                    }
                }
                movedApplyCount += 1
            } else {
                if anchor != nil { travelled = Self.timed("ws.travel") { Self.movedItems(from: shownSections, to: sections) } }
                snapshot = Self.timed("ws.snap") {
                    var snapshot = NSDiffableDataSourceSnapshot<String, String>()
                    for section in sections {
                        snapshot.appendSections([section.id])
                        snapshot.appendItems(section.items, toSection: section.id)
                    }
                    return snapshot
                }
            }
            if live, !firstList, !pagesChanging {
                if animated {
                    liveAnimatedCount += 1
                } else if UIAccessibility.isReduceMotionEnabled {
                    reduceMotionStructureCount += 1
                } else {
                    unanimatedStructureCount += 1
                }
            }
            length.sections = snapshot.numberOfSections
            let liveApply = live && animated
            #if DEBUG
            ListApplyProbe.shared.applyPath("workspaces", liveApply ? "live" : String(
                format: "plain(animated %d live %d first %d pages %d window %d)", animated ? 1 : 0, live ? 1 : 0,
                firstList ? 1 : 0, pagesChanging ? 1 : 0, collectionView?.window != nil ? 1 : 0))
            #endif
            if liveApply {
                redrawn = applyLive(snapshot, anchor: anchor, travelled: travelled, redraw: redraw)
            } else {
                #if DEBUG
                let started = CACurrentMediaTime()
                defer { fillMs.apply += (CACurrentMediaTime() - started) * 1000 }
                #endif
                dataSource.apply(snapshot, animatingDifferences: animated)
            }
            applyCount += 1
            #if DEBUG
            if !shownSections.isEmpty {
                ListApplyProbe.shared.structureIsPageMove = pagesChanging
                ListApplyProbe.shared.onStructure?("workspaces", animated, plan.membershipChanged)
                ListApplyProbe.shared.structureIsPageMove = false
            }
            #endif
            if !resting, isScrolling(now: CACurrentMediaTime()), !plan.membershipChanged { movedWhileScrollingCount += 1 }
            // After the counts, as before the switch: the restore's own offset change is not a scroll.
            if !liveApply, let anchor { restore(anchor, excluding: travelled) }
            if !liveApply { settleShownCells() }
        }
        shownSections = sections
        #if DEBUG
        ListApplyProbe.shared.orderChanged("workspaces")
        #endif
        noteReorderCounts()
        return redrawn
    }

    /// A live structure change, animated, with the rows on screen kept where they are (the first
    /// row of `anchor` still listed and not in `travelled`), by `liveCompensation`.
    /// Returns whether it redrew the rows of `redraw` on screen itself (`applyInScreenSpace`).
    private func applyLive(_ snapshot: NSDiffableDataSourceSnapshot<String, String>, anchor: ReadingAnchor?, travelled: Set<String>,
                           redraw: [String]) -> Bool {
        guard let dataSource else { return false }
        switch liveCompensation {
        case .screenSpace:
            applyInScreenSpace(snapshot, anchor: anchor, travelled: travelled, redraw: redraw)
            return true
        case .animationBlock:
            UIView.animate(withDuration: Self.structureDuration, delay: 0, options: [.allowUserInteraction, .curveEaseInOut]) {
                dataSource.apply(snapshot, animatingDifferences: true)
                if let anchor { self.restore(anchor, excluding: travelled) }
            }
        case .afterApply:
            dataSource.apply(snapshot, animatingDifferences: true)
            if let anchor { restore(anchor, excluding: travelled) }
        case .layoutTarget:
            if let anchor, let layout, let collectionView {
                layout.anchorTarget = { [weak layout, weak collectionView] in
                    guard let layout, let collectionView,
                          let kept = anchor.ids.first(where: { !travelled.contains($0.id) && dataSource.indexPath(for: $0.id) != nil }),
                          let indexPath = dataSource.indexPath(for: kept.id),
                          let frame = layout.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
                    let minY = -collectionView.adjustedContentInset.top
                    let maxY = max(minY, layout.collectionViewContentSize.height - collectionView.bounds.height
                        + collectionView.adjustedContentInset.bottom)
                    return min(max(frame.minY - kept.delta, minY), maxY)
                }
            }
            dataSource.apply(snapshot, animatingDifferences: true)
            layout?.anchorTarget = nil
        }
        return false
    }

    /// `LiveCompensation.screenSpace`: the snapshot, and the offset that keeps the row being read in
    /// place, apply at once with no animation of their own; then only what moved on screen animates,
    /// in screen space. A row that kept its place on screen gets no animation, so nothing can draw it
    /// away from that place, and the list's bounds never animate: a finger landing mid-animation, or
    /// a second change mid-animation, has no bounds animation to drop or to stack out of step.
    /// - A row on screen before and after slides from its old place on screen to its new one, on a
    ///   key of its own: a later change adds its slide to it, from where the row is drawn then.
    /// - A row that comes on screen past an edge (rows on screen went, or came above it) slides in
    ///   with the rows beside it; a new row, or one that moved here from off screen, fades in. One
    ///   the finger brought on (the rows beside it kept their places) just shows.
    /// - A row that leaves the screen is drawn out by a copy of it: a removed row, or one that moved
    ///   off screen, fades where it was; one pushed past an edge slides there with the rows beside it.
    /// Places are the layout's (`layoutAttributesForItem`), before and after, as the anchor's are: a
    /// cell's own frame can lag the layout by a pass (a row sized in the apply's layout pass moves
    /// its cell in the next one), and a slide from that frame drew the row being read up to 61 pt
    /// off its place under a finger (the stress rig, 2026-12-04).
    /// - The rows of `redraw` on screen take their new values right after the snapshot, before the
    ///   one layout pass and restore: a structure change and the values that came with it are laid
    ///   out once, not once for the snapshot and again for the redraw (two passes over every row on
    ///   screen, a quarter of the busiest bench's main thread on an iPhone, 2026-12-16). A row whose
    ///   height changed opens or closes to its new height as it slides (`resize`).
    private func applyInScreenSpace(_ snapshot: NSDiffableDataSourceSnapshot<String, String>, anchor: ReadingAnchor?,
                                    travelled: Set<String>, redraw: [String] = []) {
        guard let dataSource, let collectionView else { return }
        sweepLeavingCopies()
        let carry = beginCopyCarry()
        inLiveApply = true
        defer { inLiveApply = false }
        let old = dataSource.snapshot()
        let offsetBefore = collectionView.contentOffset.y
        // The rows on screen, top first, and where each is laid out on screen.
        var shown: [(id: String, cell: UICollectionViewCell)] = []
        var before: [String: CGFloat] = [:]
        var heightBefore: [String: CGFloat] = [:]
        var placed: [ShownRow] = []
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let id = dataSource.itemIdentifier(for: indexPath), let cell = collectionView.cellForItem(at: indexPath),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            shown.append((id, cell))
            before[id] = frame.minY - offsetBefore
            heightBefore[id] = frame.height
            placed.append(ShownRow(id: id, top: frame.minY - offsetBefore, height: frame.height))
        }
        // A row that leaves the screen is drawn out by a copy of it, and a copy is a round trip to
        // the render server: the largest part of a live apply when every row that might leave was
        // copied before the apply (two or three rows for each new workspace at the top of the
        // list, every row on screen when the row being read went; 2026-12-05). So the copies are
        // made after the apply, of exactly the rows that left: until this turn's changes commit,
        // the render server still holds each cell as it was drawn, also one the list has since
        // hidden or given to another row. Before the apply only where each row is drawn is read.
        // `devswitch.workspaces.liveCopies` = `before` keeps the earlier way (the rows that may
        // leave, copied before the apply).
        let copiesAfter = Self.copiesAfterApply
        var copies: [String: UIView] = [:]
        var drawn: [String: CGRect] = [:]
        if copiesAfter {
            for (id, cell) in shown { drawn[id] = cell.layer.presentation()?.frame ?? cell.frame }
            // A row the snapshot removes is copied now: the apply takes its cell out of the list,
            // and a cell out of the window has nothing to copy, so after the apply every removed
            // row on screen went with no fade (57 in burst-40, all `notCopied`, 2026-12-17).
            // Removals are known exactly here and are few; a row that only moves off screen is
            // known after the apply and keeps its cell, so it is copied then.
            Self.timed("ws.ls.copies") {
                for (id, cell) in shown where snapshot.indexOfItem(id) == nil {
                    guard let frame = drawn[id],
                          let copy = cell.resizableSnapshotView(from: CGRect(origin: .zero, size: frame.size),
                                                                afterScreenUpdates: false, withCapInsets: .zero) else { continue }
                    copy.frame = frame
                    copy.isUserInteractionEnabled = false
                    copies[id] = copy
                }
            }
        } else if anchor == nil || Self.screenChanges(shown.map(\.id), in: snapshot) {
            // The rows on screen that may leave it, when one may: the rows on screen are no longer
            // one run in the same order, or nothing keeps them in place (the top of the list).
            Self.timed("ws.ls.copies") {
                let kept = anchor?.ids.first(where: { !travelled.contains($0.id) && snapshot.indexOfItem($0.id) != nil })?.id
                let range = collectionView.contentSize.height + collectionView.adjustedContentInset.top
                    + collectionView.adjustedContentInset.bottom - collectionView.bounds.height
                let leaving = Self.mayLeave(placed, screen: collectionView.bounds.height, old: old.itemIdentifiers,
                                            new: snapshot.itemIdentifiers, kept: kept, travelled: travelled,
                                            nearEnd: offsetBefore + collectionView.adjustedContentInset.top
                                                > range - collectionView.bounds.height)
                for (id, cell) in shown where leaving.contains(id) {
                    guard let copy = cell.snapshotView(afterScreenUpdates: false) else { continue }
                    copy.frame = cell.layer.presentation()?.frame ?? cell.frame
                    copy.isUserInteractionEnabled = false
                    copies[id] = copy
                }
            }
        }
        UIView.performWithoutAnimation {
            Self.timed("ws.ls.apply") { dataSource.apply(snapshot, animatingDifferences: false) }
            redrawShown(redraw)
            _ = presizeChanged(redraw)
            if let anchor { Self.timed("ws.ls.restore") { restore(anchor, excluding: travelled) } }
            Self.timed("ws.ls.layout") { collectionView.layoutIfNeeded() }
        }
        Self.timed("ws.ls.settle") { settleShownCells() }
        let offsetAfter = collectionView.contentOffset.y
        #if DEBUG
        // The row kept in place and the offset's move, for the bench's note of a viewport shift.
        if let anchor {
            let kept = anchor.ids.first(where: { !travelled.contains($0.id) && snapshot.indexOfItem($0.id) != nil })
            ListApplyProbe.shared.applyPath("workspaces", String(
                format: "kept %@ (%ld of %ld) at %.1f offset %.1f>%.1f of %.1f travelled %ld",
                kept?.id ?? "none", (kept.flatMap { k in anchor.ids.firstIndex(where: { $0.id == k.id }) } ?? -1) + 1, anchor.ids.count,
                Double(kept?.delta ?? .nan), Double(offsetBefore), Double(offsetAfter),
                Double(collectionView.contentSize.height), travelled.count))
        } else {
            ListApplyProbe.shared.applyPath("workspaces", "no anchor")
        }
        #endif
        // The rows on screen now, top first, and how far each was from its new place on screen.
        var after: [(id: String, cell: UICollectionViewCell, delta: CGFloat?)] = []
        var grew: [String: CGFloat] = [:]
        // On screen now: laid out inside the list's bounds, its cell shown. UIKit can still list a
        // row the apply moved off screen among its visible items, with its cell, and hide that
        // cell a pass later: a slide on it was cut off mid-way and the row was gone from one frame
        // to the next. Such a row leaves by a copy, as any other row that leaves the screen.
        let screen = collectionView.bounds
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard let id = dataSource.itemIdentifier(for: indexPath), let cell = collectionView.cellForItem(at: indexPath),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            guard !cell.isHidden, frame.intersects(screen) else {
                // Pushed past an edge with its cell kept: the copy draws it out, and the cell
                // slides to its place with it, under it. A list that moves can bring that place
                // back on screen before the slide ends (a fling toward the edge the row left by),
                // and the cell then showed at its place at once, a row's height or two from where
                // its copy still slid (7 snaps of 61 to 123 pt under flings, 2026-12-17).
                if !cell.isHidden, !travelled.contains(id), let was = before[id] {
                    let delta = was - (frame.minY - offsetAfter)
                    if abs(delta) > 0.5, abs(delta) <= screen.height { slide(cell.layer, from: delta, why: "left") }
                }
                continue
            }
            after.append((id, cell, before[id].map { $0 - (frame.minY - offsetAfter) }))
            if let was = heightBefore[id], abs(was - frame.height) > 0.5 { grew[id] = was - frame.height }
        }
        endCopyCarry(carry, rows: after.compactMap { row in row.delta.flatMap { delta in before[row.id].map { (was: $0, delta: delta) } } })
        for (index, row) in after.enumerated() {
            if row.delta == nil, takeOverFromCopy(row.id, cell: row.cell, top: row.cell.frame.minY) { continue }
            if let delta = row.delta {
                // The layer's centre moves by the change of top and half the change of height
                // (`animateGeometry`).
                let change = grew[row.id] ?? 0
                if change != 0 {
                    resize(row.cell, from: change)
                    geometrySlides += 1
                }
                let centre = delta + change / 2
                if abs(centre) > 0.5 { slide(row.cell.layer, from: centre, why: change != 0 ? "grew" : "moved") }
                continue
            }
            if old.indexOfItem(row.id) == nil || travelled.contains(row.id) {
                fadeIn(row.cell.layer)
                continue
            }
            // Past an edge: it moves with the nearest row that was on screen (above it, else below);
            // when that row kept its place, the finger brought this one on, and it just shows.
            let beside = after[..<index].last(where: { $0.delta != nil })?.delta ?? after[(index + 1)...].first(where: { $0.delta != nil })?.delta
            if let beside, abs(beside) > 0.5 { slide(row.cell.layer, from: beside, why: "beside") }
        }
        let still = Set(after.map(\.id))
        if copiesAfter {
            Self.timed("ws.ls.copies") {
                for (id, cell) in shown where !still.contains(id) && copies[id] == nil {
                    guard let frame = drawn[id],
                          let copy = cell.resizableSnapshotView(from: CGRect(origin: .zero, size: frame.size),
                                                                afterScreenUpdates: false, withCapInsets: .zero) else {
                        liveLeavingRowsNotCopied += 1
                        #if DEBUG
                        ListApplyProbe.shared.applyPath("workspaces", "notCopied \(id) drawn \(drawn[id] != nil ? 1 : 0)")
                        #endif
                        continue
                    }
                    copy.frame = frame
                    copy.isUserInteractionEnabled = false
                    copies[id] = copy
                }
            }
        }
        for (id, copy) in copies where !still.contains(id) {
            // Where it was on screen: the same place in the content, moved with the offset.
            copy.frame.origin.y += offsetAfter - offsetBefore
            copy.layer.name = Self.leavingCopyName + id
            collectionView.insertSubview(copy, at: 0)
            let gone = snapshot.indexOfItem(id) == nil || travelled.contains(id)
            var target = copy.frame
            if !gone, let indexPath = dataSource.indexPath(for: id),
               let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame {
                let limit = collectionView.bounds.height
                target.origin.y += min(max(frame.minY - copy.frame.minY, -limit), limit)
            }
            liveLeavingRows += 1
            #if DEBUG
            ListApplyProbe.shared.onLeaving?("workspaces", id)
            #endif
            leavingCopies.append((copy, CACurrentMediaTime() + Self.structureDuration, id, gone))
            // A backstop for the completion below (a copy left in the list would show a row as it
            // was): a run-loop timer in the common modes, not the main dispatch queue, as `watchForRest`.
            let sweep = Timer(timeInterval: Self.structureDuration + 0.05, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.sweepLeavingCopies() }
            }
            RunLoop.main.add(sweep, forMode: .common)
            UIView.animate(withDuration: Self.structureDuration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                copy.frame = target
                if gone { copy.alpha = 0 }
            } completion: { [weak self] _ in
                self?.removeLeavingCopy(copy)
            }
        }
        lastLiveApply = CACurrentMediaTime()
        watchForStrayCells()
    }

    // MARK: Cells left off screen

    /// When the last live apply ran (its slides end `structureDuration` later).
    private var lastLiveApply: CFTimeInterval = -.infinity
    private var strayTimer: Timer?
    /// Since when the give-back has waited for slides to end, and the longest it waits.
    private var strayWaitSince: CFTimeInterval?
    private static let strayWaitLimit: CFTimeInterval = 1
    /// Times the list gave back cells a live apply left off screen, and how many (tests, the bench).
    private(set) var strayCulls = 0
    private(set) var strayCellsCulled = 0

    /// A live apply that moves a row off the screen leaves its cell with UIKit: the collection
    /// view hides the cell but keeps it for that row, and gives it back only when the list next
    /// scrolls. A list at rest never does, so each new workspace at the top left one more cell
    /// alive, redrawn with every change of its row: 50 more views and 23 MB in a minute of the
    /// stress bench at rest, with no end (2026-12-05). Once the slides have ended, a list at
    /// rest gives those cells back.
    private func watchForStrayCells() {
        guard strayTimer == nil, Self.cullMode != "off" else { return }
        // A run-loop timer in the common modes, as `watchForRest`.
        let timer = Timer(timeInterval: Self.structureDuration + 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.strayTimer = nil
                self.cullStrayCells()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        strayTimer = timer
    }

    private func cullStrayCells(now: CFTimeInterval = CACurrentMediaTime()) {
        guard let collectionView, collectionView.window != nil else { return }
        // A later apply's slides still run: after them. Applies that keep coming closer than a
        // slide is long (a busy Mac: more than three changes a second) would put it off for as
        // long as they last, so the wait has an end; the cells given back are hidden ones, and
        // the slides are layer animations a layout pass leaves alone.
        if now - lastLiveApply < Self.structureDuration, now - (strayWaitSince ?? now) < Self.strayWaitLimit {
            if strayWaitSince == nil { strayWaitSince = now }
            watchForStrayCells()
            return
        }
        strayWaitSince = nil
        // A list that moves gives its cells back as it goes; nothing is taken from under a finger.
        guard !fingerMoves(collectionView), now - lastScrolled > Self.movingWindow, !applyingRows else { return }
        let bounds = collectionView.bounds
        // A cell that still draws a row (the list answers for its row) and is hidden or outside
        // the list's bounds; a cell kept for reuse draws no row.
        func strays() -> Int {
            var count = 0
            for case let cell as WorkspacesListCell in collectionView.subviews
            where (cell.isHidden || !cell.frame.intersects(bounds)) && collectionView.indexPath(for: cell) != nil {
                count += 1
            }
            return count
        }
        let before = strays()
        guard before > 0 else { return }
        // An invalidation that names nothing: no size or count is read again, and the next
        // layout pass reads which cells the list shows. (A one-point step of the offset and
        // back, in one turn, gave none of them back on the bench.)
        applyingRows = true
        UIView.performWithoutAnimation {
            collectionView.collectionViewLayout.invalidateLayout(with: UICollectionViewLayoutInvalidationContext())
            collectionView.layoutIfNeeded()
        }
        applyingRows = false
        let culled = before - strays()
        strayCulls += 1
        strayCellsCulled += max(0, culled)
        #if DEBUG
        ListApplyProbe.shared.count(culled > 0 ? "ws.strayCull" : "ws.strayCullNone")
        #endif
    }

    /// `devswitch.workspaces.liveCull`: whether a list at rest gives back the cells a live apply
    /// left off screen (`on`, the default) or keeps them until the next scroll (`off`).
    private static var cullMode: String {
        UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + "workspaces.liveCull") ?? "on"
    }

    /// `body`, timed for the stress watch in DEBUG builds (`ListApplyProbe.phase`).
    private static func timed<T>(_ name: String, _ body: () -> T) -> T {
        #if DEBUG
        ListApplyProbe.shared.phase(name, body)
        #else
        body()
        #endif
    }

    /// Keeps each leaving row's copy where it is on screen when the list's offset moves by `delta`
    /// to keep the row being read in place (`restore`). A copy sits in the list's content, as the
    /// cells do, but no layout pass moves it: the cells move with the offset, and a copy left
    /// where it was jumped on screen by what came or went above the screen. On the busiest bench
    /// a removed row's copy jumped a header's height up, over the row above it and over the
    /// header's own copy, and left the place it had been fading in empty (2026-12-17).
    private func moveLeavingCopies(by delta: CGFloat) {
        guard abs(delta) > 0.01, !leavingCopies.isEmpty else { return }
        // The model place only: a copy's slide is additive, so it goes on from where it is drawn.
        UIView.performWithoutAnimation {
            for copy in leavingCopies { copy.view.center.y += delta }
        }
        copyOffsetCarried += delta
        leavingCopiesMoved += leavingCopies.count
    }

    /// The copies in the list before a change, and where each sat on screen (`beginCopyCarry`).
    private struct CopyCarry {
        var offset: CGFloat
        var carried: CGFloat
        var tops: [(view: UIView, top: CGFloat)]
    }

    private func beginCopyCarry() -> CopyCarry? {
        guard let collectionView, !leavingCopies.isEmpty else { return nil }
        let offset = collectionView.contentOffset.y
        return CopyCarry(offset: offset, carried: copyOffsetCarried, tops: leavingCopies.map { (view: $0.view, top: $0.view.frame.minY - offset) })
    }

    /// A copy still drawing its row out goes with the rows beside it through a later change: it
    /// moves as the row just above it on screen moved (`rows`: where each row on screen before
    /// and after was, and how far above its new place, as a row's slide), with the same slide. A
    /// copy left where it was while the rows around it slid a line (a row above it grew, or lost
    /// its status line) lay 9 pt over the row above it, or left 9 pt of nothing under that row
    /// (the bench's overlaps and gaps, 2026-12-17). The offset's own move since `carry` that
    /// `restore` did not already give the copies goes to them here too.
    private func endCopyCarry(_ carry: CopyCarry?, rows: [(was: CGFloat, delta: CGFloat)]) {
        guard let carry, let collectionView else { return }
        let rest = (collectionView.contentOffset.y - carry.offset) - (copyOffsetCarried - carry.carried)
        let rows = rows.sorted { $0.was < $1.was }
        for (view, top) in carry.tops where view.superview != nil {
            let delta = (rows.last(where: { $0.was <= top + 0.5 }) ?? rows.first)?.delta ?? 0
            if abs(rest - delta) > 0.01 { UIView.performWithoutAnimation { view.center.y += rest - delta } }
            if abs(delta) > 0.5 { slide(view.layer, from: delta, why: "copy", counted: false) }
        }
    }

    /// The row `id` is on screen again while a copy still slides it out (pushed past an edge, then
    /// brought back by the list's own motion or by a later change): its cell goes on from where
    /// the copy is drawn, for the time the copy had left, and the copy goes. With both drawn, the
    /// row showed twice, its cell at rest a row or two from where its copy still slid.
    private func takeOverFromCopy(_ id: String, cell: UICollectionViewCell, top: CGFloat) -> Bool {
        guard let index = leavingCopies.firstIndex(where: { $0.id == id && !$0.gone }) else { return false }
        let copy = leavingCopies[index]
        let left = copy.ends - CACurrentMediaTime()
        let delta = (copy.view.layer.presentation() ?? copy.view.layer).frame.minY - top
        removeLeavingCopy(copy.view)
        copyTakeovers += 1
        if left > 0.02, abs(delta) > 0.5 { slide(cell.layer, from: delta, why: "back", duration: left) }
        return true
    }

    /// Rows off screen whose value changed take the height their new value has, when the list
    /// knows it (`WorkspacesHeightCache`), as part of the change. Left at the old height, the row
    /// was sized as it next came on screen: scrolling up, every row on screen moved by the
    /// difference in that frame (9 pt, a status line, three frames in a fling on the bench,
    /// 2026-12-17). Returns whether any height changed.
    private func presizeChanged(_ ids: [String]) -> Bool {
        guard let layout, let collectionView, let dataSource, !ids.isEmpty else { return false }
        let size = heights.textSize
        var batch: [(attributes: UICollectionViewLayoutAttributes, height: CGFloat)] = []
        for id in ids {
            guard let item = items[id], let indexPath = dataSource.indexPath(for: id),
                  collectionView.cellForItem(at: indexPath) == nil,
                  let attributes = layout.layoutAttributesForItem(at: indexPath),
                  let height = heights.known(WorkspacesHeightCache.Key(id: id, item: item), width: attributes.size.width, size: size),
                  abs(attributes.size.height - height) > 0.5 else { continue }
            batch.append((attributes, height))
        }
        guard !batch.isEmpty else { return false }
        let taken = layout.presize(batch)
        presizedChangedCount += taken
        return taken > 0
    }

    /// Takes a leaving row's copy out of the list once its animation ended.
    private func removeLeavingCopy(_ copy: UIView) {
        copy.removeFromSuperview()
        leavingCopies.removeAll { $0.view === copy }
    }

    /// Takes out the copies whose animation should have ended by now, when its completion has not
    /// come (a timer just after each animation's end, the next apply, a scroll).
    private func sweepLeavingCopies(now: CFTimeInterval = CACurrentMediaTime()) {
        guard !leavingCopies.isEmpty else { return }
        for copy in leavingCopies where copy.ends <= now { copy.view.removeFromSuperview() }
        leavingCopies.removeAll { $0.ends <= now }
    }

    /// Puts each cell the list draws at the frame the layout gives its row. After the unanimated
    /// apply and the offset that keeps the row being read in place, UIKit can leave a cell where its
    /// row was in the content before the apply (the kit's coasting case: the cell of a row that had
    /// just gone off the top, 104 pt below its row's place, the height of the two rows that went
    /// above it, back on screen over another row), and its later passes do not move a cell whose row
    /// is laid out off screen. Every cell the list shows (its visible cells, and any other cell not
    /// hidden), after the apply and after each layout pass while the live structure is on. Counted
    /// (tests): `settledCells`, `settledInLayout`.
    private func settleShownCells(inLayout: Bool = false) {
        guard let collectionView else { return }
        var cells = collectionView.visibleCells
        for case let cell as UICollectionViewCell in collectionView.subviews where !cell.isHidden && !cells.contains(cell) {
            cells.append(cell)
        }
        UIView.performWithoutAnimation {
            for cell in cells {
                guard let indexPath = collectionView.indexPath(for: cell),
                      let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
                      abs(cell.frame.minY - frame.minY) > 0.25 || abs(cell.frame.height - frame.height) > 0.25 else { continue }
                settledCells += 1
                if inLayout { settledInLayout += 1 }
                if firstSettledCell.isEmpty {
                    firstSettledCell = String(format: "%@ item=%ld cell=%.1f+%.1f laid=%.1f+%.1f offset=%.1f",
                                              inLayout ? "layout" : "apply", indexPath.item, Double(cell.frame.minY),
                                              Double(cell.frame.height), Double(frame.minY), Double(frame.height),
                                              Double(collectionView.contentOffset.y))
                }
                cell.frame = frame
            }
        }
    }

    /// Draws `layer` `delta` pt below its place on screen, and slides it there. `why` ends the
    /// animation's key (`live.slide.N.why`), so the reader watch says which rule slid a row.
    private func slide(_ layer: CALayer, from delta: CGFloat, why: String, duration: CFTimeInterval? = nil, counted: Bool = true) {
        let move = CABasicAnimation(keyPath: "position.y")
        move.isAdditive = true
        move.fromValue = delta
        move.toValue = 0
        move.duration = duration ?? Self.structureDuration
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        liveAnimationSerial += 1
        layer.add(move, forKey: WorkspacesListCell.liveAnimationPrefix + "slide.\(liveAnimationSerial).\(why)")
        if counted { liveSlidRows += 1 }
    }

    /// Fades `layer` in where it is, behind the rows that slide away from that place: a new row
    /// at the top drew half faded over the row sliding down from there, two rows' text one over
    /// the other for the length of the slide (a screenshot of the stress bench, 2026-12-05). The
    /// rows that slide have their own background, so they cover it until they have moved off.
    private func fadeIn(_ layer: CALayer) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.structureDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        liveAnimationSerial += 1
        layer.add(fade, forKey: WorkspacesListCell.liveAnimationPrefix + "fade.\(liveAnimationSerial)")
        // For the length of the fade only: the animation ends and the layer is back in its own order.
        let behind = CABasicAnimation(keyPath: "zPosition")
        behind.fromValue = -1
        behind.toValue = -1
        behind.duration = Self.structureDuration
        layer.add(behind, forKey: WorkspacesListCell.liveAnimationPrefix + "behind.\(liveAnimationSerial)")
        liveFadedInRows += 1
    }

    /// Whether the rows on screen (`shown`, top first) are no longer one run, in the same order, in
    /// `snapshot`: one of them went, or a row came between two of them.
    static func screenChanges(_ shown: [String], in snapshot: NSDiffableDataSourceSnapshot<String, String>) -> Bool {
        var last: Int?
        for id in shown {
            guard let index = snapshot.indexOfItem(id) else { return true }
            if let last, index != last + 1 { return true }
            last = index
        }
        return false
    }

    /// A row on screen before a live apply: its top on screen (from the list's bounds) and height.
    struct ShownRow: Equatable {
        var id: String
        var top: CGFloat
        var height: CGFloat
    }

    /// The rows on screen (`shown`, top first) that a live apply from `old` to `new` may take off
    /// the screen (`screen` points tall): each row that goes or travels, and each row that rows
    /// coming or going between it and the row kept in place (`kept`; nil: the top of the list,
    /// which stays) may push past an edge. A row that comes counts as `rowBound` tall (half again
    /// the tallest row on screen); a row that goes, its own height when on screen. `nearEnd`: the
    /// list shows its end, where the offset that keeps `kept` in place can be clamped, so any row
    /// may move: all of them (at the top nothing clamps).
    static func mayLeave(_ shown: [ShownRow], screen: CGFloat, old: [String], new: [String], kept: String?,
                         travelled: Set<String>, nearEnd: Bool) -> Set<String> {
        let all = Set(shown.map(\.id))
        // At the top (no kept row) the offset stays at its least: no clamp moves anything.
        guard !(nearEnd && kept != nil), let tallest = shown.map(\.height).max(), tallest > 0 else { return all }
        let rowBound = tallest * 1.5
        var oldIndex: [String: Int] = [:]
        for (index, id) in old.enumerated() where oldIndex[id] == nil { oldIndex[id] = index }
        var newIndex: [String: Int] = [:]
        for (index, id) in new.enumerated() where newIndex[id] == nil { newIndex[id] = index }
        func stays(_ id: String) -> Bool { oldIndex[id] != nil && newIndex[id] != nil && !travelled.contains(id) }
        if let kept, !stays(kept) { return all }
        let heights = Dictionary(shown.map { ($0.id, $0.height) }, uniquingKeysWith: { first, _ in first })
        let keptOld = kept.flatMap { oldIndex[$0] } ?? -1
        let keptNew = kept.flatMap { newIndex[$0] } ?? -1
        var leaving: Set<String> = []
        for row in shown {
            guard stays(row.id), let was = oldIndex[row.id], let now = newIndex[row.id] else {
                leaving.insert(row.id)
                continue
            }
            if row.id == kept { continue }
            // Between the kept row and this one: the rows that came push it away from the kept row,
            // the rows that went pull it toward it.
            var away: CGFloat = 0
            let (newFrom, newTo) = now > keptNew ? (keptNew + 1, now) : (now + 1, keptNew)
            if newFrom < newTo { for index in newFrom..<newTo where !stays(new[index]) { away += rowBound } }
            var toward: CGFloat = 0
            let (oldFrom, oldTo) = was > keptOld ? (keptOld + 1, was) : (was + 1, keptOld)
            if oldFrom < oldTo { for index in oldFrom..<oldTo where !stays(old[index]) { toward += heights[old[index]] ?? rowBound } }
            // Below the kept row, away is down; above it, up.
            let below = now > keptNew
            let down = below ? away : toward
            let up = below ? toward : away
            if row.top + down >= screen || row.top + row.height - up <= 0 { leaving.insert(row.id) }
        }
        return leaving
    }

    /// Reorders applied while the list moved (none: they wait for rest; tests and UI tests).
    private(set) var movedWhileScrollingCount = 0

    /// DEBUG: the reorder counts as the list's accessibility value, for UI tests.
    private func noteReorderCounts() {
        #if DEBUG
        collectionView?.accessibilityValue = "held=\(deferredReorderCount) rested=\(restedApplyCount) movedWhileScrolling=\(movedWhileScrollingCount)"
            + " pages=\(pageApplyCount) pageShifts=\(pageShiftCount) pageShiftMax=\(Int(pageShiftMax.rounded())) pageLost=\(pageLostCount)"
            + " topJumps=\(topJumpCount) topAnimated=\(animatedTopJumpCount) pageAsks=\(pageAskCount) pageRecovers=\(pageRecoverCount) pageWalls=\(pageWallCount) aboveReader=\(unanimatedAboveReaderCount)"
        #endif
    }

    /// The order a scroll held back (`applyPending`), applied when the scroll rests.
    private var deferredSections: [ListSectionIDs]? {
        didSet { if deferredSections == nil { stopWatchingForRest() } }
    }
    /// Reorders held back while scrolling, and the applies that caught up at rest (tests).
    private(set) var deferredReorderCount = 0
    private(set) var restedApplyCount = 0

    /// Applies the order a scroll held back, once the list rests: the row being read stays in
    /// place; at the top, the moved rows slide there (none with Reduce Motion).
    /// `ended`: the scroll just ended (UIKit's end-of-drag and end-of-deceleration callbacks run
    /// while `isDragging` / `isDecelerating` still read true, so they do not ask).
    func applyDeferredOrder(ended: Bool = false) {
        guard let target = deferredSections, ended || !isScrolling(now: CACurrentMediaTime()) else { return }
        deferredSections = nil
        let plan = ListApplyPlan(orderChanged: target != shownSections, membershipChanged: false, reconfigure: [])
        guard plan.orderChanged else { return }
        let animated = isAtRestAtTop() && !UIAccessibility.isReduceMotionEnabled
        restedApplyCount += 1
        applyingRows = true
        applyOrder(target, plan: plan, moved: nil, animated: animated, resting: true)
        applyingRows = false
        askForPages()
    }

    // MARK: A fast scroll

    /// Since when a model has waited for the list to slow.
    private var heldForFastSince: TimeInterval?
    /// Models that waited for a fast list to slow, and the ones that waited the longest hold out
    /// and applied under it (tests, the bench).
    private(set) var fastScrollHolds = 0
    private(set) var fastScrollHoldsTimedOut = 0
    /// Where and when the list last stepped (`scrollViewDidScroll`).
    private var lastStep: (y: CGFloat, at: TimeInterval)?

    /// Whether `next` waits for the list to slow (`ListMotion`): a model that changes the list's
    /// structure (rows that came, went or moved; a section's rows) while the list moves too fast
    /// to read, for at most `ListMotion.longestHold`. Nothing waits when only rows' contents
    /// changed (they redraw in place, O(changed)), and a change of pages never does: the scroll
    /// needs its next page's rows, and that model brings the newest structure with it.
    private func holdsForFastScroll(_ next: WorkspacesListModel, now: TimeInterval) -> Bool {
        guard let motion = actions?.motion, pendingItems == nil, !shownSections.isEmpty, collectionView?.window != nil,
              next.pageWindow == pageWindow, next.hasMore == hasMore, motion.isFast(now: now) else {
            heldForFastSince = nil
            return false
        }
        guard let since = heldForFastSince else {
            heldForFastSince = now
            fastScrollHolds += 1
            #if DEBUG
            ListApplyProbe.shared.count("ws.fastHold")
            #endif
            return true
        }
        if now - since < ListMotion.longestHold { return true }
        heldForFastSince = nil
        fastScrollHoldsTimedOut += 1
        return false
    }

    /// Looks every `slowCheckInterval` for the list to slow while a model waits for it: a list
    /// that stops moving calls nothing more, so nothing else would apply the model.
    private var slowTimer: Timer?
    private func watchForSlow() {
        guard slowTimer == nil else { return }
        let timer = Timer(timeInterval: Self.slowCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.pending == nil { self.stopWatchingForSlow() } else if !self.applyScheduled { self.applyPending() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        slowTimer = timer
    }

    private func stopWatchingForSlow() {
        slowTimer?.invalidate()
        slowTimer = nil
    }

    static let slowCheckInterval: TimeInterval = 0.05

    /// The list stepped to its offset: a step at `ListMotion.fastSpeed` or more says the list is
    /// too fast to read. Not a step the list makes itself inside an apply (the row being read put
    /// back in place, other pages' rows above it), and not the first step after a pause.
    private func noteStep(_ scrollView: UIScrollView) {
        let now = ProcessInfo.processInfo.systemUptime
        defer {
            if applyingRows { lastStep = nil } else { lastStep = (scrollView.contentOffset.y, now) }
        }
        guard !applyingRows, let last = lastStep, now > last.at, now - last.at < 0.1 else { return }
        let speed = abs(Double(scrollView.contentOffset.y - last.y)) / (now - last.at)
        if speed >= ListMotion.fastSpeed { actions?.motion?.movedFast(now: now) }
    }

    // MARK: Pages

    /// The shown model's pages (`WorkspacesListPages`): which it was asked to show (nil: all of
    /// them), whether workspaces after them were left out, and each later page's first row.
    private(set) var pageWindow: Range<Int>?
    private(set) var hasMore = false
    private var pageBreaks: [String] = []
    /// The pages the list already asked to change: one ask a model.
    private var pagesAskedAt: Range<Int>?
    /// The first page of the window whose rows are on screen (during an apply, the one before it).
    private var shownPagesStart = 0
    /// A tap on the status bar asked for the list's top from a window further down: the first
    /// page shows, at its top.
    private var topAfterPages = false
    /// An apply is changing the rows. Its own layout passes run before the row being read is put
    /// back (`restore`), so they see the new rows at the old offset: a page that just came in above
    /// looks like the top of the window, and one that just went above like its end. An ask made
    /// there took the next page too, then the reader's own (a recording of 2026-12-04: scrolling
    /// up across a page's start, the list went blank and came to rest at its last rows; on a
    /// simulator the window gave up and took back each page it had just asked for).
    private var applyingRows = false
    /// The apply in progress changes the pages (it is not a structure change to count).
    private var pagesChanging = false
    /// Asks made (tests, the rig): one a page the list really turned.
    private(set) var pageAskCount = 0
    /// Times the list was found past the end of its rows with none on screen, and brought back.
    private(set) var pageRecoverCount = 0
    /// Times a scroll reached the end (or the start) of the rows held before the page beyond it came.
    private(set) var pageWallCount = 0
    private var atPageWall = false
    /// Screens of rows kept past the visible area, each way: nearer an end of the window than
    /// this, the page beyond it comes in.
    static let pageAhead: CGFloat = 2
    /// A page that starts (below the screen) or ends (above it) further than this many screens
    /// away goes. More than `pageAhead`, so a page that just came is never the next to go.
    static let pageBehind: CGFloat = 3
    /// Pages the list keeps at rest: more than these, and one far from the screen goes by itself.
    static let pagesKept = 3
    /// How far ahead of a moving list its pages are asked for, in seconds of its speed, and at
    /// most this many screens.
    static let speedLead: CGFloat = 0.35
    static let speedReach: CGFloat = 8
    /// The list's last offsets seen (`askForPages` runs each layout pass of a moving list).
    private var lastSeen: (y: CGFloat, at: CFTimeInterval, speed: CGFloat)?

    /// The speed the list moves at (points a second, down the list positive), from its last two
    /// steps: one step alone is a jump (a restore, a cut to another place), not a scroll.
    private func scrollSpeed(at y: CGFloat) -> CGFloat {
        let now = coastClock()
        guard let last = lastSeen else {
            lastSeen = (y, now, 0)
            return 0
        }
        guard now > last.at else { return 0 }
        // A step after a pause says nothing of a speed.
        let step = now - last.at < 0.1 ? (y - last.y) / CGFloat(now - last.at) : 0
        lastSeen = (y, now, step)
        // Two steps the same way: the slower of them (a page's restore is one long step, against
        // the way the list moves).
        guard step != 0, last.speed != 0, (step > 0) == (last.speed > 0) else { return 0 }
        return abs(step) < abs(last.speed) ? step : last.speed
    }

    /// The fling the list is coasting on: the finger's speed as it lifted (points a millisecond,
    /// down the list positive), when, and how much of the speed each millisecond keeps.
    private var coast: (velocity: CGFloat, began: CFTimeInterval, rate: CGFloat)?
    /// The clock a coast is timed by (tests hold it still).
    var coastClock: () -> CFTimeInterval = { CACurrentMediaTime() }

    /// How much further the coast carries the list from here: a fling's speed falls by `rate`
    /// each millisecond, so what is left of it travels speed x rate / (1 - rate). Zero at rest
    /// and under the finger.
    func coastTravel(now: CFTimeInterval? = nil) -> CGFloat {
        guard let coast, coast.rate > 0, coast.rate < 1 else { return 0 }
        let speed = coast.velocity * pow(coast.rate, CGFloat(max(0, (now ?? coastClock()) - coast.began) * 1000))
        return speed * coast.rate / (1 - coast.rate)
    }

    /// Keeps the window of pages around the screen, after each layout pass: asks the owner for the
    /// next page when the list nears the window's end and for the one before when it nears its
    /// start, and gives up a page that lies wholly far above or below the screen. The rows that
    /// leave and come are off screen, and the apply keeps the row being read in place
    /// (`readingAnchor`), so nothing on screen moves. What the list holds then follows the screen,
    /// not how far it was scrolled.
    ///
    /// A fling counts where it will land as well as where it is (`coastTravel`): the pages it
    /// will reach come in as the finger lifts, while the list moves fastest, and none comes in
    /// as it slows, where a frame spent on a page showed (a recording of 2026-12-04). A page on
    /// the fling's way is not given up.
    func askForPages() {
        // (A model that waits for a fast scroll to slow shows the pages the list shows now: the
        // list still asks for the pages the scroll reaches, and that model never waits.)
        guard let collectionView, let dataSource, collectionView.window != nil, pending == nil || heldForFastSince != nil, !applyingRows,
              let pages = pageWindow, actions?.page != nil else { return }
        let screen = collectionView.bounds.height
        guard screen > 0 else { return }
        // Past the end of the rows with none on screen (the rows went from under the list): there
        // is no row to keep in place, and from there the end of the window looks nearer with every
        // page, all the way to the list's last. The list comes back to its last rows first.
        let lowest = -collectionView.adjustedContentInset.top
        let highest = max(lowest, collectionView.contentSize.height - screen + collectionView.adjustedContentInset.bottom)
        if collectionView.contentOffset.y > highest + screen, !fingerMoves(collectionView) {
            pageRecoverCount += 1
            noteReorderCounts()
            collectionView.contentOffset.y = highest
            return
        }
        // Where the rows held start and end (`length` keeps room around them; else the content's ends).
        let held = heldExtent(collectionView)
        // (Not inside a fill: its rows are on their way in this same turn, and it looks again
        // once they are in, `fillUnderScreen`.)
        if !filling { notePageWall(collectionView, pages: pages) }
        let speed = scrollSpeed(at: collectionView.contentOffset.y)
        guard pagesAskedAt != pages else { return }
        // `length`: just sent to a place (a finger on the scroll indicator): the next place brings
        // its own pages, and the pages around this one come if the list stays (`noteJump`).
        if indicatorMode == .length, CACurrentMediaTime() - lastJumpAt < Self.jumpQuiet { return }
        // Where a finger's fling will land, or where the speed the list moves at takes it in
        // `speedLead` seconds, whichever is further: a fling UIKit sped up (one flick after
        // another) and a scroll no finger began (to the top, a bench's) have no lift to read.
        var travel = coastTravel()
        // `length`: under a finger the list's speed leads nowhere. On the scroll indicator it is
        // the finger's times the list's length over the track's, and it turns with every point
        // the finger gives. Two strokes down 545 rows asked for a next page and, 24 to 37 ms
        // later, for the page before, three times, and the indicator stepped 8 to 16 pt between
        // two frames ten times, five of them back against the finger; without the lead, no such
        // pair and one step of 10 pt (real touches on a simulator, 2026-12-07). The pages two
        // screens around the screen are asked for as before, and a page the finger outruns comes
        // in the frame the screen reaches it (`fillUnderScreen`).
        let underFinger = indicatorMode == .length && collectionView.isDragging && !collectionView.isDecelerating
        if !underFinger {
            let carried = max(-Self.speedReach * screen, min(Self.speedReach * screen, speed * Self.speedLead))
            if abs(carried) > abs(travel) { travel = carried }
        }
        // `length`: past an end the list is on its way back to it (the system's bounce), not to
        // where that speed would carry it. (A finger let go of the scroll indicator past the end
        // of its track: the way back read as a coast of 7,400 pt, and four pages before the last
        // came in a tenth of a second, 2026-12-06. Measured as a pair with `restWithinEnd`: see
        // there before taking either out.)
        if indicatorMode == .length, collectionView.contentOffset.y < lowest - 0.5 || collectionView.contentOffset.y > highest + 0.5 {
            travel = 0
        }
        // The screen now and where the coast leaves it: the nearest and the furthest it reaches.
        let top = collectionView.contentOffset.y + min(0, travel)
        let bottom = collectionView.contentOffset.y + screen + max(0, travel)
        func starts(_ id: String?) -> CGFloat? {
            guard let id, let indexPath = dataSource.indexPath(for: id) else { return nil }
            return collectionView.layoutAttributesForItem(at: indexPath)?.frame.minY
        }
        var start = 0, end = 0
        if hasMore, held.bottom - bottom < screen * Self.pageAhead { end = 1 }
        if pages.lowerBound > 0, top - held.top + collectionView.adjustedContentInset.top < screen * Self.pageAhead { start = -1 }
        if pages.count > 1 {
            // A page far behind goes in the ask that brings one in ahead: one apply for each page
            // scrolled, not one as a page comes and another as the page behind goes (each is a
            // pass over every row the list holds, under a moving list). At rest it stays, ready
            // for a scroll back, until the window holds more than `pagesKept`.
            let farAbove = starts(pageBreaks.first).map { top - $0 > screen * Self.pageBehind } ?? false
            let farBelow = starts(pageBreaks.last).map { $0 - bottom > screen * Self.pageBehind } ?? false
            if end == 1, start == 0, farAbove {
                start = 1
            } else if start == -1, end == 0, farBelow {
                end = -1
            } else if start == 0, end == 0, pages.count > Self.pagesKept {
                if farAbove { start = 1 } else if farBelow { end = -1 }
            }
        }
        // Rubber-banding past an end, the far side is further than it is at rest: nothing is given up there.
        if collectionView.contentOffset.y < lowest - 0.5 || collectionView.contentOffset.y > highest + 0.5 {
            start = min(start, 0)
            end = max(end, 0)
        }
        let wanted = WorkspacesListPages.moved(pages, start: start, end: end)
        guard wanted != pages else { return }
        pagesAskedAt = pages
        pageAskCount += 1
        // On the next turn: this runs inside a layout pass, and the ask changes the owner's state.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // `length`: the owner's model for the pages, applied at once, with no pass of the
                // owner's between. Not when the list went to other pages meanwhile (`fillUnderScreen`).
                if self.indicatorMode == .length, self.actions?.modelForPages != nil {
                    if self.pageWindow == pages, !self.applyingRows { self.showNow(wanted, jump: false) }
                    return
                }
                self.actions?.page?(wanted)
            }
        }
    }

    /// At the end of the rows the list holds with more left out (or at their start, with rows
    /// before them): the page did not come before the scroll reached it. Counted once a stop.
    /// `length`: the list scrolls on into the room kept for those rows, so the miss is room on
    /// screen in a frame's layout (a band of the screen with no row), not a stop.
    private func notePageWall(_ collectionView: UICollectionView, pages: Range<Int>) {
        let screen = collectionView.bounds.height
        let lowest = -collectionView.adjustedContentInset.top
        let highest = max(lowest, collectionView.contentSize.height - screen + collectionView.adjustedContentInset.bottom)
        let over = screenOverRoom(collectionView)
        let atEnd = indicatorMode == .length ? over.below
            : hasMore && collectionView.contentSize.height > screen && collectionView.contentOffset.y >= highest - 0.5
        let atStart = indicatorMode == .length ? over.above : pages.lowerBound > 0 && collectionView.contentOffset.y <= lowest + 0.5
        guard (atEnd || atStart) != atPageWall else { return }
        atPageWall = atEnd || atStart
        guard atPageWall else { return }
        pageWallCount += 1
        noteReorderCounts()
        #if DEBUG
        ListApplyProbe.shared.onPageWall?("workspaces", "\(atEnd ? "end" : "start")|\(pageNote(collectionView))")
        #endif
    }

    // MARK: A list as long as all its rows

    /// `length`: the list was sent to pages with none of their rows on screen (the scroll
    /// indicator dragged there): the offset is the place, and the rows follow it.
    private var jumpingToPages = false
    /// Inside `fillUnderScreen` (its own apply never fills again).
    private var filling = false
    /// The room was settled in this apply (`settleRoom`).
    private var roomSettled = false
    /// The rows that came on screen since they joined the list: each sized itself.
    private var selfSized: Set<String> = []
    private var roomMeasureWaits = false
    private var roomMeasureTries = 0
    /// `length`: items held whose height the layout has not been given. A page that comes to a
    /// list at rest gets its heights with it, in one pass (`settleRoom`). Under a moving list
    /// that pass held the main thread (real flings, 10 down and 10 up, 2026-12-06: 1,862 and
    /// 1,938 ms of stalls against 662 for the list with no room kept), so there the rows below
    /// the screen get theirs a few a frame (`trickleHeights`: 851 and 1,141 ms), and the rows
    /// above wait for the list to rest (`giveWaitingHeights`): a height given above the screen
    /// moves the rows on screen, and during a coast that showed as steps of 130 pt.
    private var heightsWaiting: Set<String> = []
    private var heightsTimer: Timer?
    /// Heights the layout is given a frame while the list moves.
    static let heightsAFrame = 8
    /// The text size and the list's width the row was last measured at (`keepRoom`).
    private struct RowMeasureBasis: Equatable {
        var size: UIContentSizeCategory
        var width: CGFloat
    }
    private var measuredOn: RowMeasureBasis?
    /// When the list was last sent to a place (`showNow`, a jump).
    private var lastJumpAt: CFTimeInterval = -.infinity
    private var afterJumpTimer: Timer?
    /// A list sent from place to place (a finger on the scroll indicator) asks for the pages
    /// around the screen only once it has stayed this long: each place brings its own pages.
    static let jumpQuiet: CFTimeInterval = 0.2
    #if DEBUG
    /// Milliseconds the fills took in all, and of them the owner's model, the snapshot's apply,
    /// the heights given ahead and the layout pass after them (the bench).
    private var fillMs = (all: 0.0, model: 0.0, apply: 0.0, presize: 0.0, settle: 0.0)
    #endif
    /// Pages that came in the frame the screen reached them, the ones of them the list was sent
    /// to (no row of them on screen before), times the layout had to be told to read its room,
    /// and heights given to the layout ahead of their rows (tests, the bench).
    private(set) var pageFillCount = 0
    private(set) var pageJumpCount = 0
    private(set) var roomToldCount = 0
    private(set) var presizedCount = 0

    /// Where the rows held start and end in the list's content: `length` keeps room before and
    /// after them; otherwise they are the content.
    private func heldExtent(_ view: UICollectionView) -> (top: CGFloat, bottom: CGFloat) {
        (length.laidOut.before, view.contentSize.height - length.laidOut.after)
    }

    /// `length`: whether room for rows not held is on screen, above the rows held or below them
    /// (rows belong there), and whether no row held is on screen at all.
    private func screenOverRoom(_ view: UICollectionView) -> (above: Bool, below: Bool, noRows: Bool) {
        guard indicatorMode == .length, let pages = pageWindow else { return (false, false, false) }
        let top = view.contentOffset.y, bottom = top + view.bounds.height
        let held = heldExtent(view)
        let above = pages.lowerBound > 0 && length.laidOut.before > 0 && top < held.top - 0.5
        let below = hasMore && length.laidOut.after > 0 && bottom > held.bottom + 0.5
        return (above, below, (above || below) && (bottom <= held.top || top >= held.bottom))
    }

    /// `length`: the room for the rows of the pages `next` does not hold. Other pages move it
    /// with the rows they bring; otherwise it follows only once it is well off (a workspace that
    /// came or went somewhere in the list), since a change of room lays the list out again.
    private func keepRoom(for next: WorkspacesListModel, pagesMoved: Bool, rowsCame: Bool) {
        guard indicatorMode == .length, next.pageWindow != nil, let collectionView else {
            length.want(rowsBefore: 0, rowsAfter: 0)
            if length.differs(by: 0.5) { length.commit() }
            return
        }
        // One row's height is measured once for what heights follow (the text size, the list's
        // width), from the first rows held whose height is known, and kept. Measured again with
        // each page it moved by a fraction of a point wherever rows differ in height (a large
        // text size, titles among the rows), and the list's length by that for every row not
        // held: 8,000 pt a page of 10,000 rows at a large text size. The system's drag of the
        // indicator goes by the length the list had when it began. With the length changing
        // under it, the list went 400 rows back when the finger let go at the end of the track
        // (a large text size; 340 rows on the busiest bench at the standard one; 2026-12-06).
        let basis = RowMeasureBasis(size: heights.textSize, width: collectionView.bounds.width)
        if basis != measuredOn {
            length.forget()
            roomMeasureTries = 0
            measuredOn = basis
        }
        if !length.isMeasured { measureRow(next.sections, next.items, in: collectionView) }
        length.want(rowsBefore: next.rowsBefore, rowsAfter: next.rowsAfter)
        if pagesMoved || length.differs(by: max(1, collectionView.bounds.height)) { length.commit() }
    }

    /// One row's height for the rows not held, from the items of `sections` whose height is known.
    private func measureRow(_ sections: [ListSectionIDs], _ items: [String: WorkspacesListItem], in view: UICollectionView) {
        let size = heights.textSize
        let width = itemWidth(view)
        guard width > 0 else { return }
        var sum: CGFloat = 0
        var rows = 0
        for section in sections {
            for id in section.items {
                guard let item = items[id],
                      let height = heights.known(WorkspacesHeightCache.Key(id: id, item: item), width: width, size: size) else { continue }
                sum += height
                if item.isRow { rows += 1 }
            }
        }
        length.measure(sum: sum, rows: rows)
    }

    /// The width the list's items are laid out at (the heights are known by it).
    private func itemWidth(_ view: UICollectionView) -> CGFloat {
        if view.numberOfSections > 0, view.numberOfItems(inSection: 0) > 0,
           let width = view.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.size.width, width > 0 {
            return width
        }
        return view.bounds.width
    }

    /// `length`: the first rows are sized after the model that brought them was applied. The
    /// measure of a row, and the room, follow on the next turn (never inside the layout pass).
    private func measureRoomSoon() {
        guard indicatorMode == .length, !length.isMeasured, !roomMeasureWaits, roomMeasureTries < 8, pageWindow != nil,
              !shownSections.isEmpty else { return }
        roomMeasureWaits = true
        roomMeasureTries += 1
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.roomMeasureWaits = false
                self.measureRoom()
            }
        }
    }

    private func measureRoom() {
        guard indicatorMode == .length, !length.isMeasured, !applyingRows, pending == nil, pageWindow != nil,
              let collectionView else { return }
        measureRow(shownSections, items, in: collectionView)
        guard length.isMeasured else { return }
        length.want(rowsBefore: listPlace.rows.before, rowsAfter: listPlace.rows.after)
        guard length.differs(by: 0.5) else { return }
        length.commit()
        applyingRows = true
        settleRoom(rowsChanged: false, keepingReader: true)
        applyingRows = false
    }

    /// After an apply: the layout has the room it is to keep, and (`length`) the height of every
    /// item it holds. The rows on screen stay where they are (`keepingReader`); when the list
    /// was sent to a place instead, the offset is the place and stays, and the rows follow it.
    private func settleRoom(rowsChanged: Bool, keepingReader: Bool) {
        roomSettled = true
        guard let collectionView, let layout else { return }
        let stale = length.isStale
        guard stale || (rowsChanged && indicatorMode == .length) else { return }
        let anchor = keepingReader ? readingAnchor() : nil
        let offset = collectionView.contentOffset.y
        var changed = false
        if stale {
            // The apply did not make the layout ask for its sections again (or there was none).
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            roomToldCount += 1
            changed = true
            #if DEBUG
            ListApplyProbe.shared.count("ws.room.told")
            #endif
        }
        // Under a moving list the heights go a few a frame (`trickleHeights`), not in a pass of
        // their own here. (Not for a list sent to a place: the rows there are placed by the
        // heights of the rows before them.)
        let later = indicatorMode == .length && keepingReader && !heightsWaiting.isEmpty
            && isScrolling(now: CACurrentMediaTime())
        if later {
            watchHeights()
        } else if indicatorMode == .length, presizeRows() > 0 {
            #if DEBUG
            let started = CACurrentMediaTime()
            defer { fillMs.settle += (CACurrentMediaTime() - started) * 1000 }
            #endif
            collectionView.layoutIfNeeded()
            changed = true
        }
        guard changed else { return }
        if let anchor {
            restore(anchor, excluding: [])
        } else if !keepingReader, abs(collectionView.contentOffset.y - offset) > 0.25 {
            collectionView.contentOffset.y = offset
        }
    }

    /// `length`: gives the layout the height of each item it holds and has not sized, from the
    /// heights the list knows (`WorkspacesHeightCache`: a row's by its shape). A row whose height
    /// nothing knows yet (the accessibility text sizes: a height a row) gets the mean row's, and
    /// sizes itself when it comes on screen, as every row does.
    private func presizeRows() -> Int {
        guard let layout, let collectionView else { return 0 }
        #if DEBUG
        let started = CACurrentMediaTime()
        defer { fillMs.presize += (CACurrentMediaTime() - started) * 1000 }
        #endif
        // Every item held is looked at: none waits after this.
        heightsWaiting.removeAll()
        let size = heights.textSize
        let onScreen = Set(collectionView.indexPathsForVisibleItems)
        var unsized: [(attributes: UICollectionViewLayoutAttributes, height: CGFloat)] = []
        // (The sections shown are the snapshot's, in its order.)
        for (s, section) in shownSections.enumerated() {
            for (i, id) in section.items.enumerated() {
                let indexPath = IndexPath(item: i, section: s)
                guard !onScreen.contains(indexPath), let item = items[id],
                      let attributes = layout.layoutAttributesForItem(at: indexPath) else { continue }
                let known = heights.known(WorkspacesHeightCache.Key(id: id, item: item), width: attributes.size.width, size: size)
                guard let height = known ?? (item.isRow && length.isMeasured && !selfSized.contains(id) ? length.row : nil),
                      abs(attributes.size.height - height) > 0.5 else { continue }
                unsized.append((attributes, height))
            }
        }
        guard !unsized.isEmpty else { return 0 }
        // In the list's order. (Last item first, so that each height moved only items placed
        // already, made no difference that could be measured: 6.4 and 6.9 ms a fill against 5.8
        // and 7.7, 10,000 rows, 2026-12-06.)
        let taken = layout.presize(unsized)
        presizedCount += taken
        #if DEBUG
        ListApplyProbe.shared.count("ws.room.presized", taken)
        #endif
        return taken
    }

    /// `length`: under a moving list, the layout is given the heights of a few of the rows below
    /// the screen it has none for, the nearest the screen first. It runs as the list scrolls,
    /// before the frame's own layout pass, which places them: no pass of its own, and nothing on
    /// screen moves, since every row given a height is below the last one shown. The rows on
    /// screen size themselves, as every row on screen does; the rows above wait
    /// (`giveWaitingHeights`).
    private func trickleHeights() {
        guard indicatorMode == .length, !heightsWaiting.isEmpty, !applyingRows, !filling, let collectionView, let layout,
              !collectionView.isLayingOut else { return }
        let visible = collectionView.indexPathsForVisibleItems
        guard let last = visible.max(), last.section < shownSections.count else { return }
        let size = heights.textSize
        var batch: [(attributes: UICollectionViewLayoutAttributes, height: CGFloat)] = []
        func take(_ indexPath: IndexPath) {
            guard indexPath.item < shownSections[indexPath.section].items.count else { return }
            let id = shownSections[indexPath.section].items[indexPath.item]
            guard heightsWaiting.remove(id) != nil, let item = items[id],
                  let attributes = layout.layoutAttributesForItem(at: indexPath) else { return }
            let known = heights.known(WorkspacesHeightCache.Key(id: id, item: item), width: attributes.size.width, size: size)
            guard let height = known ?? (item.isRow && length.isMeasured && !selfSized.contains(id) ? length.row : nil),
                  abs(attributes.size.height - height) > 0.5 else { return }
            batch.append((attributes, height))
        }
        var section = last.section, item = last.item + 1
        while section < shownSections.count, batch.count < Self.heightsAFrame {
            let count = shownSections[section].items.count
            while item < count, batch.count < Self.heightsAFrame {
                take(IndexPath(item: item, section: section))
                item += 1
            }
            section += 1
            item = 0
        }
        guard !batch.isEmpty else { return }
        let taken = layout.presize(batch)
        presizedCount += taken
        #if DEBUG
        ListApplyProbe.shared.count("ws.room.presized", taken)
        #endif
    }

    /// `length`: the heights that waited for a moving list go to the layout once it rests, in
    /// one pass, with the rows on screen kept where they are. Looked for every 0.1 s while any
    /// waits (a scroll from code ends with no callback: `watchForRest`).
    private func giveWaitingHeights() {
        guard indicatorMode == .length, !heightsWaiting.isEmpty else { return stopWatchingHeights() }
        guard !applyingRows, let collectionView, !collectionView.isLayingOut, !isScrolling(now: CACurrentMediaTime()) else { return }
        stopWatchingHeights()
        let anchor = readingAnchor()
        guard presizeRows() > 0 else { return }
        collectionView.layoutIfNeeded()
        if let anchor { restore(anchor, excluding: []) }
    }

    private func watchHeights() {
        guard heightsTimer == nil else { return }
        let timer = Timer(timeInterval: Self.restCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.giveWaitingHeights() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heightsTimer = timer
    }

    private func stopWatchingHeights() {
        heightsTimer?.invalidate()
        heightsTimer = nil
    }

    /// `length`: at rest the list is never past its end. Its length follows the rows it holds (a
    /// row that sizes itself on screen, heights given at rest), so a list left at its end can be
    /// past it a moment later, and the system brings a list back from past its end only as a
    /// finger lifts. Not under a finger or a coast: there the system's own pull past the end,
    /// and its way back, stay.
    ///
    /// Measured as a pair with `askForPages` asking for nothing past an end (2026-12-06, a real
    /// finger on the scroll indicator, resting at the end of its track, then lifting): with
    /// both, the list stayed on its last rows (10,000 rows at the standard and at a large text
    /// size, 545 rows, the busiest bench). With both taken out, and a coast bounded by where the
    /// system says it ends in their place (39b731f94ea6), pages before the last came as the
    /// finger lifted and the list went 260 rows up, 430 at the large text size. Which of the
    /// two does the work was not measured apart.
    private func restWithinEnd() {
        guard indicatorMode == .length, !applyingRows, !filling, let collectionView, collectionView.window != nil,
              !fingerMoves(collectionView) else { return }
        let lowest = -collectionView.adjustedContentInset.top
        let highest = max(lowest, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        guard collectionView.contentOffset.y > highest + 0.5 else { return }
        collectionView.contentOffset.y = highest
        pastEndCount += 1
        #if DEBUG
        ListApplyProbe.shared.count("ws.room.pastEnd")
        #endif
    }

    /// Times the list was found at rest past its end and brought back (`restWithinEnd`; tests, the bench).
    private(set) var pastEndCount = 0

    /// `length`: after other pages came with none of the rows on screen among them (Reveal in
    /// List, pages the owner chose), the list is as far into the rows held as it was, which is
    /// where a list only as long as its pages is left. Nothing while a row held is on screen.
    private func stayInRowsHeld(_ intoHeld: CGFloat) {
        guard indicatorMode == .length, let collectionView, screenOverRoom(collectionView).noRows else { return }
        let held = heldExtent(collectionView)
        let lowest = held.top - collectionView.adjustedContentInset.top
        let highest = max(lowest, held.bottom - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        collectionView.contentOffset.y = min(max(held.top + intoHeld, lowest), highest)
        collectionView.layoutIfNeeded()
    }

    /// `length`: the screen is over room where rows belong (a finger on the scroll indicator went
    /// there, or a fling outran its pages): the pages there come in this frame, before it draws.
    /// Called as the list moves and after each apply; never inside the list's layout pass or an
    /// apply, where its rows may not change.
    private func fillUnderScreen() {
        guard indicatorMode == .length, !applyingRows, !filling, let collectionView, collectionView.window != nil,
              !collectionView.isLayingOut, let pages = pageWindow, actions?.modelForPages != nil,
              collectionView.bounds.height > 0 else { return }
        let over = screenOverRoom(collectionView)
        guard over.above || over.below else { return }
        // Sent to a place: no row held is under the screen, or the list is going from place to
        // place (a finger on the scroll indicator, `jumpQuiet`). The offset is the finger's then,
        // and it is what stays. Otherwise, and under a coast always (a fling that outran its
        // pages and goes on), the rows on screen stay where they are.
        let sent = over.noRows || (!collectionView.isDecelerating && CACurrentMediaTime() - lastJumpAt < Self.jumpQuiet)
        let top = collectionView.contentOffset.y, bottom = top + collectionView.bounds.height
        func page(at y: CGFloat) -> Int {
            let row = rowOfList(at: y, in: collectionView)
            return max(0, actions?.pageOfRow?(row) ?? row / WorkspacesListPages.size)
        }
        let wanted: Range<Int>
        if sent {
            // The pages of the rows the screen shows there and no more. Each frame of a finger on
            // the indicator brings other pages, and what a place costs follows the rows it brings
            // (34 ms a place with the pages around it, 15 ms without, 10,000 rows, 2026-12-06);
            // the pages around come once the list stays (`askForPages`, `jumpQuiet`).
            let first = page(at: top)
            wanted = first..<(max(first, page(at: bottom)) + 1)
        } else {
            // The page of the row under the middle of the screen, and the ones around it.
            let middle = page(at: (top + bottom) / 2)
            wanted = max(0, middle - 1)..<(middle + 2)
        }
        // Pages the list does not hold. (Pages count workspaces, and a collapsed group's draw no
        // row: when the pages around the screen are held and room still shows, the list's own
        // asks bring the next page, one a turn. Narrowing to these three then would undo each.)
        guard wanted.lowerBound < pages.lowerBound || wanted.upperBound > pages.upperBound else {
            // The pages there are held, and none of their rows is under the screen (rows that
            // draw nothing, or heights far from the measure): the nearest rows show.
            if over.noRows {
                filling = true
                defer { filling = false }
                showNearestRows(collectionView, to: top)
            }
            return
        }
        filling = true
        defer {
            filling = false
            // The fill is done: room still on screen is a miss (`notePageWall`).
            if let held = pageWindow { notePageWall(collectionView, pages: held) }
        }
        if !sent {
            // The rows that stay are read from the cells, and the cells are the last pass's: the
            // list has moved since (this runs as it scrolls, before its layout pass).
            collectionView.layoutIfNeeded()
        }
        showNow(wanted, jump: sent)
        // A place at the edge of its pages (the rows end a little above or below where the measure
        // put them): the page beyond comes in the same frame.
        guard sent, let held = pageWindow else { return }
        let after = screenOverRoom(collectionView)
        guard after.above || after.below, !after.noRows else { return }
        let more = after.above ? max(0, held.lowerBound - 1)..<held.upperBound : held.lowerBound..<(held.upperBound + 1)
        if more != held { showNow(more, jump: true) }
    }

    /// `length`: no row held is under the screen: the nearest of them show, rather than nothing.
    private func showNearestRows(_ view: UICollectionView, to place: CGFloat) {
        let held = heldExtent(view)
        let lowest = held.top - view.adjustedContentInset.top
        let highest = max(lowest, held.bottom - view.bounds.height + view.adjustedContentInset.bottom)
        view.contentOffset.y = min(max(place, lowest), highest)
        view.layoutIfNeeded()
        pageFillMissCount += 1
        #if DEBUG
        ListApplyProbe.shared.count("ws.fill.miss")
        #endif
    }

    /// `length`: which row of the whole list is at `y` of the list's content, as the layout has
    /// it: in the room before the rows held, among them, or in the room after.
    private func rowOfList(at y: CGFloat, in view: UICollectionView) -> Int {
        let rows = listPlace.rows
        let held = heldExtent(view)
        let each = max(1, length.row)
        if y < held.top { return max(0, min(rows.before - 1, Int(max(0, y) / each))) }
        if y >= held.bottom { return rows.before + rows.held + max(0, min(rows.after - 1, Int((y - held.bottom) / each))) }
        let span = max(1, held.bottom - held.top)
        return rows.before + min(max(0, rows.held - 1), Int((y - held.top) / span * CGFloat(rows.held)))
    }

    /// `length`: shows `pages` now, from the owner's model for them. `jump`: none of their rows
    /// is on screen (the list was sent there).
    @discardableResult
    private func showNow(_ pages: Range<Int>, jump: Bool) -> Bool {
        #if DEBUG
        let started = CACurrentMediaTime()
        defer { fillMs.all += (CACurrentMediaTime() - started) * 1000 }
        #endif
        guard let collectionView, let model = actions?.modelForPages?(pages) else { return false }
        #if DEBUG
        fillMs.model += (CACurrentMediaTime() - started) * 1000
        #endif
        if jump { noteJump() }
        let place = collectionView.contentOffset.y
        // The owner's newest model: one that waited for the next turn is older.
        pending = model
        pendingItems = nil
        pendingMoves = []
        pagesAskedAt = nil
        jumpingToPages = jump
        applyPending()
        jumpingToPages = false
        pageFillCount += 1
        guard jump else { return true }
        pageJumpCount += 1
        // The offset is the place the list was sent to: the rows there show. Never past an end of
        // the list: its length follows the rows it holds (`WorkspacesListLength.row`), so the last
        // rows can end above where the room kept for them did (a finger that held the indicator
        // at the end of its track left the list past its last row, blank below it).
        collectionView.layoutIfNeeded()
        let least = -collectionView.adjustedContentInset.top
        let most = max(least, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let sent = min(max(place, least), most)
        if abs(collectionView.contentOffset.y - sent) > 0.25 { collectionView.contentOffset.y = sent }
        collectionView.layoutIfNeeded()
        // The rows held are not under the place (their heights or their page were off).
        if screenOverRoom(collectionView).noRows { showNearestRows(collectionView, to: place) }
        #if DEBUG
        ListApplyProbe.shared.count("ws.fill.jump")
        ListApplyProbe.shared.onSeek?("workspaces", (CACurrentMediaTime() - started) * 1000)
        #endif
        return true
    }

    /// Places the list was sent to whose rows were not under them (`showNow`).
    private(set) var pageFillMissCount = 0

    /// The list was sent to a place: the pages around the screen are asked for once it has
    /// stayed there (`jumpQuiet`). Nothing lays the list out again while it rests, so a timer asks.
    private func noteJump() {
        lastJumpAt = CACurrentMediaTime()
        afterJumpTimer?.invalidate()
        let timer = Timer(timeInterval: Self.jumpQuiet + 0.02, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.afterJumpTimer = nil
                self?.askForPages()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        afterJumpTimer = timer
    }

    #if DEBUG
    /// The stress bench sends the list to a place of the whole list (0 its top, 1 its end) as a
    /// finger on its scroll indicator does. The list's own indicator sets the list's offset to
    /// the place in its scroll range: all of the list with `length`, the pages held with `system`.
    private func seekForBench(_ place: CGFloat) {
        guard indicatorMode != .proxy else { return proxy.moveForBench(place) }
        // The app's indicator sends the list where a finger on it does (`WorkspacesScrollKnob.pressed`).
        guard indicatorMode != .app else {
            benchSeekAt = CACurrentMediaTime()
            return listPlace.seek(place)
        }
        guard let collectionView else { return }
        let lowest = -collectionView.adjustedContentInset.top
        let highest = max(lowest, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = lowest + min(max(place, 0), 1) * (highest - lowest)
        if abs(y - collectionView.contentOffset.y) > 0.25 { collectionView.contentOffset.y = y }
    }

    /// The system's vertical scroll indicator of `view`: a private view, found by its class's
    /// name. Read only, in DEBUG builds only (the stress bench's readout), and nothing relies on it.
    private static func systemIndicator(of view: UIScrollView) -> UIView? {
        view.subviews.last { $0.bounds.height > $0.bounds.width && String(describing: type(of: $0)).contains("ScrollIndicator") }
    }

    /// When the bench last sent the list to a place as a finger on the app's indicator does.
    private var benchSeekAt: CFTimeInterval = 0

    /// A finger holds an indicator that is not the list's own (the app's, the proxy's): the list
    /// is then moved from code, with no gesture of its own for the reader watch to tell it by.
    private func indicatorIsHeld() -> Bool {
        switch indicatorMode {
        case .proxy: proxy.isFingers
        case .app: knob.isDragged || CACurrentMediaTime() - benchSeekAt < 0.3
        case .length, .system: false
        }
    }

    /// The scroll indicator as it is drawn now, and where the list is among all its rows (the
    /// stress bench notes it twice a second, and `knobcheck` compares the two). The system's
    /// indicator is a private view of the list, found here by its class's name: read only, in
    /// DEBUG builds only, and nothing relies on it.
    private func indicatorForBench() -> String? {
        guard let view = collectionView, view.window != nil, view.bounds.height > 0 else { return nil }
        var drawn: (y: CGFloat, h: CGFloat, a: CGFloat, w: CGFloat)?
        if indicatorMode == .proxy {
            drawn = proxy.drawn.map { (y: $0.y, h: $0.length, a: $0.alpha, w: $0.width) }
        } else if indicatorMode == .app {
            drawn = knob.drawn.map { (y: $0.y, h: $0.length, a: $0.alpha, w: $0.width) }
        } else if let own = Self.systemIndicator(of: view) {
            drawn = (y: own.frame.minY - view.bounds.minY, h: own.frame.height, a: own.alpha, w: own.frame.width)
        }
        guard let drawn else { return nil }
        // The first row at the top of the visible area (below the bars), how much of it is
        // scrolled under, and how many rows held come before it.
        let top = view.contentOffset.y + view.adjustedContentInset.top
        var firstID: String?
        var part: CGFloat = 0
        var rowHeight: CGFloat = 0
        for indexPath in view.indexPathsForVisibleItems.sorted() {
            guard let id = dataSource?.itemIdentifier(for: indexPath), items[id]?.isRow == true,
                  let frame = view.layoutAttributesForItem(at: indexPath)?.frame, frame.maxY > top else { continue }
            (firstID, part, rowHeight) = (id, max(0, top - frame.minY) / max(1, frame.height), frame.height)
            break
        }
        var before = 0
        if let firstID {
            count: for section in shownSections {
                for id in section.items {
                    if id == firstID { break count }
                    if items[id]?.isRow == true { before += 1 }
                }
            }
        }
        let rows = listPlace.rows
        let first = firstID == nil ? -1 : Double(rows.before + before) + Double(part)
        let safe = view.safeAreaInsets, adjusted = view.adjustedContentInset, insets = view.verticalScrollIndicatorInsets
        func f(_ value: CGFloat) -> String { String(format: "%.2f", Double(value)) }
        return "mode=\(indicatorMode.rawValue) y=\(f(drawn.y)) h=\(f(drawn.h)) a=\(f(drawn.a)) w=\(f(drawn.w)) off=\(f(view.contentOffset.y))"
            + " content=\(f(view.contentSize.height)) bounds=\(f(view.bounds.height)) safe=\(f(safe.top)),\(f(safe.bottom))"
            + " adj=\(f(adjusted.top)),\(f(adjusted.bottom)) ins=\(f(insets.top)),\(f(insets.bottom))"
            + " rows=\(rows.before),\(rows.held),\(rows.after) first=\(String(format: "%.3f", first)) rowh=\(f(rowHeight))"
            + " room=\(f(length.laidOut.before)),\(f(length.laidOut.after)) row=\(f(length.row))"
            + " told=\(roomToldCount) sized=\(presizedCount) fills=\(pageFillCount) jumps=\(pageJumpCount) misses=\(pageFillMissCount)"
            + " fillms=\(Int(fillMs.all)),\(Int(fillMs.model)),\(Int(fillMs.apply)),\(Int(fillMs.presize)),\(Int(fillMs.settle))"
            + " waiting=\(heightsWaiting.count) same=\(sameModelCount) pastend=\(pastEndCount)"
    }
    #endif

    /// An indicator that is not the list's own (the app's, the proxy's) was dragged to a place outside
    /// the pages held (`WorkspacesListPlace.seek`):
    /// the pages there, asked for once (the list's own asks wait for the model that brings them).
    private func showPages(_ pages: Range<Int>) {
        guard let page = actions?.page else { return }
        pagesAskedAt = pageWindow
        // Inside an apply (a place whose pages came, and the finger had moved on): on the next
        // turn, as the list's own asks go, since the ask changes the owner's state.
        guard applyingRows else { return page(pages) }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.actions?.page?(pages) }
        }
    }

    /// At the top of the list (nothing scrolled under the bars) and on screen. The top of a window
    /// of pages that starts further down is not the list's: earlier rows come above it.
    private func isAtRestAtTop() -> Bool {
        guard let collectionView, collectionView.window != nil, (pageWindow?.lowerBound ?? 0) == 0 else { return false }
        return collectionView.contentOffset.y + collectionView.adjustedContentInset.top <= 0.5
    }

    /// Whether every section shows the same rows, in any order (a pure reorder).
    static func sameRows(_ a: [ListSectionIDs], _ b: [ListSectionIDs]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.id == y.id, x.items.count == y.items.count, Set(x.items) == Set(y.items) else { return false }
        }
        return true
    }

    /// A held order's backstop, in every build: a tap that stops a coast can end it with neither
    /// `scrollViewDidEndDecelerating` nor `didEndDragging`, and a scroll the rig drives from code
    /// ends neither. Checked every 0.1 s while an order waits (the Feed's `restTimer`); it applies
    /// once the list no longer moves (the end callbacks, when they come, apply it first).
    private var restTimer: Timer?
    private func watchForRest() {
        guard restTimer == nil else { return }
        // A run-loop timer in the common modes, not the main dispatch queue: code that spins the
        // run loop from inside a main-queue block (a test host, a modal) never drains that queue.
        // The controller's deinit invalidates it.
        let timer = Timer(timeInterval: Self.restCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDeferredOrder() }
        }
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    private func stopWatchingForRest() {
        restTimer?.invalidate()
        restTimer = nil
    }

    /// How often a held order looks for rest.
    static let restCheckInterval: TimeInterval = 0.1

    isolated deinit {
        slowTimer?.invalidate()
        restTimer?.invalidate()
        strayTimer?.invalidate()
        afterJumpTimer?.invalidate()
        heightsTimer?.invalidate()
    }

    #if DEBUG
    private func noteApply(started: CFTimeInterval, configuredBefore: Int) {
        let probe = ListApplyProbe.shared
        probe.count("ws.apply")
        probe.count("ws.apply.redrawn", reconfigureCount - configuredBefore)
        layoutIfNeededForProbe()
        let ms = (CACurrentMediaTime() - started) * 1000
        probe.onApplyTime?("workspaces", ms)
        if ms > 4 {
            probe.onSlowApply?(String(format: "ws-apply ms=%.1f redrawn=%d moved=%d patched=%d whole_items=%d sections=%d",
                                      ms, reconfigureCount - configuredBefore, lastMovedCount, lastWasPatched ? 1 : 0,
                                      items.count, shownSections.count))
        }
    }

    /// The layout the apply leaves (the cells it invalidated measure now), inside its timing.
    private func layoutIfNeededForProbe() {
        guard ListApplyProbe.shared.counting else { return }
        collectionView?.layoutIfNeeded()
    }
    #endif

    /// The item ids the list shows in `section`, in order (tests).
    func shownItemIDs(inSection section: String) -> [String] {
        dataSource?.snapshot().itemIdentifiers(inSection: section) ?? []
    }

    /// Where the row `id` is drawn on screen this frame: its cell's top in the list's visible
    /// bounds, both as the render shows them mid-animation (presentation layers); nil when the row
    /// has no cell, or its cell is hidden (UIKit keeps some cells it does not draw) (tests, the live
    /// structure probe).
    func drawnTop(of id: String) -> CGFloat? {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id),
              let cell = collectionView.cellForItem(at: indexPath), !cell.isHidden else { return nil }
        // Both from the same committed frame: a cell made since the last commit has no presentation
        // yet, and the list's presentation then still holds the offset from before it.
        if let cellLayer = cell.layer.presentation(), let listLayer = collectionView.layer.presentation() {
            return cellLayer.frame.minY - listLayer.bounds.minY
        }
        return cell.layer.frame.minY - collectionView.layer.bounds.minY
    }

    /// The cell drawing row `id` this frame, if it is on screen (tests: a cell made mid-animation).
    func drawnCell(of id: String) -> UICollectionViewCell? {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return nil }
        return collectionView.cellForItem(at: indexPath)
    }

    /// Whether the row `id`'s cell is drawn somewhere other than its laid-out place this frame
    /// (an update animation moving it).
    func isMoving(_ id: String) -> Bool {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id),
              let cell = collectionView.cellForItem(at: indexPath), let drawn = cell.layer.presentation() else { return false }
        return abs(drawn.frame.minY - cell.layer.frame.minY) > 0.25
    }

    /// The changed rows on screen take their new value in place. `keepingReader`: a row that grows
    /// or shrinks with it (its status line comes or goes, a name wraps) leaves the row being read
    /// where it is on screen, in the same frame; rows below it move, and rows off screen change
    /// silently when they come on (option B of the Workspaces list rewrite, Aziz 2026-12-03). Before,
    /// a row above the reader gaining its status line pushed the row being read down a line.
    private func reconfigureShown(_ ids: [String], keepingReader: Bool) {
        guard let dataSource, !ids.isEmpty else { return }
        let anchor = keepingReader ? readingAnchor() : nil
        // Where each row on screen is laid out before the redraw: a row that grows or shrinks moves
        // the rows below it (and, kept in place, the rows above the one being read), and each of
        // them slides to its new place on screen instead of jumping there (`animateGeometry`).
        let before = shownGeometry()
        let carry = beginCopyCarry()
        defer { animateGeometry(from: before, carry: carry) }
        let redrawn = redrawShown(ids)
        let presized = presizeChanged(ids)
        if redrawn || presized, let anchor { restore(anchor, excluding: []) }
    }

    /// Gives each row of `ids` with a cell on screen its new value in that cell; returns whether
    /// any was redrawn. The cells size themselves in the next layout pass.
    @discardableResult
    private func redrawShown(_ ids: [String]) -> Bool {
        guard let dataSource, let collectionView, !ids.isEmpty else { return false }
        var redrawnIDs: [String] = []
        for id in ids {
            guard let indexPath = dataSource.indexPath(for: id),
                  let cell = collectionView.cellForItem(at: indexPath) as? WorkspacesListCell else { continue }
            configure(cell, id)
            reconfigureCount += 1
            redrawnIDs.append(id)
        }
        #if DEBUG
        if !redrawnIDs.isEmpty { ListApplyProbe.shared.onValues?("workspaces", redrawnIDs, UIView.inheritedAnimationDuration > 0) }
        #endif
        return !redrawnIDs.isEmpty
    }

    /// The rows on screen and where each is laid out on screen (its top from the list's offset)
    /// and how tall: the layout's places, as the live structure reads them.
    private func shownGeometry() -> [String: (top: CGFloat, height: CGFloat)] {
        guard let collectionView, let dataSource, collectionView.window != nil else { return [:] }
        let offset = collectionView.contentOffset.y
        var places: [String: (top: CGFloat, height: CGFloat)] = [:]
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: indexPath),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            places[id] = (frame.minY - offset, frame.height)
        }
        return places
    }

    /// After rows on screen were redrawn in place: lays the list out now (the redrawn cells size
    /// themselves in this pass, not the next frame's), then each row still on screen whose place
    /// on screen or height changed animates from what it was, in screen space as the live
    /// structure's slides: a row that grew opens to its new height, and the rows it pushed slide
    /// down. Before, a status line coming to a row (a turn starting) moved every row below it by a
    /// line at once, and the row itself jumped to its new height.
    private func animateGeometry(from before: [String: (top: CGFloat, height: CGFloat)], carry: CopyCarry? = nil) {
        guard !before.isEmpty, let collectionView, let dataSource, !UIAccessibility.isReduceMotionEnabled else { return }
        Self.timed("ws.geo.layout") { UIView.performWithoutAnimation { collectionView.layoutIfNeeded() } }
        let offset = collectionView.contentOffset.y
        var rows: [(was: CGFloat, delta: CGFloat)] = []
        defer { endCopyCarry(carry, rows: rows) }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: indexPath), let was = before[id],
                  let cell = collectionView.cellForItem(at: indexPath),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
            let moved = was.top - (frame.minY - offset)
            let grew = was.height - frame.height
            rows.append((was: was.top, delta: moved))
            guard abs(moved) > 0.5 || abs(grew) > 0.5 else { continue }
            // The cell takes its laid-out frame first (UIKit may move it a pass later).
            UIView.performWithoutAnimation { cell.frame = frame }
            if abs(grew) > 0.5 { resize(cell, from: grew) }
            // The layer's center moves by the change of top and half the change of height.
            let centre = moved + grew / 2
            if abs(centre) > 0.5 { slide(cell.layer, from: centre, why: "grew") }
            geometrySlides += 1
        }
    }

    /// Rows on screen animated to a new place or height by a redraw in place (tests, the bench).
    private(set) var geometrySlides = 0

    /// Draws `layer` `delta` pt taller than it is and shrinks it to its height (a negative delta
    /// grows it), its content clipped to the height drawn while it does.
    private func resize(_ view: UIView, from delta: CGFloat) {
        let layer = view.layer
        let size = CABasicAnimation(keyPath: "bounds.size.height")
        size.isAdditive = true
        size.fromValue = delta
        size.toValue = 0
        size.duration = Self.structureDuration
        size.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        liveAnimationSerial += 1
        layer.add(size, forKey: WorkspacesListCell.liveAnimationPrefix + "resize.\(liveAnimationSerial)")
        layer.masksToBounds = true
        // Clipping only while it opens: a swipe's actions draw past the cell's bounds.
        let serial = liveAnimationSerial
        let timer = Timer(timeInterval: Self.structureDuration + 0.02, repeats: false) { [weak view] _ in
            MainActor.assumeIsolated {
                guard let layer = view?.layer, !(layer.animationKeys() ?? []).contains(where: { $0.hasPrefix(WorkspacesListCell.liveAnimationPrefix + "resize.") && $0 != WorkspacesListCell.liveAnimationPrefix + "resize.\(serial)" }) else { return }
                layer.masksToBounds = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? WorkspacesListCell, let id = dataSource?.itemIdentifier(for: indexPath) else { return }
        selfSized.insert(id)
        // (A live apply hands its own rows over itself, after its layout pass.)
        if !inLiveApply, !leavingCopies.isEmpty, let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame {
            _ = takeOverFromCopy(id, cell: cell, top: frame.minY)
        }
        if let last = shown[ObjectIdentifier(cell)], last.id == id, let item = items[id], Self.keepsCell(last.item, item) { return }
        configure(cell, id)
    }

    /// Whether a cell filled with `before` stays as it is for `after`: it shows the same.
    ///
    /// A workspace's value carries its place in its Mac's order, and one workspace opened or
    /// closed near the top of a 10,000-row sidebar moves the place of every row after it. Compared
    /// whole, every row of the list had changed: each cell on screen was filled again and its
    /// SwiftUI row ran again, 12 to 30 cells for each whole list a busy Mac sent, to draw what
    /// was there already. The list's own values (`items`) are always the new ones, so its swipe
    /// actions and menus act on the workspace as it is; a row's own actions read it when they run
    /// (`WorkspaceListRow`).
    nonisolated private static func keepsCell(_ before: WorkspacesListItem, _ after: WorkspacesListItem) -> Bool {
        before.looksLike(after)
    }

    struct Move: Equatable {
        var id: String
        var section: String
        /// The item it now goes before; nil: last in its section.
        var before: String?
    }

    /// The few moves that turn `old` into `new` when only a handful of items
    /// changed place (same sections, same items): each moved item, placed before
    /// its new successor. Nil when the change is bigger than that (a new snapshot).
    static func moves(from old: [ListSectionIDs], to new: [ListSectionIDs], limit: Int = 8) -> [Move]? {
        guard old.map(\.id) == new.map(\.id) else { return nil }
        var moves: [Move] = []
        for (before, after) in zip(old, new) where before.items != after.items {
            guard Set(before.items) == Set(after.items) else { return nil }
            // Items outside the longest run kept in order are the moved ones.
            let kept = Set(longestKeptRun(before.items, after.items))
            for (index, id) in after.items.enumerated() where !kept.contains(id) {
                moves.append(Move(id: id, section: after.id, before: index + 1 < after.items.count ? after.items[index + 1] : nil))
                if moves.count > limit { return nil }
            }
        }
        // Apply from the end, so each "before" item is already where it belongs.
        return moves.reversed()
    }

    /// The items both lists show that changed place, across sections (a row into Needs You, the
    /// rows of a big reorder): those outside the longest run kept in order.
    static func movedItems(from old: [ListSectionIDs], to new: [ListSectionIDs]) -> Set<String> {
        let before = old.flatMap(\.items), after = new.flatMap(\.items)
        let both = Set(before).intersection(after)
        let kept = longestKeptRun(before.filter(both.contains), after.filter(both.contains))
        return both.subtracting(kept)
    }

    /// The items of `new` that keep their relative order from `old`, found
    /// greedily: a moved item is one whose old position breaks the run.
    private static func longestKeptRun(_ old: [String], _ new: [String]) -> [String] {
        let position = Dictionary(old.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // Patience sorting over old positions in new order: the longest increasing subsequence.
        var tails: [Int] = []
        var tailIndex: [Int] = []
        var previous = Array(repeating: -1, count: new.count)
        for (index, id) in new.enumerated() {
            let value = position[id] ?? 0
            var low = 0, high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if tails[mid] < value { low = mid + 1 } else { high = mid }
            }
            if low > 0 { previous[index] = tailIndex[low - 1] }
            if low == tails.count { tails.append(value); tailIndex.append(index) } else { tails[low] = value; tailIndex[low] = index }
        }
        var run: [String] = []
        var cursor = tailIndex.last ?? -1
        while cursor >= 0 {
            run.append(new[cursor])
            cursor = previous[cursor]
        }
        return run.reversed()
    }

    private func configureRefresh(_ wanted: Bool) {
        guard let collectionView, wanted != (pullToRefresh != nil) else { return }
        if wanted {
            pullToRefresh = ListPullToRefresh(scrollView: collectionView) { [weak self] in
                await self?.actions?.refresh?()
            }
            collectionView.accessibilityRefresh = { [weak self] in self?.pullToRefresh?.accessibilityRefresh() ?? false }
        } else {
            pullToRefresh?.detach()
            pullToRefresh = nil
            collectionView.accessibilityRefresh = nil
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        coast = nil
        // The person took the list: a row to reveal whose pages have not come is let go.
        revealAfterPages = nil
        listPlace.listDragged()
        actions?.scrollBegan?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        lastScrolled = CACurrentMediaTime()
        noteStep(scrollView)
        pullToRefresh?.scrolled()
        sweepLeavingCopies(now: lastScrolled)
        knob.scrolled(byFinger: fingerMoves(scrollView))
        proxy.listScrolled(byFinger: fingerMoves(scrollView))
        fillUnderScreen()
        trickleHeights()
    }

    /// The list is moving under the person: a finger on it, or coasting. An offset change the
    /// list makes itself (an inset, a content-size change) is not scrolling.
    func isScrolling(now: CFTimeInterval) -> Bool {
        guard let view = collectionView else { return false }
        if fingerMoves(view) { return true }
        #if DEBUG
        // The rig scrolls from code, which sets no dragging flag.
        if ListApplyProbe.shared.codeDrivenScroll { return now - lastScrolled < Self.movingWindow }
        #endif
        return false
    }

    /// A finger moves the list: on it, or its coast (UIKit's flags; tests stand in for a finger,
    /// whose flags a test cannot set).
    var fingerMoves: @MainActor (UIScrollView) -> Bool = { $0.isTracking || $0.isDragging || $0.isDecelerating }

    /// How long after the last offset change the list still counts as moving.
    static let movingWindow: CFTimeInterval = 0.1

    // MARK: The row being read

    struct ReadingAnchor { var ids: [(id: String, delta: CGFloat)] }

    /// The rows on screen and where each starts relative to the scroll offset: the ones being
    /// read first, top first (at least half of each below the bars), then the rows only peeking
    /// under the bar; nil at the top of the list (there a new row shows at the top). After an
    /// apply, the first one still listed that did not move keeps its place: nothing off screen,
    /// and no row the reader is not looking at, moves what the reader sees.
    /// Also while the list is out of the window (another tab shown, a workspace pushed over it): it
    /// keeps applying what the Mac sends, and the person comes back to the rows they left. Then the
    /// rows are the layout's in the list's bounds (it lays out there but draws no cells).
    func readingAnchor() -> ReadingAnchor? {
        guard let collectionView, let dataSource, collectionView.bounds.height > 0 else { return nil }
        let offset = collectionView.contentOffset.y
        let top = offset + collectionView.adjustedContentInset.top
        // (The top of a window of pages that starts further down is not the list's top: the page
        // before it comes in above, and the rows on screen stay.)
        guard top > 0.5 || shownPagesStart > 0 else { return nil }
        var reading: [(id: String, delta: CGFloat)] = []
        var peeking: [(id: String, delta: CGFloat)] = []
        let shown: [IndexPath]
        if collectionView.window != nil {
            shown = collectionView.indexPathsForVisibleItems
        } else {
            collectionView.layoutIfNeeded()
            shown = (collectionView.collectionViewLayout.layoutAttributesForElements(in: collectionView.bounds) ?? [])
                .filter { $0.representedElementCategory == .cell }.map(\.indexPath)
        }
        for indexPath in shown.sorted() {
            guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame, frame.maxY > top,
                  let id = dataSource.itemIdentifier(for: indexPath) else { continue }
            if frame.midY > top { reading.append((id, frame.minY - offset)) } else { peeking.append((id, frame.minY - offset)) }
        }
        let ids = reading + peeking
        return ids.isEmpty ? nil : ReadingAnchor(ids: ids)
    }

    /// Keeps the anchor's first row that is still listed and not in `moved` where it was on screen.
    /// Moving the offset can bring rows on screen that the list then sizes (an estimate becomes a
    /// measured height), which moves the rows below them: the list lays out again and puts the row
    /// back, `restorePasses` times at most (a row moving into a new Needs You section above the
    /// reader under a finger moved it 9.33 pt with one pass).
    private func restore(_ anchor: ReadingAnchor, excluding moved: Set<String>) {
        guard let collectionView, let dataSource else { return }
        guard let kept = anchor.ids.first(where: { !moved.contains($0.id) && dataSource.indexPath(for: $0.id) != nil })
        else { return }
        let (id, delta) = (kept.id, kept.delta)
        let offsetBefore = collectionView.contentOffset.y
        restoreDepth += 1
        defer {
            restoreDepth -= 1
            if restoreDepth == 0 { moveLeavingCopies(by: collectionView.contentOffset.y - offsetBefore) }
        }
        // Where the offset must be for the row to sit `delta` below it, within the list's scroll range.
        func target() -> CGFloat? {
            guard let indexPath = dataSource.indexPath(for: id),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
            let minY = -collectionView.adjustedContentInset.top
            let maxY = max(minY, collectionView.contentSize.height - collectionView.bounds.height
                + collectionView.adjustedContentInset.bottom)
            // `length`: under a finger the list can be past its end (the scroll indicator pulled
            // past the end of its track), and the row stays where the finger has it: brought
            // within the end, the rows on screen moved 461 pt in the frame a page came in (the
            // busiest bench, its last page 37 rows, 2026-12-07). The system brings the list back
            // as the finger lifts.
            if indicatorMode == .length, collectionView.isTracking { return max(frame.minY - delta, minY) }
            return min(max(frame.minY - delta, minY), maxY)
        }
        var moves = 0
        for _ in 0..<Self.restorePasses {
            collectionView.layoutIfNeeded()
            guard let y = target() else { return }
            // Not `setContentOffset(_:animated:)`: a plain offset keeps a finger's drag and a coast going.
            guard abs(y - collectionView.contentOffset.y) > 0.25 else {
                if moves > 0 { anchoredApplyCount += 1 }
                return
            }
            collectionView.contentOffset.y = y
            moves += 1
        }
        anchoredApplyCount += 1
        // Still moving after the last pass: the row is where the last layout put it, and the
        // next apply or layout settles it. Counted (tests) and logged, never looped on.
        collectionView.layoutIfNeeded()
        if let y = target(), abs(y - collectionView.contentOffset.y) > 0.25 {
            unsettledRestoreCount += 1
            let passes = Self.restorePasses
            let off = Double(y - collectionView.contentOffset.y)
            restoreLog.error("the row being read did not settle in \(passes, privacy: .public) passes: \(off, privacy: .public) pt off")
        }
    }

    /// Layout passes a restore takes at most (each sizes the rows the last one brought on screen).
    static let restorePasses = 3
    /// Restores whose row was still off its place after `restorePasses` passes (tests).
    private(set) var unsettledRestoreCount = 0

    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        pullToRefresh?.scrolled()
        remeasureBottomInset()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        coast = nil
        knob.rested()
        applyDeferredOrder(ended: true)
        restWithinEnd()
    }

    /// The finger lifts with a speed: the list knows now how far it will coast, and prepares the
    /// pages on the way (`askForPages`).
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // `length`: a finger that lets go of the scroll indicator is no fling. The system hands
        // over the speed of the list under that finger, which is the finger's times the list's
        // length over the track's: 11 to 83 pt a millisecond after a finger that rested at the end
        // of the track (10,000 rows), with a landing place 5,400 to 36,900 pt up the list when its
        // last movement was up. The list does not go there: it stays, or comes back from past its
        // end. Read as a fling, pages before the last came within 65 ms of the lift, three at a
        // large text size, and the rows on screen moved 156 pt in a frame (2026-12-07). The two
        // are told apart by the finger's own way: on the list it moves the list against itself
        // (up the screen is down the list, the same speed), on the indicator with itself.
        if indicatorMode == .length, velocity.y * scrollView.panGestureRecognizer.velocity(in: nil).y > 0 {
            coast = nil
            return
        }
        guard velocity.y != 0 else {
            coast = nil
            return
        }
        coast = (velocity.y, coastClock(), scrollView.decelerationRate.rawValue)
        askForPages()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            coast = nil
            knob.rested()
            applyDeferredOrder(ended: true)
            restWithinEnd()
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        knob.rested()
        applyDeferredOrder(ended: true)
    }

    /// A tap on the status bar asks for the list's top: of a window of pages that starts further
    /// down, that is the first page, shown first (the list then starts at its top).
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard let pages = pageWindow, pages.lowerBound > 0, let page = actions?.page else { return true }
        pagesAskedAt = pages
        topAfterPages = true
        page(0..<1)
        return false
    }

    // MARK: Rows

    private func item(at indexPath: IndexPath) -> (String, WorkspacesListItem)? {
        guard let id = dataSource?.itemIdentifier(for: indexPath), let item = items[id] else { return nil }
        return (id, item)
    }

    private func swipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let (id, item) = item(at: indexPath) else { return nil }
        return actions?.swipe(id, item)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        // A finger on the list's own indicator is the indicator's, one that caught the list's coast
        // there too (`WorkspacesScrollKnob.pressed`): the row under it opens no menu.
        if knob.takes(point) { return nil }
        guard indexPaths.count == 1, let (id, item) = item(at: indexPaths[0]) else { return nil }
        switch item {
        case .row, .group: break
        default: return nil
        }
        // Built when it opens, from the list as it is then.
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            guard let self, let current = self.items[id] else { return nil }
            return self.actions?.menu(id, current)
        }
    }

    // MARK: Scrolling

    var visibleBottom: CGFloat {
        guard let collectionView else { return .infinity }
        return collectionView.bounds.height - collectionView.adjustedContentInset.bottom
    }

    /// Reveal Workspace in List for a row outside the pages shown: the row to put in the middle
    /// in the pass that brings its pages (`reveal(_:showing:)`, `applyPending`).
    private var revealAfterPages: String?

    /// Reveal Workspace in List for a row outside the pages shown: the owner is asked for
    /// `pages`, and the row is in the middle from the pass that shows them (`applyPending`), so
    /// the new pages never show at the place the list happened to be. (They did: the owner showed
    /// the pages and scrolled to the row a turn later. The pager took the place between for the
    /// reader's and turned a page before the scroll, so the list ended a page or two from the
    /// row, or on it after three page turns and frames with rows missing: 10,000 rows, rows
    /// 7,000, 20, 9,990 and 5,000 asked for in turn, 2026-12-06.)
    func reveal(_ itemID: String, showing pages: Range<Int>) {
        guard let page = actions?.page else { return }
        revealAfterPages = itemID
        // The list's own asks wait for the model that brings these pages.
        pagesAskedAt = pageWindow
        page(pages)
    }

    /// Puts `itemID` in the middle, in this pass with no scroll (its pages just came: there is
    /// nothing to scroll from), and flashes it. Twice: the rows that come on screen size
    /// themselves in the first pass, and a row's estimate is shorter than the row, which leaves
    /// the item below the middle.
    private func showRevealed(_ itemID: String) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: itemID) else { return }
        for _ in 0..<2 {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        flashRevealed(indexPath)
    }

    /// A press fill that fades on the item's cell.
    private func flashRevealed(_ indexPath: IndexPath) {
        guard let cell = collectionView?.cellForItem(at: indexPath) else { return }
        let fill = UIView(frame: cell.bounds)
        fill.backgroundColor = theme.colors.fillPressed.uiColor
        fill.isUserInteractionEnabled = false
        fill.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        fill.accessibilityIdentifier = "workspaces.revealed"
        cell.addSubview(fill)
        // A fade, not motion: kept under Reduce Motion too. The fill holds a moment first.
        UIView.animate(withDuration: 1.2, delay: 0.4, options: [.curveEaseOut], animations: { fill.alpha = 0 }) { _ in
            fill.removeFromSuperview()
        }
        UIAccessibility.post(notification: .layoutChanged, argument: cell)
    }

    /// The item in the middle of the list, then a press fill that fades on its cell.
    func reveal(_ itemID: String) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: itemID) else { return }
        let flash = { [weak self] in
            guard let self else { return }
            self.flashRevealed(indexPath)
        }
        // Reduce Motion: the list jumps there.
        guard !UIAccessibility.isReduceMotionEnabled else {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
            return flash()
        }
        let animator = theme.motion.smooth.animator()
        animator.addAnimations {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        animator.addCompletion { _ in flash() }
        animator.startAnimation()
    }

    func scrollTo(_ itemID: String, atTop: Bool, animated: Bool, completion: (() -> Void)?) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: itemID) else { completion?(); return }
        let position: UICollectionView.ScrollPosition = atTop ? .top : .bottom
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            collectionView.scrollToItem(at: indexPath, at: position, animated: false)
            collectionView.layoutIfNeeded()
            completion?()
            return
        }
        let animator = theme.motion.smooth.animator()
        animator.addAnimations {
            collectionView.scrollToItem(at: indexPath, at: position, animated: false)
            collectionView.layoutIfNeeded()
        }
        animator.addCompletion { _ in completion?() }
        animator.startAnimation()
    }
}
#endif
