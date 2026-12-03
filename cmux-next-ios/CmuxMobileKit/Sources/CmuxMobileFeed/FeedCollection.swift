#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxSpinner
import Observation
import OSLog
import SwiftUI
import UIKit

/// What the Feed screen reads from its list and asks of it.
@MainActor
@Observable
final class FeedListControl {
    /// The list shows its true top (within half a point, FEED-15).
    var atTop = true
    /// Events that arrived above the reader while they read below the top (the "N new" pill).
    var newAbove = 0
    /// A jump to the top (the pill's) is under way: the pill stays until it lands.
    var jumpingToTop = false
    /// The stacks shown open (`FeedStacks`), by their newest event's id. Folded is the default.
    @ObservationIgnored var expandedStacks: Set<String> = []
    @ObservationIgnored fileprivate weak var controller: FeedListController?

    func scrollToTop(animated: Bool = true) { controller?.scrollToTop(animated: animated) }
    func scrollTo(id: String, animated: Bool = true) { controller?.scrollTo(id: id, animated: animated) }
    #if DEBUG
    func demo(_ command: DemoDirector.Command) { controller?.demo(command) }
    #endif
}

/// The Feed's list (verify/feed-perf-20261022.md): a `UITableView` whose
/// rows are UIKit views only (`FeedRowCell`), with a diffable data source
/// keyed by event id. Work follows the screen, not the list: the table holds an
/// estimate for every row and asks the height of the rows it shows; a row's
/// layout (`FeedRowLayout`) is computed when the row comes near the screen
/// (UIKit's prefetch, about a screen ahead, off the main thread), kept until its
/// event, row state or width changes, and gives that row its exact height, so
/// scrolling a row in costs placing reused views and nothing else. A width
/// change lays out the rows on screen again, once; the rest when they come in.
/// A table (not a collection view with its own layout) so the rows get UIKit's own trailing swipe actions (`UIContextualAction`): the
/// system slide, full swipe, haptic and VoiceOver actions, as in Mail. The SwiftUI rows it replaced
/// built and measured a full view tree for each row that scrolled in, 14 to
/// 20 ms of main-thread work each.
struct FeedCollection: UIViewControllerRepresentable {
    let items: [FeedItem]
    let context: FeedRowContext
    let swipe: FeedSwipeCoordinator
    let control: FeedListControl
    /// The chips, the refresh error and the empty states above the events (the one SwiftUI part).
    let header: AnyView
    /// Changes when the header's height can (it is measured again).
    let headerSignature: AnyHashable
    /// Changes when what the header shows does at the same height (its cell redraws).
    let headerContent: AnyHashable

    func makeCoordinator() -> FeedListController {
        FeedListController(context: context, swipe: swipe, control: control)
    }

    func makeUIViewController(context: Context) -> FeedCollectionController {
        FeedCollectionController(collection: context.coordinator.makeView())
    }

    func updateUIViewController(_ controller: FeedCollectionController, context: Context) {
        // Read so the list updates when the newer stack empties with no row changed (its commit then
        // marks the window as the Feed's top again).
        _ = self.context.store.hasNewerOnDisk
        context.coordinator.update(items: items, header: header, signature: headerSignature, headerContent: headerContent)
        // Room under the last row for the New Task button that floats over the list's bottom (the
        // list owns its bottom inset: a keyboard over it replaces the room).
        context.coordinator.setBottomRoom(context.environment.cmuxMobileFloatingBottomRoom)
    }
}

/// Owns the content scroll view explicitly. A UIViewRepresentable nested in a
/// SwiftUI background can find an intermediate hosting controller instead of
/// the screen, leaving the navigation bar without its scroll edge treatment.
final class FeedCollectionController: UIViewController {
    let collection: FeedCollectionView

    init(collection: FeedCollectionView) {
        self.collection = collection
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() { view = collection }

    override func viewDidLoad() {
        super.viewDidLoad()
        collection.topEdgeEffect.style = .soft
        setContentScrollView(collection, for: .top)
        setContentScrollView(collection, for: .bottom)
    }
}

final class FeedCollectionView: UITableView {
    var onWidthChange: ((CGFloat) -> Void)?
    /// Runs the table's layout pass, keeping the reader's row where it was on screen (``FeedListController/keepReader(during:)``).
    var keepReader: ((() -> Void) -> Void)?
    /// Every layout pass (each scroll frame, a resize) and window change: the list grants web views to the
    /// rows that show (`FeedListController.syncWebBodies`).
    var onLayout: (() -> Void)?
    /// The list left or joined a window (the spare's timer stops when it leaves).
    var onWindowChange: ((Bool) -> Void)?
    private var lastWidth: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window != nil)
        onLayout?()
    }

    override func layoutSubviews() {
        if abs(bounds.width - lastWidth) > 0.5 {
            lastWidth = bounds.width
            let width = bounds.width
            // Not during this layout pass: the change applies snapshots and moves the offset.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated { self?.onWidthChange?(width) }
            }
        }
        let layout = {
            #if DEBUG
            // The shift probe tells the table's own offset moves (estimate swaps) from the scroll's.
            FeedShiftProbe.shared.tableLayout { super.layoutSubviews() }
            #else
            super.layoutSubviews()
            #endif
        }
        do {
            inLayout = true
            defer { inLayout = false }
            if let keepReader { keepReader(layout) } else { layout() }
        }
        // After the pass (#69446): the rows it placed take web views by where they are.
        onLayout?()
    }

    private var inLayout = false

    override var contentSize: CGSize {
        didSet {
            // A height the table took in outside a layout pass (a row measured late) shows at the next
            // pass, which keeps the reader's row: one is asked for. Inside a pass, that pass keeps it.
            if !inLayout, abs(contentSize.height - oldValue.height) > 0.25 { setNeedsLayout() }
            #if DEBUG
            FeedShiftProbe.shared.sizeSet(from: oldValue.height, to: contentSize.height, in: self)
            #endif
        }
    }

    #if DEBUG
    // The shift probe's stacks: who set the offset or the content height while the list was at rest.
    private var settingOffset = false
    override var contentOffset: CGPoint {
        willSet { settingOffset = true }
        didSet {
            settingOffset = false
            FeedShiftProbe.shared.offsetSet(from: oldValue.y, to: contentOffset.y, in: self)
        }
    }

    // And who moved the offset by a bounds set alone (UIKit moving it with the content).
    override var bounds: CGRect {
        didSet {
            guard !settingOffset, abs(bounds.origin.y - oldValue.origin.y) > 0.5 else { return }
            FeedShiftProbe.shared.boundsSet(from: oldValue.origin.y, to: bounds.origin.y, in: self)
        }
    }
    #endif
}

#if DEBUG
/// The frame recorder's display-link target (a link keeps its target; the list stays weak).
@MainActor private final class ShownFrameTarget: NSObject {
    weak var list: FeedListController?
    init(_ list: FeedListController) { self.list = list }
    @objc func frame(_ link: CADisplayLink) {
        guard let list else { return link.invalidate() }
        list.recordShownFrame(committed: false)
    }
}
#endif

@MainActor
final class FeedListController: NSObject, UITableViewDelegate, UITableViewDataSourcePrefetching, FeedRowCellDelegate {
    enum Section: Hashable { case header, events }
    static let headerID = "feed.header"
    /// How many rows before the end the next page of spilled events is read.
    static let loadOlderLead = 30
    /// A row's height before it is laid out (a one- or two-line event): the table sums estimates
    /// for the rows it has not shown instead of asking every row's height up front.
    static let estimatedRowHeight: CGFloat = 140

    let context: FeedRowContext
    let swipe: FeedSwipeCoordinator
    let control: FeedListControl
    private var store: FeedStore { context.store }

    private(set) var collectionView: FeedCollectionView?
    private var dataSource: FeedTableDataSource?
    private let layouts = FeedRowLayoutCache<FeedRowLayout>()
    private var states: [String: FeedRowState] = [:] { didSet { walkInputs &+= 1 } }
    private var items: [String: FeedItem] = [:] { didSet { walkInputs &+= 1 } }
    /// The events as the list shows them (the applied snapshot's order).
    private var shownOrder: [String] = []
    /// Newer events were on disk since the last apply (MEM-CAP): the list's first row is not the Feed's
    /// top until an apply with none lands, so the last page read back keeps the reader's row too.
    private var sawDeep = false
    /// A jump to the top asked for the newest (`finishJump`): they land at the top as at the Feed's.
    private var jumpReturn = false
    /// `pending` was taken from the store's rows with no newer events on disk: its commit shows the
    /// Feed's top (an older `pending` committed after the store took its last newer page does not).
    private var pendingShowsNewest = true
    /// A commit is applying its snapshot (``commit``).
    private var committing = false
    /// An edge request was skipped (the list behind the store, or moved by itself): the next commit,
    /// or the rest check, asks again.
    private var edgeSkipped = false
    /// When the last commit began: until a moment after, UIKit may put the update's offset back.
    private var committedAt: CFTimeInterval = 0
    /// What the edge requests decided, newest last (DEBUG; tests print it when a page or return is missing).
    private(set) var edgeLog: [String] = []
    #if DEBUG
    private func logEdge(_ line: @autoclosure () -> String) {
        edgeLog.append(line())
        if edgeLog.count > 60 { edgeLog.removeFirst(edgeLog.count - 60) }
    }
    #endif
    private var shownKeys: [String: FeedRowKey] = [:] { didSet { walkInputs &+= 1 } }
    /// `shownOrder` as a set, rebuilt only when the order changes.
    private var shownSet: Set<String> = []
    /// Each shown row's height (its shown layout's), so a commit reads no layout it did not change.
    private var shownHeights: [String: CGFloat] = [:]
    /// The latest events from the store, applied once per run-loop turn.
    private var pending: [FeedItem]? { didSet { walkInputs &+= 1 } }
    /// Changes whenever anything applyPending's walk of the events reads changes (the events, the
    /// rows' state, the shown rows' keys): a walk made at the same count, width and text size is still
    /// true, and the apply after a background layout batch reuses it (``lastWalk``).
    private var walkInputs = 0
    /// The last walk: each event's key and the events shown unchanged, and what it was made from.
    private var lastWalk: (inputs: Int, width: Int, textSize: String, keys: [(String, FeedRowKey)], unchanged: Set<String>)?
    /// The walk whose missing layouts a background batch has since stored (all of them).
    private var walkLaidOut: Int?
    /// The store's events as last given (before stacking): a fold line's tap stacks them again.
    private var latest: [FeedItem] = []
    /// The stacks among `latest` (`FeedStacks`): each fold line by its row id, and the stacks' newest events.
    private var folds: [String: FeedFold] = [:] { didSet { walkInputs &+= 1 } }
    private var stackHeads: Set<String> = []
    /// The next commit is a fold line's toggle: its rows come and go with the table's own row animation.
    private var animatesNextCommit = false
    private var applyScheduled = false
    /// FEED-15: rows that arrived while the person dragged or the list decelerated wait for rest
    /// (one apply then, with the reader's row kept in place): a correction set while UIKit moves the
    /// offset itself is undone by the gesture or the deceleration, and the row being read jumps.
    private var heldUntilRest = false
    /// The held rows the pill counts now (moved into its count by the apply at rest).
    private var heldCounted = 0
    /// A header re-measure that came while the list moved off the top: done at rest.
    private var headerHeld = false
    /// When UIKit last moved the offset itself (a drag, a deceleration, a bounce): not the list's own
    /// restore. A list that moved this recently is not at rest, whatever its flags say.
    private var lastMotion: CFTimeInterval = 0
    /// The list sets the offset itself (`restore`): that is no motion.
    private var restoringOffset = false
    /// How long UIKit must have left the offset alone before what waited applies (three frames).
    static let restQuiet: CFTimeInterval = 0.05
    /// Layouts computed off the main thread, one batch at a time.
    private let queue = DispatchQueue(label: "dev.cmux.mobile.feed-layout", qos: .userInitiated)
    private var batchInFlight = false
    private var header = AnyView(EmptyView())
    private var headerSignature: AnyHashable?
    private var headerContent: AnyHashable?
    private var headerHeight: CGFloat = 0
    private let headerSizer = UIHostingController(rootView: AnyView(EmptyView()))
    private var width: CGFloat = 0
    private var scale: CGFloat = 3
    private var textSize: String { collectionView?.traitCollection.preferredContentSizeCategory.rawValue ?? UIContentSizeCategory.large.rawValue }
    /// The Feed has not scrolled for a moment: rows on screen may take a web view (`syncWebBodies`).
    private(set) var rowsSettled = true
    /// Rows the list lets hold a web view now (`syncWebBodies`).
    private let webRows = NSHashTable<FeedRowCell>.weakObjects()
    /// Web bodies measured ahead whose heights wait for the next run-loop turn (`measuredAhead`).
    private var measuredAheadIDs: Set<String> = []
    private var lastScroll: CFTimeInterval = 0
    private var settleTask: Task<Void, Never>?
    private var replyChats: [String: AgentChatStore] = [:]
    private var previousRead: [String: Bool] = [:]
    /// Every event id the list has shown this session (the "N new" pill counts others only).
    private var everShown: Set<String> = []
    /// Snapshots applied (tests and the rig read it).
    private(set) var applyCount = 0
    /// Event rows whose height the table asked for (`heightForRowAt`).
    private(set) var heightQueries = 0
    /// Event rows whose estimate the table asked for (`estimatedHeightForRowAt`). Diagnostic, with no
    /// budget: UIKit asks every row's on a load or a rebuilt section. An estimate that laid a row out
    /// would break `FeedVisibleRowsTests`' layout budget, which stays flat from 1,000 rows to 10,000.
    private(set) var estimateQueries = 0
    /// Row layouts built (`FeedRowLayout.make`), on the main thread or off it.
    private(set) var rowsLaidOut = 0
    /// Of ``rowsLaidOut``, the rows UIKit's prefetch asked for (``tableView(_:prefetchRowsAt:)``), laid
    /// out off the main thread: rows around the screen, whenever UIKit's update cycle has idle time
    /// (`-[UITableView _updateCycleIdleUntil:]`), so a pass may or may not include them.
    private(set) var rowsPrefetched = 0
    #if DEBUG
    /// The main thread's CPU time (seconds) in UIKit's prefetch: the handler and the hop back that
    /// stores its layouts. The layouts themselves are built on `queue` (``prefetchBuildCPU``, that
    /// thread's CPU time); ``prefetchLaidOutOnMain`` counts any built on the main thread (none).
    private(set) var prefetchMainCPU: Double = 0
    private(set) var prefetchBuildCPU: Double = 0
    private(set) var prefetchLaidOutOnMain = 0
    #endif
    /// Event rows handed to a snapshot's `reconfigureItems`.
    private(set) var rowsReconfigured = 0
    /// Event cells the cell provider bound to a layout.
    private(set) var cellsConfigured = 0
    /// Whether the list moves at once, not animated (Reduce Motion); a test sets it.
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// A snapshot or a layout batch is still on its way, or a change waits for rest (rows, a header
    /// re-measure, web body heights): the list does not show what it was given yet. Tests wait for it; no
    /// product code reads it. A change waits for rest while UIKit moves the offset, a finger is down, or
    /// for `restQuiet` after any scroll callback, a programmatic one too; the rest check then applies it
    /// (`FeedHeldApplyTests`).
    var hasPendingWork: Bool {
        applyScheduled || batchInFlight || heldUntilRest || headerHeld || !heldHeights.isEmpty || heldBatchBuilding || restTimer != nil
    }
    #if DEBUG
    /// The main thread's CPU time (its own: preemption and waits are not counted), in seconds, in the
    /// list's apply path (applyPending, commit, the background layouts' hop back: the layout passes it
    /// forces included) and in the table's other layout passes: FeedApplyCostTests reads them, and adds
    /// them (a pass is in one or the other, never both). Instruments shows the same spans as the
    /// `feed-list` signpost intervals `FeedApply` and `FeedLayout`.
    private(set) var applyCPU: Double = 0
    private(set) var layoutCPU: Double = 0
    /// Of ``applyCPU``, the layout passes the apply forced (a restore's `layoutIfNeeded`).
    private(set) var layoutInApplyCPU: Double = 0
    /// The table's layout passes (``keepReader(during:)``).
    private(set) var layoutPasses = 0
    /// An apply is on the stack: its layout passes count in its time.
    private var applying = false
    /// When the last commit ran (FeedApplyCostTests: an arrival's time until the table has it).
    private(set) var lastCommitAt: CFTimeInterval = 0
    static func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
    #endif
    static let signposter = OSSignposter(subsystem: "dev.cmux.mobile", category: "feed-list")
    /// Changed rows above the screen are laid out before they show (FEED-15). Off only in
    /// FeedApplyCostTests, to measure the rule's cost against the one before it.
    var laysOutRowsAboveScreen = true
    /// At most this many changed rows above the screen are laid out before a change shows (beyond the
    /// near ones): a rename re-keys every event of a tab or a workspace, and the change waited on hundreds
    /// of layouts. Past it, those rows come in at their last layout's height (``applyPending()``).
    static let aboveLayoutLimit = 48
    /// The layout pass keeps the reader's row (``keepReader(during:)``). Off only in FeedReaderStaysTests,
    /// to show its case moves the reader without it.
    var keepsReaderInLayout = true
    /// A prefetch is laying rows out off the main thread (tests wait for it).
    var isPrefetching: Bool { !prefetching.isEmpty }

    init(context: FeedRowContext, swipe: FeedSwipeCoordinator, control: FeedListControl) {
        self.context = context
        self.swipe = swipe
        self.control = control
        super.init()
        control.controller = self
        headerSizer.sizingOptions = []
        headerSizer.view.backgroundColor = .clear
        observeSwipe()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    // MARK: Building the view

    func makeView() -> FeedCollectionView {
        let view = FeedCollectionView(frame: .zero, style: .plain)
        view.backgroundColor = .cmuxMobileBackground
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.contentInsetAdjustmentBehavior = .automatic
        view.accessibilityIdentifier = "feed.list"
        // Rows draw their own divider; a row is not selected (its parts are the buttons).
        view.separatorStyle = .none
        view.allowsSelection = false
        view.cellLayoutMarginsFollowReadableWidth = false
        view.sectionHeaderTopPadding = 0
        // An estimate for rows not shown yet; a shown row's height is its layout's (heightForRowAt).
        // With no estimate (0) the table asked every row's height on each load and height change.
        view.estimatedRowHeight = Self.estimatedRowHeight
        view.estimatedSectionHeaderHeight = 0
        view.estimatedSectionFooterHeight = 0
        view.sectionHeaderHeight = 0
        view.sectionFooterHeight = 0
        view.delegate = self
        view.prefetchDataSource = self
        view.register(UITableViewCell.self, forCellReuseIdentifier: Self.headerID)
        view.register(FeedFoldCell.self, forCellReuseIdentifier: FeedFoldCell.reuseID)
        // Row cells are not registered: the provider takes one from the reuse pool, else the spare
        // made before the first scroll (`spare`), else a new one.
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            Task { @MainActor in
                await self?.store.refresh()
                refresh?.endRefreshing()
            }
        }, for: .valueChanged)
        view.refreshControl = refresh
        let catcher = FeedJumpTouchCatcher(target: self, action: #selector(touchDuringJump(_:)))
        catcher.isArmed = { [weak self] in self?.jumpingToTop ?? false }
        view.addGestureRecognizer(catcher)
        view.onWidthChange = { [weak self] width in self?.widthChanged(width) }
        view.onLayout = { [weak self] in self?.syncWebBodies() }
        view.onWindowChange = { [weak self] inWindow in
            guard let self else { return }
            if inWindow { self.scheduleSpare() } else { self.cancelSpareTimer() }
        }

        dataSource = FeedTableDataSource(tableView: view) { [weak self] tableView, indexPath, id in
            MainActor.assumeIsolated { () -> UITableViewCell in
                guard indexPath.section != 0 else {
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.headerID, for: indexPath)
                    cell.selectionStyle = .none
                    cell.backgroundColor = .clear
                    if let self { cell.contentConfiguration = UIHostingConfiguration { self.header }.margins(.all, 0) }
                    return cell
                }
                if FeedStacks.isFold(id) {
                    let cell = tableView.dequeueReusableCell(withIdentifier: FeedFoldCell.reuseID, for: indexPath)
                    guard let self, let fold = cell as? FeedFoldCell, let layout = self.layout(for: id) else { return cell }
                    fold.onToggle = { [weak self] id in self?.toggleStack(fold: id) }
                    fold.apply(layout)
                    return fold
                }
                let row = (tableView.dequeueReusableCell(withIdentifier: FeedRowCell.reuseID) as? FeedRowCell)
                    ?? self?.takeSpare(for: id, at: indexPath) ?? self?.newRowCell() ?? FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
                guard let self, let layout = self.layout(for: id) else { return row }
                row.delegate = self
                self.cellsConfigured += 1
                row.apply(layout, item: self.items[id])
                row.leadsStack = self.stackHeads.contains(id)
                return row
            }
        }
        collectionView = view
        view.keepReader = { [weak self] layout in
            guard let self else { return layout() }
            self.keepReader(during: layout)
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHOWN_FRAMES"] == "1" { recordShownFrames() }
        FeedShiftProbe.shared.attach(view, rowCount: { [weak view] in
            guard let view, view.numberOfSections > 1 else { return 0 }
            return view.numberOfRows(inSection: 1)
        }, rowTops: { [weak view] in
            guard let view, let source = view.dataSource as? FeedTableDataSource else { return [] }
            return (view.indexPathsForVisibleRows ?? []).compactMap { path in
                guard path.section == 1, let id = source.itemIdentifier(for: path), !FeedStacks.isFold(id) else { return nil }
                return (id, view.rectForRow(at: path).minY)
            }
        })
        #endif
        scale = view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : 3
        view.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (view: FeedCollectionView, _: UITraitCollection) in
            guard let self else { return }
            self.headerSizer.traitOverrides.preferredContentSizeCategory = view.traitCollection.preferredContentSizeCategory
            // Not during the trait change's layout pass: both apply snapshots.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    self?.measureHeader()
                    self?.relayoutAll()
                }
            }
        }
        followMinuteClock()
        #if DEBUG
        if FeedStressRig.shared.config.autoscrollPasses != nil { FeedScreenRig.scroller.attach(view) }
        if FeedReturnProbe.nonce != nil { FeedReturnProbe.attach(self) }
        #endif
        return view
    }

    /// Row times redraw on the shared minute clock's tick, which pauses in the
    /// background and ticks at once on return (no timer of the Feed's own).
    private func followMinuteClock() {
        withObservationTracking {
            _ = MinuteClock.shared.now
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.visibleCells.forEach { $0.refreshTime() }
                self.followMinuteClock()
            }
        }
    }

    /// The row cells the table shows, as its display callbacks name them (willDisplay, didEndDisplaying).
    /// Never the table's `visibleCells` or `cellForRow(at:)`: both end what a table update left pending
    /// (`-[UITableView _updateVisibleCellsImmediatelyIfNecessary]`), and a read inside an apply set the
    /// offset that keeps the first row by its index while the update ran (FEED-15 RestJustBelowTop,
    /// aee7db2c: "offset -455.3 to -104"). The table's row geometry (`indexPathsForVisibleRows`,
    /// `rectForRow(at:)`, `indexPathForRow(at:)`) ends nothing and is read freely.
    private var shownCells: [ObjectIdentifier: FeedRowCell] = [:]
    private var visibleCells: [FeedRowCell] { Array(shownCells.values) }
    /// How many cells the list's own record holds (tests: an accessibility walk adds none for rows off screen).
    var shownCellCount: Int { shownCells.count }

    // MARK: Store updates

    func update(items next: [FeedItem], header: AnyView, signature: AnyHashable, headerContent content: AnyHashable) {
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { FeedCellTiming.log("update y=\(Int(collectionView?.contentOffset.y ?? 0))", t0) }
        #endif
        self.header = header
        if signature != headerSignature {
            headerSignature = signature
            headerContent = content
            if let view = collectionView, holdsForScroll(view) {
                headerHeld = true
                watchForRest()
            } else {
                measureHeader()
            }
        } else if content != headerContent {
            // A chip's count changed: the header cell reads its view again, at the same height.
            headerContent = content
            reconfigureHeader()
        }
        // The diffable source refuses a repeated id: keep the first (the store's order is newest first).
        var seen = Set<String>()
        latest = next.filter { seen.insert($0.id).inserted }
        stack()
        guard !applyScheduled else { return }
        applyScheduled = true
        // Every write of this run-loop turn (a burst from the Mac) becomes one snapshot.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.applyPending() }
        }
    }

    /// Folds each chat's run of events in `latest` into its newest event and a fold line; the result is `pending`.
    private func stack() {
        // A row whose reply is being written, or could not be sent, is never folded away.
        let open = Set(states.lazy.filter { $0.value.replying || $0.value.replyFailure != nil }.map(\.key))
        let stacks = FeedStacks(latest, expanded: &control.expandedStacks, open: open)
        folds = stacks.folds
        stackHeads = stacks.heads
        // A folded event is known, not new: showing it later (the stack opened) never counts for the "N new" pill.
        everShown.formUnion(stacks.hidden)
        // So is an event read back from disk at the end (`loadOlder`): it was spilled before the list showed it.
        everShown.formUnion(store.takeReadBack())
        pending = stacks.rows
        pendingShowsNewest = store.newerOnDisk == 0 && latest.first?.id == store.visibleItems.first?.id
            && latest.last?.id == store.visibleItems.last?.id
    }

    /// A fold line was tapped: its stack's older events show under it, or fold away again.
    private func toggleStack(fold id: String) {
        guard let head = FeedStacks.head(ofFold: id) else { return }
        setStack(head: head, expanded: !control.expandedStacks.contains(head))
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setStack(head: String, expanded: Bool) {
        guard stackHeads.contains(head), control.expandedStacks.contains(head) != expanded else { return }
        // Rows that waited for rest show first, with the reader's row kept: the toggle's own commit
        // animates and keeps no anchor, so rows it carried in above would move the list (SH-11).
        if heldUntilRest, let view = collectionView, !isMoving(view) { releaseHeld() }
        if expanded { control.expandedStacks.insert(head) } else { control.expandedStacks.remove(head) }
        stack()
        animatesNextCommit = true
        applyScheduled = true
        applyPending()
        // Held for rest: it applies with the rest, its rows kept in place, not animated.
        if heldUntilRest { animatesNextCommit = false }
    }

    private func measureHeader() {
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { FeedCellTiming.log("measureHeader", t0) }
        #endif
        guard width > 0 else { return }
        headerSizer.rootView = header
        let height = ceil(headerSizer.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        guard abs(height - headerHeight) > 0.5 else {
            reconfigureHeader()
            return
        }
        // Any re-measure off the top keeps the reader's row (a refresh error, the sync state, the
        // needs-you chip change the header's height).
        let anchor = !syncAtTop() && !jumpingToTop && !atOffsetTop(collectionView) ? visibleAnchor() : nil
        #if DEBUG
        FeedShiftProbe.shared.did("header \(Int(headerHeight))->\(Int(height))\(anchor == nil ? " no anchor" : "")")
        #endif
        headerHeight = height
        listPlaced = true
        reconfigureHeader()
        // The table reads the header's new height.
        UIView.performWithoutAnimation {
            keptAnchor = anchor
            collectionView?.performBatchUpdates(nil) { [weak self] _ in self?.restoreAfterUpdate() }
        }
        if let anchor { restore(anchor) }
    }

    private func reconfigureHeader() {
        guard let dataSource, dataSource.snapshot().indexOfItem(Self.headerID) != nil else { return }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems([Self.headerID])
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// The row's layout key. The read flag and the time are drawn, not laid out, so a read
    /// on the Mac (several a second) redraws the dot without laying the row out again.
    private func key(for item: FeedItem) -> FeedRowKey {
        var laidOut = item
        laidOut.isRead = false
        laidOut.createdAt = .distantPast
        return FeedRowKey(item: laidOut, state: state(for: item.id), width: Int(width.rounded()), textSize: textSize)
    }

    /// The row's state as its layout reads it: the person's, or for a fold line its stack's count and whether it is open.
    private func state(for id: String) -> FeedRowState {
        if let fold = folds[id] { return FeedRowState(fold: fold) }
        return states[id] ?? FeedRowState()
    }

    private var styles: NativeTextStyles { NativeTextStyles(category: UIContentSizeCategory(rawValue: textSize)) }

    private func layout(for id: String) -> FeedRowLayout? {
        guard let item = items[id] else { return nil }
        let key = key(for: item)
        return layouts.value(for: key) { makeLayout(key) }
    }

    /// Builds one row's layout on the main thread.
    private func makeLayout(_ key: FeedRowKey) -> FeedRowLayout {
        rowsLaidOut += 1
        return FeedRowLayout.make(key, styles: styles, scale: scale)
    }

    private func applyPending() {
        let interval = Self.signposter.beginInterval("FeedApply")
        defer { Self.signposter.endInterval("FeedApply", interval) }
        #if DEBUG
        let t0 = CACurrentMediaTime(), cpu0 = Self.threadCPU(), wasApplying = applying
        applying = true
        defer {
            applying = wasApplying
            if !wasApplying { applyCPU += Self.threadCPU() - cpu0 }
            FeedCellTiming.log("applyPending y=\(Int(collectionView?.contentOffset.y ?? 0))", t0)
        }
        #endif
        applyScheduled = false
        guard let next = pending, width > 0, let view = collectionView else { return }
        if holdsForScroll(view) {
            if !heldUntilRest { trace("held while scrolling at \(Int(view.contentOffset.y))") }
            heldUntilRest = true
            countHeld(next)
            watchForRest()
            return
        }
        // At the very top (or in a jump to it) what waited shows now, at the top, as any arrival there.
        if heldUntilRest { dropHold() }
        // A pending question's card shows its saved draft (a relaunch keeps a partly answered question
        // where the person left it); a question answered or cancelled keeps no card state or draft.
        for item in next {
            guard case .question(let question) = item.kind else { continue }
            if question.isPending {
                if let was = states[item.id]?.question {
                    var state = was
                    state.update(question)
                    if state != was { states[item.id, default: FeedRowState()].question = state }
                } else if let draft = QuestionDraftStore.shared.draft(for: question.id) {
                    states[item.id, default: FeedRowState()].question = draft.restore(into: question)
                }
            } else if states[item.id]?.question != nil {
                states[item.id]?.question = nil
                QuestionDraftStore.shared.clear(question.id)
            }
        }
        // A row whose event and state did not change keeps the key it is shown with: no copy, no
        // compare, no cache lookup (a live change touches one row; the store republishes all 300).
        var unchanged = Set<String>()
        let widthKey = Int(width.rounded()), size = textSize
        let keys: [(String, FeedRowKey)]
        let reused: Bool
        if !relayingOut, let walk = lastWalk, walk.inputs == walkInputs, walk.width == widthKey, walk.textSize == size {
            // The apply after a background batch: nothing the walk read has changed since.
            keys = walk.keys
            unchanged = walk.unchanged
            reused = true
        } else {
            keys = next.map { item in
                if !relayingOut, let shown = shownKeys[item.id], let old = items[item.id], shown.width == widthKey, shown.textSize == size,
                   shown.state == state(for: item.id), old == item {
                    unchanged.insert(item.id)
                    return (item.id, shown)
                }
                return (item.id, key(for: item))
            }
            reused = false
            lastWalk = relayingOut ? nil : (walkInputs, widthKey, size, keys, unchanged)
        }
        if relayingOut {
            // A width or text size change: the rows on screen are laid out again here, once, and
            // reconfigured; every other row when it scrolls in (heightForRowAt, prefetch).
            relayingOut = false
            let mounted = mountedIDs()
            for (id, key) in keys where mounted.contains(id) && layouts.cached(key) == nil { layouts.store(makeLayout(key), for: key) }
            commit(next, keys: keys, relayout: mounted)
            return
        }
        // Changed rows near the screen (one screen above and below) are laid out off the main thread before
        // the change shows, and so is every changed row above the screen, up to ``aboveLayoutLimit`` of them
        // (FEED-15): a row above the screen left at the table's 140 pt guess took its height later, in the
        // table's own layout pass (`_applyContentSizeDeltaImmediately`: an accessibility walk, a scroll), and
        // moved every row on screen by its height less 140 (aee7db2c). Past the limit (a rename re-keys every
        // event of a tab or a workspace) only the near rows are: the change waited on hundreds of layouts. The
        // rest come in at their last layout's height (``tableView(_:estimatedHeightForRowAt:)``), and the layout
        // pass keeps the reader's row when the table takes their heights (``keepReader(during:)``). It is the
        // same one walk of `keys` as before: a changed row before the first row on screen is above it, and only
        // the changed rows are laid out, never the unchanged rows above.
        // A first load shows at once: the table asks the heights of the rows it shows, and those are laid out then.
        // A batch has stored every layout this walk missed: nothing to look up again.
        if !shownOrder.isEmpty, !(reused && walkLaidOut == walkInputs) {
            let near = nearIDs(next)
            // Changed rows before the first row on screen are above it, when that row stays in the list
            // (else none is known to be above the reader: a filter switch lays out what is near, as before).
            let firstOnScreen = laysOutRowsAboveScreen ? firstRowOnScreen() : nil
            var above: [FeedRowKey] = [], passedFirst = false
            var missing: [FeedRowKey] = []
            for (id, key) in keys {
                if id == firstOnScreen { passedFirst = true }
                guard !unchanged.contains(id), layouts.cached(key) == nil else { continue }
                if near.contains(id) { missing.append(key) } else if !passedFirst, firstOnScreen != nil { above.append(key) }
            }
            if passedFirst, above.count <= Self.aboveLayoutLimit { missing += above }
            if !missing.isEmpty { computeInBackground(missing, walk: walkInputs); return }
        }
        commit(next, keys: keys, unchanged: unchanged)
    }

    /// The event rows the table shows now (it keeps cells for these only).
    private func mountedIDs() -> Set<String> {
        guard let collectionView, let dataSource else { return [] }
        return Set((collectionView.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.compactMap { dataSource.itemIdentifier(for: $0) })
    }

    /// The first event row with any part on screen (rows before it in the order are wholly above it).
    private func firstRowOnScreen() -> String? {
        guard let collectionView, let dataSource else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let rows = (collectionView.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        return rows.first { collectionView.rectForRow(at: $0).maxY > top }.flatMap { dataSource.itemIdentifier(for: $0) }
    }

    /// The rows on screen and one screen above and below them, read at their places in `next` and in
    /// the shown order (a row inserted above shifts the places; the shown order still names the rows on screen).
    private func nearIDs(_ next: [FeedItem]) -> Set<String> {
        let rows = (collectionView?.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map(\.row)
        guard let first = rows.min(), let last = rows.max() else { return [] }
        let span = last - first + 1
        let low = max(0, first - span), high = last + span
        var near = Set<String>()
        if low < next.count { for item in next[low ..< min(next.count, high + 1)] { near.insert(item.id) } }
        if low < shownOrder.count { near.formUnion(shownOrder[low ..< min(shownOrder.count, high + 1)]) }
        return near
    }

    /// `walk`: the walk the keys came from (``walkInputs``); if nothing it read changed by the time
    /// the layouts come back, they are all stored and the apply reuses the walk.
    private func computeInBackground(_ keys: [FeedRowKey], walk: Int) {
        guard !batchInFlight else { return }
        batchInFlight = true
        rowsLaidOut += keys.count
        let styles = styles, scale = scale
        queue.async { [weak self] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    #if DEBUG
                    let cpu0 = Self.threadCPU()
                    #endif
                    self.batchInFlight = false
                    if self.walkInputs == walk {
                        // Nothing changed meanwhile: every layout is for a key the walk still holds.
                        for layout in built { self.layouts.store(layout, for: layout.key) }
                        self.walkLaidOut = walk
                    } else {
                        // A layout for a key that changed meanwhile is dropped (a newer one is or will be cached).
                        let current = Dictionary((self.pending ?? []).map { ($0.id, self.key(for: $0)) }, uniquingKeysWith: { first, _ in first })
                        for layout in built where current[layout.key.item.id].map({ $0 == layout.key }) ?? true {
                            self.layouts.store(layout, for: layout.key)
                        }
                    }
                    #if DEBUG
                    // applyPending counts its own time.
                    self.applyCPU += Self.threadCPU() - cpu0
                    #endif
                    self.applyScheduled = true
                    self.applyPending()
                    // A page request skipped while this batch ran goes now.
                    self.checkEdgePages()
                }
            }
        }
    }

    /// Applies `next` to the list: a new snapshot when the order changed, else a reconfigure of
    /// the rows whose layout key changed, keeping the row under the reader's eyes in place.
    /// `mounted`: a relayout (width or text size); only these rows (on screen) are reconfigured.
    private func commit(_ next: [FeedItem], keys: [(String, FeedRowKey)], relayout mounted: Set<String>? = nil, unchanged: Set<String> = []) {
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { FeedCellTiming.log("commit n=\(next.count)", t0) }
        #endif
        guard let dataSource, let collectionView else { return }
        // The rows shown while the snapshot goes in (before the reader's row is put back) are not
        // where the reader is: no page is asked for from them (`requestEdgePages`).
        let wasCommitting = committing
        committing = true
        committedAt = CACurrentMediaTime()
        // A fold line on screen near the end that took more rows (a page folded into it) is shown
        // again as far as paging goes: it gets no willDisplay, and without this the list stops there.
        var reshownNearEnd: Int?
        defer {
            committing = wasCommitting
            if let row = reshownNearEnd { requestEdgePages(top: row, end: row) }
            // Once this update is over and the list rests, the edges are checked from where the reader
            // is (a request skipped meanwhile, or rows this commit brought on screen, ask then).
            if edgeSkipped, store.olderOnDisk > 0 || store.newerOnDisk > 0 { watchForRest() }
        }
        lastWalk = nil
        walkLaidOut = nil
        #if DEBUG
        ListApplyProbe.shared.applied("feed")
        lastCommitAt = CACurrentMediaTime()
        #endif
        var plan = FeedListPlan(oldOrder: shownOrder, shown: shownKeys, new: keys, unchanged: unchanged)
        if let mounted { plan.reconfigure = plan.reconfigure.filter { mounted.contains($0) } }
        for item in next where !unchanged.contains(item.id) { items[item.id] = item }
        // Read flags change no layout: those rows redraw their dot and actions in place.
        let reconfiguring = Set(plan.reconfigure)
        var redraw: [String] = []
        for item in next where !unchanged.contains(item.id) {
            if !reconfiguring.contains(item.id), let was = previousRead[item.id], was != item.isRead { redraw.append(item.id) }
            previousRead[item.id] = item.isRead
        }
        defer {
            for id in redraw { if let item = items[id] { cell(id)?.redraw(item) } }
            // A row that now leads a stack (or no longer does) hides or shows its divider in place.
            // The cells from the list's own record, never the table's (``shownCells``).
            for cell in visibleCells { if let id = cell.layout?.key.item.id { cell.leadsStack = stackHeads.contains(id) } }
        }
        let animated = animatesNextCommit && !reducesMotion() && mounted == nil
        animatesNextCommit = false
        guard !plan.isEmpty || mounted != nil || dataSource.snapshot().numberOfSections == 0 else {
            // The newer stack emptied with no row to show (its pages were gone, or every row was known):
            // the list's first row is the Feed's top again.
            if settleNewest() { syncAtTop() }
            return
        }
        listPlaced = true
        // A jump to the top in flight keeps no anchor: restoring one would set the offset and cut the
        // jump's animation short wherever it was (the pill then left the person mid-list).
        // A fold line's toggle keeps no anchor either: its rows come and go below it, under the table's animation.
        let keepsPlace = !(syncAtTop() || jumpingToTop || animated)
        // The reader's row is kept (``readerRow(changing:)``): a changed row the top edge cuts grows or shrinks
        // above it (keeping that row's top moved every row on screen by its change, FEED-15: 210 pt, "apply +0 re1").
        var anchor = keepsPlace ? readerRow(changing: reconfiguring) : nil
        // At the true top while deep (the window's top is not the Feed's), a place is kept only for rows
        // coming in above the reader's row (a newer page read back, FEED-15). Rows measured there
        // otherwise pushed the list off its top (fleet run at 56415354: 13 pt).
        if let kept = anchor, atOffsetTop(collectionView) {
            let inserted = Set(plan.inserted)
            if !keys.prefix(while: { $0.0 != kept.id }).contains(where: { inserted.contains($0.0) }) { anchor = nil }
        }
        // Shown rows that change above the reader's row (a change that starts above the visible top: a permission
        // resolved above the screen; or a cut row's whole change) move the list first by what they gain, as in
        // ``refreshRows``, so the table's update begins where it must end.
        let gains = keepsPlace && mounted == nil && !reconfiguring.isEmpty
            ? gainsAbove(keys.filter { reconfiguring.contains($0.0) }.map { ($0.0, layouts.cached($0.1)) }, reader: anchor?.id) : [:]
        // The row kept is one of them (no other row on screen): its top moves with the list.
        if let id = anchor?.id, let own = gains[id] { anchor?.delta -= own }
        let shift = gains.values.reduce(0, +)
        #if DEBUG
        FeedShiftProbe.shared.did("apply +\(plan.inserted.count) re\(plan.reconfigure.count)\(plan.orderChanged ? " order" : "")\(anchor == nil ? " no anchor" : "")\(animated ? " animated" : "")\(mounted != nil ? " relayout" : "")\(shift != 0 ? String(format: " above %+.1f", shift) : "")")
        #endif
        let previousOrder = shownOrder
        let previousSet = shownSet
        shownOrder = next.map(\.id)
        if plan.orderChanged { shownSet = Set(shownOrder) }
        if plan.orderChanged || mounted != nil {
            shownKeys = Dictionary(keys, uniquingKeysWith: { first, _ in first })
        }
        // Each changed row's height, from the layout of the key it is shown with. A row with no layout
        // yet (one far from the screen) keeps no height: the table asks it when the row comes in, and until
        // then its estimate is its last layout's height. A relayout forgets every height but the rows on
        // screen (laid out again in applyPending).
        if mounted != nil { shownHeights.removeAll(keepingCapacity: true) }
        var heightChanged = mounted != nil
        for (id, key) in keys where !unchanged.contains(id) {
            shownKeys[id] = key
            guard mounted?.contains(id) ?? true, let layout = layouts.cached(key) else {
                if shownHeights.removeValue(forKey: id) != nil { heightChanged = true }
                continue
            }
            if let old = shownHeights[id], abs(old - layout.height) > 0.25 { heightChanged = true }
            shownHeights[id] = layout.height
        }
        var snapshot = dataSource.snapshot()
        if snapshot.numberOfSections == 0 {
            snapshot = NSDiffableDataSourceSnapshot<Section, String>()
            snapshot.appendSections([.header, .events])
            snapshot.appendItems([Self.headerID], toSection: .header)
            snapshot.appendItems(shownOrder, toSection: .events)
        } else if plan.orderChanged {
            // Inserts and removals with the rest in order (a live event, a done swipe): edits, not a new
            // snapshot of every row to diff. Anything else (a re-sort) rebuilds the section.
            if !FeedListController.edit(&snapshot, from: previousOrder, to: shownOrder) {
                snapshot.deleteSections([.events])
                snapshot.appendSections([.events])
                snapshot.appendItems(shownOrder, toSection: .events)
            }
        }
        // Reconfigured rows are shown rows by construction (the plan lists only ids it had shown); a
        // relayout's list may name rows the snapshot just removed.
        let reconfigure = plan.orderChanged ? plan.reconfigure.filter { shownSet.contains($0) && previousSet.contains($0) } : plan.reconfigure
        if !reconfigure.isEmpty { snapshot.reconfigureItems(reconfigure) }
        rowsReconfigured += reconfigure.count
        applyCount += 1
        if animated {
            // The stack's rows slide in under its fold line (or out), as the system inserts rows.
            keptAnchor = nil
            dataSource.apply(snapshot, animatingDifferences: true)
        } else {
            UIView.performWithoutAnimation {
                moveForChangesAbove(shift)
                keptAnchor = anchor
                dataSource.apply(snapshot, animatingDifferences: false)
                // A shown row has a new height: the table reads the heights again.
                if heightChanged { collectionView.performBatchUpdates(nil) { [weak self] _ in self?.restoreAfterUpdate() } }
                if let anchor { restore(anchor) }
                continueJumpToTop()
            }
        }
        // The window is the Feed's top again once an apply with nothing above it is in.
        if settleNewest() { syncAtTop() }
        // A filter while newer events wait on disk asks for no newer page: once the list rests, the
        // edges are checked (a filter switch brings no touch, and may leave no row to show).
        if plan.orderChanged, store.newerOnDisk > 0, store.filter != .all { watchForRest() }
        if let anchor {
            // Only events never shown before count as new (an undone Done or a filter switch does not).
            let fresh = FeedListPlan.fresh(plan.inserted, seen: &everShown)
            let above = shownOrder.prefix { $0 != anchor.id }.count { fresh.contains($0) && !FeedStacks.isFold($0) }
            if above > 0 { control.newAbove += above }
        } else {
            _ = FeedListPlan.fresh(plan.inserted, seen: &everShown)
        }
        if !plan.inserted.isEmpty || !plan.reconfigure.isEmpty { scheduleWarmUp(plan.inserted + plan.reconfigure) }
        if mounted == nil, store.olderOnDisk > 0, collectionView.numberOfSections > 1 {
            let rows = collectionView.numberOfRows(inSection: 1)
            let folds = Set(plan.reconfigure.filter(FeedStacks.isFold))
            if !folds.isEmpty {
                reshownNearEnd = (collectionView.indexPathsForVisibleRows ?? [])
                    .filter { $0.section == 1 && $0.row >= rows - Self.loadOlderLead }
                    .first { path in dataSource.itemIdentifier(for: path).map { folds.contains($0) } ?? false }?.row
            }
        }
        scheduleSpare()
        // Rows that left the list: only when some did (an insert or a move removes none).
        if plan.orderChanged, previousOrder.count + plan.inserted.count != shownOrder.count {
            let present = shownSet
            layouts.prune(keeping: present)
            items = items.filter { present.contains($0.key) }
            states = states.filter { present.contains($0.key) }
            replyChats = replyChats.filter { present.contains($0.key) }
            shownHeights = shownHeights.filter { present.contains($0.key) }
            previousRead = previousRead.filter { present.contains($0.key) }
        }
    }

    /// Turns `old` into `new` with deletes and inserts when the rows both keep stay in the same order.
    static func edit(_ snapshot: inout NSDiffableDataSourceSnapshot<Section, String>, from old: [String], to new: [String]) -> Bool {
        let plan = FeedSnapshotEdit(old: old, new: new)
        guard let plan else { return false }
        if !plan.removed.isEmpty { snapshot.deleteItems(plan.removed) }
        for group in plan.groups { snapshot.insertItems(group.ids, beforeItem: group.before) }
        if !plan.tail.isEmpty { snapshot.appendItems(plan.tail, toSection: .events) }
        return true
    }

    // MARK: Warm-up

    /// Row shapes already drawn once (kind, body, quote, replies): the first draw of a font, a
    /// symbol or a code style cost ~20 ms on the frame a row of that shape first scrolled in.
    private var warmed: Set<String> = []
    private var warmQueue: [FeedRowLayout] = []
    private var warmScheduled = false

    // MARK: The first scroll's spare cell

    /// One row cell built before the first scroll, filled with the list's heaviest row (a
    /// permission card: its command block, quote and option buttons) and parked in the table off
    /// screen, so its layers are drawn once. The first scroll needs one more cell than the screen
    /// shows before any cell leaves it for the reuse pool; that cell was a new one, built and drawn
    /// for the first time inside one frame's commit, the frame the Feed dropped at base and head
    /// (profiles 4d3840dc/e01a6632: init 2, apply 4, layout 1-2, first draw 3, backing store 2 ms).
    private var spare: FeedRowCell?
    private var spareScheduled = false
    /// Spares built and taken, and row cells the provider had to make itself (tests).
    private(set) var sparesMade = 0
    private(set) var sparesTaken = 0
    private(set) var newCells = 0
    /// New cells the provider made before the spare was taken (tests: none once it is parked).
    private(set) var newCellsBeforeSpare = 0
    /// The spare once a row took it (tests: it shows that row, whatever row it was built with).
    private(set) weak var spareGiven: FeedRowCell?
    /// The identifier a parked spare answers to (no row has it).
    static let parkedSpareID = "feed.spare.parked"
    #if DEBUG
    /// The visible-spare mutant (FeedParkedSpareUITests) keeps its spare this long after the plant.
    static let mutantHold: CFTimeInterval = 4
    private var mutantHoldUntil: CFTimeInterval = 0
    /// The visible-spare mutant planted its spare: only then are takes traced with their asker.
    private var mutantPlanted = false
    #endif

    /// The parked spare and its holder (tests: hidden from accessibility, off screen, not in the table).
    var parkedSpare: FeedRowCell? { spare }
    var parkedHolder: UIView? { parkHolder }
    /// How long the list must have been still before the spare is built (one idle build).
    static let spareStillness: CFTimeInterval = 0.5

    private func newRowCell() -> FeedRowCell {
        newCells += 1
        if sparesTaken == 0, spare != nil { newCellsBeforeSpare += 1 }
        return FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
    }

    /// The off-screen holder the spare waits in (hidden from accessibility and touches).
    private var parkHolder: UIView?

    private func sparePark(beside view: UIView) -> UIView {
        if let parkHolder, parkHolder.superview != nil { return parkHolder }
        let holder = UIView()
        holder.isUserInteractionEnabled = false
        holder.accessibilityElementsHidden = true
        holder.isAccessibilityElement = false
        holder.clipsToBounds = false
        (view.superview ?? view).addSubview(holder)
        parkHolder = holder
        return holder
    }

    private func takeSpare(for id: String, at indexPath: IndexPath) -> FeedRowCell? {
        guard let cell = spare else { return nil }
        #if DEBUG
        // Under the visible-spare mutant only (never on a measured path: a stack's symbols cost
        // milliseconds on the frame that needs the cell), who asked goes in the trace: the row,
        // whether it is on screen, whether an accessibility walk asked (spare-ui-4 d0b40ace: the
        // planted spare went 60 ms after it was made, and the trace could not say to what).
        var asker: String?
        if mutantPlanted {
            let onScreen = collectionView.map { $0.rectForRow(at: indexPath).intersects($0.bounds) } ?? false
            let axWalk = Thread.callStackSymbols.contains { $0.contains("Accessibility") || $0.contains("AXRuntime") }
            asker = "row=\(indexPath.row) id=\(id) onScreen=\(onScreen) ax=\(axWalk)"
            if CACurrentMediaTime() < mutantHoldUntil {
                trace("spare held (mutant) " + (asker ?? ""))
                return nil
            }
        }
        #endif
        spare = nil
        cell.removeFromSuperview()
        parkHolder?.removeFromSuperview()
        parkHolder = nil
        cell.prepareForReuse()
        sparesTaken += 1
        #if DEBUG
        if let asker { trace("spare taken " + asker) } else { trace("spare taken") }
        #else
        trace("spare taken")
        #endif
        spareGiven = cell
        return cell
    }

    /// Builds the spare once the list has rows and has been still `spareStillness` (never while it
    /// moves); one build for the Feed's life.
    private func scheduleSpare() {
        guard spare == nil, sparesMade == 0, !spareScheduled, !shownOrder.isEmpty else { return }
        spareScheduled = true
        // A run-loop timer in the common modes, not a task: code that spins the run loop from
        // inside a main-queue block (a test host, a modal) never drains the main queue (green-16:
        // the spare was never built in the unit host).
        // The stillness still to wait (at least 0.1 s): during a long scroll the timer fires about
        // once per stillness period, never in a tight loop.
        let wait = max(0.1, Self.spareStillness - (CACurrentMediaTime() - lastScroll))
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.spareTimerFired() }
        }
        spareTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var spareTimer: Timer?

    /// The Feed left the window, or its controller goes: no spare build is left pending.
    private func cancelSpareTimer() {
        spareTimer?.invalidate()
        spareTimer = nil
        spareScheduled = false
    }

    isolated deinit {
        spareTimer?.invalidate()
        restTimer?.invalidate()
    }

    private func spareTimerFired() {
        spareTimer = nil
        spareScheduled = false
        guard let view = collectionView, view.window != nil, !view.isTracking, !view.isDecelerating,
              CACurrentMediaTime() - lastScroll >= Self.spareStillness, !jumpingToTop, !rowAnimating(in: view) else {
            trace("spare deferred window=\(collectionView?.window != nil) still=\(Int((CACurrentMediaTime() - lastScroll) * 1000)) animating=\(collectionView.map(rowAnimating(in:)) ?? false)")
            scheduleSpare()
            return
        }
        buildSpare(in: view)
    }

    /// A row on screen animates from the main thread (a UIKit view animation in flight: a row
    /// growing, a swipe settling, an insert). The rows' spinners turn in the render server (a
    /// Core Animation rotation), which main-thread work does not stop, so they do not count.
    private func rowAnimating(in view: UITableView) -> Bool {
        func animating(_ layer: CALayer) -> Bool {
            if let keys = layer.animationKeys(), keys.contains(where: { $0 != CmuxSpinnerLayer.turnKey }) { return true }
            return layer.sublayers?.contains(where: animating) ?? false
        }
        return visibleCells.contains { animating($0.layer) }
    }

    private func buildSpare(in view: UITableView) {
        // The heaviest row the list holds: a permission card with its command, else the tallest.
        var best: FeedRowLayout?
        var question: FeedRowLayout?
        var permission = false
        for id in shownOrder.prefix(200) {
            // A fold line is its own cell (FeedFoldCell), never a row cell's shape.
            guard let key = shownKeys[id], let layout = layouts.cached(key), layout.fold == nil else { continue }
            if case .question = key.item.kind, question == nil { question = layout }
            if case .permission = key.item.kind, !permission {
                best = layout
                permission = true
            } else if !permission, layout.height > (best?.height ?? 0) {
                best = layout
            }
            if permission, question != nil { break }
        }
        guard let layout = best else { return }
        #if DEBUG
        let t0 = CACurrentMediaTime()
        #endif
        let cell = FeedRowCell(style: .default, reuseIdentifier: FeedRowCell.reuseID)
        cell.delegate = self
        // A question card's parts too (its option rows, field and buttons are built on first use:
        // profile db0af69e, the first question row cost 12-14 ms of one frame), then the
        // permission card it is shown with.
        if let question {
            cell.frame = CGRect(x: 0, y: 0, width: CGFloat(question.key.width), height: question.height)
            cell.apply(question, item: items[question.key.item.id])
            cell.layoutIfNeeded()
        }
        cell.frame = CGRect(x: 0, y: 0, width: CGFloat(layout.key.width), height: layout.height)
        cell.apply(layout, item: items[layout.key.item.id])
        // Parked beside the table, not in it (a table lays its own subviews out as rows, and they
        // stay accessibility elements: FeedParkedSpareUITests saw one at y 1419): in a holder off
        // the window's bounds, hidden from accessibility and touches, its layers drawn at the next
        // commit as any view in the window.
        // While parked it answers to its own identifier, which no row has: a UI test that finds it
        // has found a parked spare (the row that takes it sets its own in `apply`).
        cell.accessibilityIdentifier = Self.parkedSpareID
        let holder = sparePark(beside: view)
        holder.frame = CGRect(x: -CGFloat(layout.key.width) - 1000, y: 0, width: CGFloat(layout.key.width), height: layout.height)
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SPARE_MUTANT"] == "visible" {
            // Red for FeedParkedSpareUITests: the way parking could go wrong, the holder on screen
            // over the rows with accessibility on.
            // In the window itself (its table's SwiftUI host may not list a plain subview), so the
            // UI check's power is measured against the most visible place a spare could end up.
            if let window = view.window { window.addSubview(holder) }
            holder.frame = CGRect(x: 0, y: 200, width: CGFloat(layout.key.width), height: layout.height)
            holder.accessibilityElementsHidden = false
            // The plant stays planted until the UI test's first screenshot (12 s after launch): a
            // row cell asked for in its first seconds gets a new cell instead (spare-ui-4: one
            // asked 60 ms after the plant, so the screenshot showed nothing to catch). The test
            // checks from the trace that the take came after its screenshot.
            mutantPlanted = true
            mutantHoldUntil = CACurrentMediaTime() + Self.mutantHold
        }
        #endif
        holder.addSubview(cell)
        cell.layoutIfNeeded()
        spare = cell
        sparesMade += 1
        trace("spare made in \(String(describing: type(of: holder.superview!)))")
        #if DEBUG
        if FeedStressRig.shared.config.isActive {
            // The build's time, and the frame intervals right after it (its first draw lands in the
            // next commit): whether the idle build cost a drawn frame.
            let ms = (CACurrentMediaTime() - t0) * 1000
            var last: CFTimeInterval?
            var intervals: [Double] = []
            var token: FrameClock.Token?
            token = FrameClock.shared.subscribe { tick in
                if let last { intervals.append((tick.timestamp - last) * 1000) }
                last = tick.timestamp
                guard intervals.count >= 4, let done = token else { return }
                FrameClock.shared.unsubscribe(done)
                Logger(subsystem: "dev.cmux.mobile", category: "frames").notice(
                    "FRAMELOG list-stress feed-spare made=1 ms=\(ms, format: .fixed(precision: 2), privacy: .public) next_frames_ms=\(intervals.map { String(format: "%.1f", $0) }.joined(separator: ","), privacy: .public)")
            }
        }
        #endif
    }
    private lazy var warmCell: FeedRowCell = {
        let cell = FeedRowCell(style: .default, reuseIdentifier: nil)
        cell.frame = CGRect(x: 0, y: 0, width: max(width, 1), height: 100)
        return cell
    }()

    static func shape(_ layout: FeedRowLayout) -> String {
        let item = layout.key.item
        let kind: String
        switch item.kind {
        case .response: kind = "response"
        case .question: kind = "question"
        case .permission: kind = "permission"
        case .finished: kind = "finished"
        case .failed: kind = "failed"
        case .needsInput: kind = "needsInput"
        }
        let body: String
        switch layout.body.content {
        case .inline: body = "inline"
        case .web: body = "web"
        case .native(let native):
            body = native.blocks.map { block -> String in
                switch block {
                case .text: "t"
                case .code: "c"
                case .table: "b"
                case .quote: "q"
                case .rule: "r"
                }
            }.joined()
        }
        return [kind, body, item.quote.map { "\($0.author)" } ?? "-", item.replies.isEmpty ? "" : "r", item.resolution == nil ? "" : "s",
                layout.body.overflowing ? "o" : ""].joined(separator: "|")
    }

    /// Draws one row of each shape not seen yet off screen, one per run-loop turn while idle.
    /// Queues a warm-up draw for the shapes among `ids` (the rows just added or changed) not seen yet.
    private func scheduleWarmUp(_ ids: [String]) {
        for id in ids {
            guard let key = shownKeys[id], let layout = layouts.cached(key), layout.fold == nil else { continue }
            let shape = Self.shape(layout)
            if warmed.insert(shape).inserted { warmQueue.append(layout) }
        }
        pumpWarmUp()
    }

    private func pumpWarmUp() {
        guard !warmScheduled, !warmQueue.isEmpty else { return }
        warmScheduled = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.warmScheduled = false
                // Not while the list moves: a warm-up draw is the cost it saves a later frame.
                if let view = self.collectionView, view.isTracking || view.isDecelerating || !self.rowsSettled {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(200))
                        self?.pumpWarmUp()
                    }
                    return
                }
                // A frame's share at most (profile db0af69e: the queue drained back to back, 74 ms of
                // one frame and 17 of the next, right after the Feed came to rest): items until the
                // budget is spent, the rest at the next frame.
                let start = self.warmClock()
                while !self.warmQueue.isEmpty, self.warmClock() - start < Self.warmBudget {
                    self.warmOne()
                    self.warmItemsDone += 1
                    self.warmItemHook?()
                }
                self.warmBatches += 1
                // The gate stays shut until the next frame after every pass, one that emptied the
                // queue too: a refill later in this frame (a prefetch batch's layouts come back on
                // the main queue at any moment) waits for that frame, not a second pass with a
                // fresh budget in this one.
                self.warmScheduled = true
                self.warmFrame { [weak self] in
                    self?.warmScheduled = false
                    self?.pumpWarmUp()
                }
            }
        }
    }

    /// Runs `body` once at the next display frame (tests run it by hand).
    var warmFrame: @MainActor (@escaping @MainActor () -> Void) -> Void = { body in
        var token: FrameClock.Token?
        token = FrameClock.shared.subscribe { _ in
            if let token { FrameClock.shared.unsubscribe(token) }
            token = nil
            body()
        }
    }

    /// Queues a warm-up draw of each of `items`, whatever its shape (tests: a refill at a chosen moment).
    func queueWarmUp(_ items: [FeedItem]) {
        let styles = styles, scale = scale
        warmQueue += items.map { FeedRowLayout.make(key(for: $0), styles: styles, scale: scale) }
        pumpWarmUp()
    }

    /// Main-thread time the warm-up takes per frame (seconds).
    static let warmBudget: CFTimeInterval = 0.004
    /// Warm-up passes run, one per frame at most (tests).
    private(set) var warmBatches = 0
    /// Warm-up items drawn, the clock the budget reads, and a hook after each item (tests give each
    /// item a fixed cost on a fake clock).
    private(set) var warmItemsDone = 0
    var warmClock: () -> CFTimeInterval = { CACurrentMediaTime() }
    var warmItemHook: (() -> Void)?
    var warmQueueCount: Int { warmQueue.count }

    private func warmOne() {
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { FeedCellTiming.log("warm", t0) }
        #endif
        let layout = warmQueue.removeFirst()
        let cell = warmCell
        cell.frame = CGRect(x: 0, y: 0, width: CGFloat(layout.key.width), height: layout.height)
        cell.overrideUserInterfaceStyle = collectionView?.traitCollection.userInterfaceStyle ?? .unspecified
        cell.apply(layout, item: items[layout.key.item.id])
        cell.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        _ = renderer.image { context in cell.layer.render(in: context.cgContext) }
    }

    private static let emptyKey = FeedRowKey(
        item: FeedItem(id: "", kind: .finished, workspaceID: "", tabID: "", agentName: "", harness: "", workspaceTitle: "", markdown: "",
                       quote: nil, createdAt: .distantPast),
        state: FeedRowState(), width: 0, textSize: ""
    )

    private func widthChanged(_ newWidth: CGFloat) {
        #if DEBUG
        FeedCellTiming.logger.notice("FEEDCELL width \(newWidth, privacy: .public)")
        #endif
        guard newWidth > 0, abs(newWidth - width) > 0.5 else { return }
        width = newWidth
        measureHeader()
        relayoutAll()
    }

    /// The width or the text size changed: every layout is stale. The list keeps showing what it
    /// shows (order, row state); the rows on screen are laid out again once and reconfigured
    /// (applyPending), the rest when they scroll in; the top row stays put and nothing counts as new.
    private func relayoutAll() {
        guard width > 0 else { return }
        pending = pending ?? shownOrder.compactMap { items[$0] }
        relayingOut = !shownOrder.isEmpty
        // Off the layout pass (this runs from layoutSubviews and trait changes).
        guard !applyScheduled else { return }
        applyScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.applyPending() }
        }
    }

    /// A relayout is waiting for its rows (``relayoutAll()``).
    private var relayingOut = false

    // MARK: Row state

    /// Changes row `id`'s state and lays it out again, keeping the reader's place (``refreshRows``).
    /// `then`: see ``refreshRows``.
    private func mutateState(_ id: String, animated: Bool = true, _ change: (inout FeedRowState) -> Void, then: (() -> Void)? = nil) {
        var state = states[id] ?? FeedRowState()
        change(&state)
        states[id] = state
        refreshRows([id], animated: animated, read: id, then: then)
    }

    /// Lays out `ids` again at once and reconfigures them, keeping the reader's place: what is above where the
    /// change starts in the reader's row stays where it is on screen (``readerAnchor``), and rows changing above
    /// it move the list first by what they gain (``gainsAbove``). The reader's row is `read`, the row whose own
    /// state changed (Reply, Show more, a reply's line or refusal: the row the person reads, cut by the top edge
    /// too), or else the apply's (``readerRow(changing:)``: rows that changed on their own, web heights applied
    /// at settle). `then` runs once the table's update has ended: its end puts back the offset the update began
    /// with, so a move of the list made before then is undone (a reply field shown above the keyboard went back
    /// under it); the place kept is kept again first (``restoreAfterUpdate``). `reveal`: a row whose reply field
    /// grew; the list moves for it in this pass, just before the update begins (``revealGrownReply``).
    private func refreshRows(_ ids: [String], animated: Bool, read: String? = nil, reveal: String? = nil, then: (() -> Void)? = nil) {
        guard let dataSource, let collectionView else { return }
        // In the list's order: the reader's place is kept from the first changed row on screen.
        let present = ids.filter { shownKeys[$0] != nil && items[$0] != nil }
            .compactMap { id in dataSource.indexPath(for: id).map { (id, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
        // No row to update: no update to wait for.
        guard !present.isEmpty else { then?(); return }
        listPlaced = true
        // Lines faster than the table (a burst of keys, a held Return): the update in flight ends here, on
        // purpose, before the place kept and the field's move are read. The table's own cell lookup ends it
        // (the list's ``cell(_:)`` reads its own record and ends nothing); its end puts back the offset it began
        // with and keeps its own place again (``restoreAfterUpdate``).
        if let reveal, let path = dataSource.indexPath(for: reveal) { _ = collectionView.cellForRow(at: path) }
        // The new layouts first: the reader's place depends on where a row's change starts.
        var keys: [String: FeedRowKey] = [:]
        for id in present {
            guard let item = items[id] else { continue }
            let key = key(for: item)
            if layouts.cached(key) == nil { layouts.store(makeLayout(key), for: key) }
            keys[id] = key
        }
        // The reader's row (the row whose own state changed, or the apply's). Kept from the row after it, a row
        // that grew or shrank under the bar (a tap, a new line, a reply refused later) moved the text the reader
        // saw by the change's height.
        let reader = jumpingToTop ? nil : read.flatMap { present.contains($0) ? $0 : nil } ?? readerRow(changing: Set(present))?.id
        let first = jumpingToTop ? nil : present.lazy.compactMap { self.readerAnchor($0, to: keys[$0], reader: reader) }.first
        let keepsPlace = !jumpingToTop && (first != nil || !syncAtTop())
        // At the true top (deep: not the Feed's top) a re-measure keeps no place but a changed row's own.
        var anchor = first ?? (keepsPlace && !atOffsetTop(collectionView) ? visibleAnchor(excluding: Set(present)) : nil)
        // Kept where the reader sees it: its cell's frame, which the table's row rect can be ahead of (a row above
        // measured since the last layout pass moves the rect, not yet the cells).
        if let kept = anchor, let shown = cell(kept.id) { anchor?.delta = shown.frame.minY - collectionView.contentOffset.y }
        // A change above the reader's row (one that starts above the screen, or a cut row's that is not the
        // reader's) moves nothing on screen: the list moves first by what those rows gain or lose, whether or not
        // another row is on screen to keep (a long body filling the screen), so the table's update begins where it
        // must end (its end puts back the offset it began with: a move made after was undone a turn later and the
        // reader's text moved).
        let shift = keepsPlace ? gainsAbove(present.map { ($0, keys[$0].flatMap { self.layouts.cached($0) }) }, reader: reader).values.reduce(0, +) : 0
        // The field's move for a new line, just before the update begins; the place kept is the moved one. An
        // update still in flight (lines faster than the table) puts back the offset it began with when it ends,
        // and the latest place kept goes back then (``restoreAfterUpdate``), this one.
        if let reveal, present.contains(reveal) { anchor?.delta -= revealGrownReply(reveal) }
        #if DEBUG
        FeedShiftProbe.shared.did("resize \(present.count)\(reveal != nil ? " reveal" : "")\(anchor == nil ? " no anchor" : "")\(shift != 0 ? String(format: " above %+.1f", shift) : "")\(animated ? " animated" : "")")
        #endif
        for (id, key) in keys {
            shownKeys[id] = key
            shownHeights[id] = layouts.cached(key)?.height ?? 1
        }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(present)
        rowsReconfigured += present.count
        // One batch update reconfigures the rows and reads their new heights; animated, the table moves
        // the rows to them (Reduce Motion: at once). A change above the screen is made at once: nothing
        // the reader sees moves, so nothing animates.
        let animate = animated && shift == 0 && !reducesMotion()
        let resize = {
            self.moveForChangesAbove(shift)
            // Animated, the table moves the rows itself and its end puts back nothing to keep.
            self.keptAnchor = animate ? nil : anchor
            dataSource.apply(snapshot, animatingDifferences: animate)
            collectionView.performBatchUpdates(nil) { [weak self] _ in
                self?.restoreAfterUpdate()
                then?()
            }
            if let anchor { self.restore(anchor) }
            self.continueJumpToTop()
        }
        if animate { resize() } else { UIView.performWithoutAnimation(resize) }
    }

    /// The cell showing row `id`, if the table shows it (``shownCells``). With two copies of the row (an
    /// accessibility walk prepares its own), the one at the row's rect, as ``syncWebBodies`` picks: a copy at
    /// a stale frame would give a kept row's place wrong, and the restore would move the list by the error.
    private func cell(_ id: String) -> FeedRowCell? {
        let matches = shownCells.values.filter { $0.layout?.key.item.id == id }
        guard matches.count > 1, let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return matches.first }
        let rect = collectionView.rectForRow(at: indexPath)
        return matches.first { abs($0.frame.minY - rect.minY) < 0.5 } ?? matches.first
    }

    // MARK: Anchoring

    private struct Anchor { var id: String; var delta: CGFloat }

    /// The reader's row as the last layout pass left it on screen: its id, its top in the content, and
    /// the offset then (``keepReader(during:)``).
    private var laidOutReader: (id: String, minY: CGFloat, offset: CGFloat)?
    /// The list placed its rows since the last layout pass (an apply, a resize, a restore, a jump, a
    /// scroll it made): that pass keeps the rows where the list left them, a toggled row's top or the
    /// top itself, never where the pass before left them.
    private var listPlaced = false
    /// A scroll animation the list started (a row scrolled into view) is under way: UIKit moves no
    /// offset for a content change then (`_applyContentSizeDeltaImmediately:` skips a scroll that
    /// animates, decelerates or drags), and neither does the layout pass. Until it ends
    /// (`scrollViewDidEndScrollingAnimation`), a drag begins, or at most `scrollAnimationLimit`: a
    /// scroll that had nowhere to go, or that another set of the offset stopped, never ends.
    private var animatingScrollUntil: CFTimeInterval = 0
    private var animatingScroll: Bool {
        get { CACurrentMediaTime() < animatingScrollUntil }
        set { animatingScrollUntil = newValue ? CACurrentMediaTime() + Self.scrollAnimationLimit : 0 }
    }
    /// Longer than UIKit's animated scroll (about 0.3 s).
    static let scrollAnimationLimit: CFTimeInterval = 1

    /// The table's layout pass (FeedCollectionView.layoutSubviews), keeping the reader's row where it
    /// was on screen when no one moved it: the backstop for any height the table takes in on its own (a
    /// row above the screen measured late, by an accessibility walk or a layout pass; UIKit's
    /// `_applyContentSizeDeltaImmediately:` moves no offset for it at rest), so SH-11 holds whatever
    /// changed the rows above, and for an offset the pass itself sets that keeps the first row by its
    /// index rather than the reader's row. A scroll between passes (an animation step, VoiceOver's
    /// page, scrollToRow's) is never undone: it moves the offset outside the pass, and the pass after
    /// it keeps nothing. Never under a finger, a deceleration or a jump to the top, and never at the true top
    /// (rows arriving there show there). After the list placed its rows itself (an apply's restore, a
    /// resize, a jump), the pass keeps them where the list put them.
    func keepReader(during layout: () -> Void) {
        let interval = Self.signposter.beginInterval("FeedLayout")
        defer { Self.signposter.endInterval("FeedLayout", interval) }
        #if DEBUG
        let cpu0 = Self.threadCPU()
        layoutPasses += 1
        defer {
            let spent = Self.threadCPU() - cpu0
            if applying { layoutInApplyCPU += spent } else { layoutCPU += spent }
        }
        #endif
        guard let collectionView, keepsReaderInLayout else { return layout() }
        let top = -collectionView.adjustedContentInset.top
        let before = collectionView.contentOffset.y
        // The list placed its rows since the last pass: the rows where it left them are what the reader
        // sees, and this pass keeps them (a row it measures late, at the list's new place, is kept too).
        if listPlaced {
            listPlaced = false
            laidOutReader = readerNow()
        }
        layout()
        defer { laidOutReader = readerNow() }
        // The list placed its rows inside the pass (a scroll callback it answered): what it did stays.
        if listPlaced {
            listPlaced = false
            return
        }
        // A new width is the list's to place: it lays out the rows on screen again and keeps the top
        // row (``widthChanged(_:)``, a turn after this pass). Until that has applied, the rows' places
        // are the old width's, and keeping a row by them put cells laid out at the old width on screen.
        guard abs(collectionView.bounds.width - width) <= 0.5, !relayingOut else { return }
        // The true top, before or after the pass: rows arriving there show there (FEED-15).
        guard let was = laidOutReader, before > top + 0.5, collectionView.contentOffset.y > top + 0.5,
              !fingerOnList(collectionView), !collectionView.isDecelerating, !jumpingToTop, !animatingScroll,
              let indexPath = dataSource?.indexPath(for: was.id) else { return }
        // How far the reader's row moved in the content since the last pass (a row above it took a
        // height: measured late, outside the pass or in it). The pass may instead have set the offset
        // with no row moved: ending an update, UIKit keeps the first row by its index, not by its id
        // (`_updateVisibleCellsNow:`; an arrival just below the top put the list at the top).
        let moved = collectionView.rectForRow(at: indexPath).minY - was.minY
        // An offset moved between passes by anything but the row's move is a scroll (an animation step,
        // VoiceOver's page): it stays, and this pass keeps nothing (as UIKit's own content-size
        // adjustment skips a scroll that animates). Moved by the row's move, it was UIKit keeping the row.
        let between = before - was.offset
        guard abs(between) <= 0.5 || abs(between - moved) <= 0.5 else { return }
        // The row's move less the offset's since the last pass: what the reader saw move.
        let drift = moved - (collectionView.contentOffset.y - was.offset)
        guard abs(drift) > 0.5 else { return }
        let bottom = max(top, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = min(max(collectionView.contentOffset.y + drift, top), bottom)
        trace("kept \(was.id) in layout \(Int(collectionView.contentOffset.y))->\(Int(y)) drift \(Int(drift))")
        #if DEBUG
        FeedShiftProbe.shared.did("layout kept \(String(format: "%+.1f", drift))")
        #endif
        restoringOffset = true
        #if DEBUG
        FeedShiftProbe.shared.correcting { collectionView.contentOffset.y = y }
        #else
        collectionView.contentOffset.y = y
        #endif
        restoringOffset = false
    }

    /// The reader's row now: its id, its top in the content, and the offset.
    private func readerNow() -> (id: String, minY: CGFloat, offset: CGFloat)? {
        guard let collectionView else { return nil }
        return firstReadRow().map { (id: $0.id, minY: $0.minY, offset: collectionView.contentOffset.y) }
    }

    /// The first event row whose top is on screen, and its top in the content. From the table's row
    /// geometry at the top edge, never its cells: reading the cells ends a pending update.
    private func firstReadRow() -> (id: String, minY: CGFloat)? {
        guard let collectionView, let dataSource, collectionView.numberOfSections > 1 else { return nil }
        let count = collectionView.numberOfRows(inSection: 1)
        guard count > 0 else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var row = collectionView.indexPathForRow(at: CGPoint(x: collectionView.bounds.midX, y: top + 0.5)).map { $0.section == 1 ? $0.row : 0 } ?? 0
        if collectionView.rectForRow(at: IndexPath(row: row, section: 1)).minY < top - 0.5 { row += 1 }
        guard row < count, let id = dataSource.itemIdentifier(for: IndexPath(row: row, section: 1)) else { return nil }
        return (id, collectionView.rectForRow(at: IndexPath(row: row, section: 1)).minY)
    }

    /// The first event row on screen and where it starts relative to the scroll offset.
    private func visibleAnchor(excluding: Set<String> = []) -> Anchor? {
        guard let collectionView, let dataSource else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let rows = (collectionView.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        for indexPath in rows {
            let frame = collectionView.rectForRow(at: indexPath)
            guard frame.maxY > top, let id = dataSource.itemIdentifier(for: indexPath), !excluding.contains(id) else { continue }
            return Anchor(id: id, delta: frame.minY - collectionView.contentOffset.y)
        }
        return nil
    }

    /// The row a person reads while `changing` rows change, for every update that keeps the reader's place (an
    /// apply, a settle batch of measured heights): the first row whose top is on screen, so a changed row the top
    /// edge cuts grows or shrinks above it, whatever part of it changes; with none (one row fills the screen, the
    /// next one's top under the bottom bar or past it), or when the cut row does not change, the first row on
    /// screen. The shift probe reads the same row (``FeedShiftProbe``).
    private func readerRow(changing: Set<String>) -> Anchor? {
        guard let collectionView else { return nil }
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        if let row = visibleAnchor(excluding: acrossTop(changing)), collectionView.contentOffset.y + row.delta < bottom - 0.5 { return row }
        return visibleAnchor()
    }

    /// The rows of `ids` the top edge cuts: their top above the screen, the rest on it.
    private func acrossTop(_ ids: Set<String>) -> Set<String> {
        guard !ids.isEmpty, let collectionView, let dataSource else { return [] }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var cut = Set<String>()
        for indexPath in collectionView.indexPathsForVisibleRows ?? [] where indexPath.section == 1 {
            let frame = collectionView.rectForRow(at: indexPath)
            guard frame.minY < top - 0.5, frame.maxY > top, let id = dataSource.itemIdentifier(for: indexPath), ids.contains(id) else { continue }
            cut.insert(id)
        }
        return cut
    }

    /// The reader's place when row `id` changes to the layout of `key`: what is above the row's first
    /// changed part (``FeedRowLayout/changeTop(from:to:)``) stays where it is on screen. A change that
    /// starts on screen (or below it) keeps the row's top, so only what is below the change moves; one
    /// that starts above the screen (Show less of a body read to its end, a web body measured above the
    /// reader) gives nil, and the row after it is kept: nothing on screen moves. A row off screen gives
    /// nil too (the first row on screen is kept). With no shown layout to compare, the change starts at
    /// the row's top. A row the top edge cuts keeps its top only when it is the reader's row (`reader`,
    /// ``readerRow(changing:)``: it fills the screen); else it gives nil, and changes above the reader's row
    /// (#70023 r3 M1: its held height going in at rest moved the row being read 26 pt, Fling pressure84).
    private func readerAnchor(_ id: String, to key: FeedRowKey?, reader: String?) -> Anchor? {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return nil }
        // The cell holds the layout it shows; the cache keeps one layout per row, the new one by now. The cell
        // is the list's own record (``shownCells``): reading it ends no table update (``restoreAfterUpdate``).
        let old = cell(id)?.layout, new = key.flatMap { layouts.cached($0) }
        let frame = collectionView.rectForRow(at: indexPath)
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        guard frame.maxY > visibleTop, frame.minY < visibleBottom else { return nil }
        guard frame.minY >= visibleTop - 0.5 || id == reader else { return nil }
        let change = old.flatMap { old in new.map { FeedRowLayout.changeTop(from: old, to: $0) } } ?? 0
        guard frame.minY + change >= visibleTop - 0.5 else { return nil }
        return Anchor(id: id, delta: frame.minY - collectionView.contentOffset.y)
    }

    /// What each of `rows` (a changed row and its new layout; nil: none yet) gains above the visible top,
    /// for the rows the table shows (under the bar, or the top of one filling the screen) whose change starts
    /// above it (``FeedRowLayout/changeTop(from:to:)``), or that the top edge cuts and are not the reader's
    /// row (`reader`, ``readerRow(changing:)``: such a row grows or shrinks above it, all of its change). The
    /// table keeps the top of the first row it shows through its update, so what such a row gains above the
    /// screen moved everything under it; the list moves by their sum before the update, so nothing on screen
    /// moves. A row wholly above the ones it shows needs no move: the table keeps its rows in place through
    /// that one's change itself. The cells are the list's own record (``shownCells``): reading them ends no
    /// table update (``restoreAfterUpdate``).
    private func gainsAbove(_ rows: [(String, FeedRowLayout?)], reader: String?) -> [String: CGFloat] {
        guard let collectionView, let dataSource else { return [:] }
        let shown = rows.map { cell($0.0)?.layout }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var gains: [String: CGFloat] = [:]
        for ((id, new), old) in zip(rows, shown) {
            guard let new, let old, let indexPath = dataSource.indexPath(for: id) else { continue }
            let frame = collectionView.rectForRow(at: indexPath)
            guard frame.minY < visibleTop - 0.5, abs(new.height - frame.height) > 0.25 else { continue }
            if id != reader || frame.minY + FeedRowLayout.changeTop(from: old, to: new) < visibleTop - 0.5 { gains[id] = new.height - frame.height }
        }
        return gains
    }

    /// Moves the list by `shift` before a table update (``gainsAbove``), never above its top, and lays it
    /// out there: rows the table had only estimated come in at their heights (it keeps what it shows in
    /// place as they do) before the update begins. Left to the update, a long Show less's move landed by
    /// those rows' heights off (935 pt in the kit check).
    private func moveForChangesAbove(_ shift: CGFloat) {
        guard let collectionView, abs(shift) > 0.25 else { return }
        let y = max(collectionView.contentOffset.y + shift, -collectionView.adjustedContentInset.top)
        trace("change above the screen \(Int(collectionView.contentOffset.y))->\(Int(y))")
        // The list places its rows (``keepReader(during:)`` keeps them there), and its own move is no motion
        // (``isMoving``): set as ``restore`` sets the offset.
        listPlaced = true
        restoringOffset = true
        #if DEBUG
        FeedShiftProbe.shared.correcting { collectionView.contentOffset.y = y }
        #else
        collectionView.contentOffset.y = y
        #endif
        restoringOffset = false
        collectionView.layoutIfNeeded()
    }

    /// A non-animated table update ends a main-queue turn later by setting back the offset it began
    /// with (`_updateAnimationDidStopWithOldVisibleViews:` -> `_updateVisibleCellsNow:`, #66322), so a
    /// restore made with the update is undone: the row kept in place is kept again once it ends. A
    /// scroll begun since keeps what the person did.
    ///
    /// The place put back is the latest update's (``keptAnchor``), not the ending update's own: an update that
    /// ends after a newer one began (a reply's lines faster than the table) puts back an offset from before the
    /// newer one's move, and its own place is older still (the field one line under the keyboard until the
    /// newer update ended).
    private func restoreAfterUpdate() {
        guard let anchor = keptAnchor, let collectionView, !fingerOnList(collectionView), !collectionView.isDecelerating,
              !jumpingToTop else { return }
        restore(anchor)
    }

    /// The place the latest table update keeps (nil: it keeps none), put back when any update ends.
    private var keptAnchor: Anchor?

    private func restore(_ anchor: Anchor) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: anchor.id) else { return }
        // The list places its rows: the layout pass here and the next keep where it puts them.
        listPlaced = true
        collectionView.layoutIfNeeded()
        listPlaced = true
        let frame = collectionView.rectForRow(at: indexPath)
        let minY = -collectionView.adjustedContentInset.top
        let maxY = max(minY, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = min(max(frame.minY - anchor.delta, minY), maxY)
        if abs(y - collectionView.contentOffset.y) > 0.25 {
            trace("restore \(Int(collectionView.contentOffset.y))->\(Int(y)) top=\(control.atTop)")
            restoringOffset = true
            #if DEBUG
            FeedShiftProbe.shared.correcting { collectionView.contentOffset.y = y }
            #else
            collectionView.contentOffset.y = y
            #endif
            restoringOffset = false
        }
    }

    // MARK: Commands

    /// DEBUG: what moved the list around a jump to the top, newest last, as the list's
    /// accessibility value (the pill UI tests attach it). Release: nothing.
    private func trace(_ line: @autoclosure () -> String) {
        #if DEBUG
        jumpTrace.append(String(format: "%.2f ", CACurrentMediaTime()) + line())
        if jumpTrace.count > traceCap { jumpTrace.removeFirst(jumpTrace.count - traceCap) }
        // The shift probe's stacks stay after the trace (FeedArrivalShiftUITests attaches both).
        collectionView?.accessibilityValue = jumpTrace.joined(separator: "\n") + FeedShiftProbe.shared.stackText
        #endif
    }

    #if DEBUG
    private var jumpTrace: [String] = []
    private var traceCap = 40
    private var lastTracedOffset: CGFloat = 0
    private var shownLink: CADisplayLink?
    private var lastShown = ""

    /// DEBUG: from now on, what the screen can show of an open reply goes to the trace as a `shown` line
    /// (its row's top, its field and the keyboard's top, in the window) whenever it changed: what each
    /// run-loop turn committed (read just after Core Animation's commit, which the screen shows from the
    /// next vsync unless a later commit replaces it first), and on every display frame where the reader
    /// sees it mid-animation (the layers' presentation). A move made and undone before a commit is never
    /// shown and never logged. UI tests: CMUX_MOBILE_FEED_SHOWN_FRAMES=1.
    func recordShownFrames() {
        guard shownLink == nil else { return }
        traceCap = 400
        let link = CADisplayLink(target: ShownFrameTarget(self), selector: #selector(ShownFrameTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        shownLink = link
        // Core Animation commits at the end of each turn (its observer's order is 2,000,000); this reads after it.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] observer, _ in
            MainActor.assumeIsolated {
                guard let self else { return CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                self.recordShownFrame(committed: true)
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    fileprivate func recordShownFrame(committed: Bool) {
        guard let list = collectionView, let window = list.window else { return }
        for cell in visibleCells {
            guard let field = cell.shownComposer, let id = cell.layout?.key.item.id else { continue }
            let row = Self.frame(cell, in: window, shown: !committed), box = Self.frame(field, in: window, shown: !committed)
            let keyboard = keyboardEnd.map { window.convert($0, from: window.screen.coordinateSpace).minY }
            let line = "shown \(id) row \(Int(row.minY.rounded())) field \(Int(box.minY.rounded()))-\(Int(box.maxY.rounded())) keyboard \(keyboard.map { "\(Int($0.rounded()))" } ?? "none")"
            if line != lastShown {
                lastShown = line
                trace(line + (committed ? " (commit)" : " (frame)"))
            }
            return
        }
    }

    /// Where `view` is in `window`: as committed (the model layers), or as shown now, mid-animation too (each
    /// layer's presentation).
    private static func frame(_ view: UIView, in window: UIWindow, shown: Bool) -> CGRect {
        guard shown else { return view.convert(view.bounds, to: window) }
        var layer: CALayer? = view.layer
        var rect = (view.layer.presentation() ?? view.layer).bounds
        while let current = layer, current !== window.layer {
            let at = current.presentation() ?? current
            rect = rect.offsetBy(dx: at.frame.minX - at.bounds.minX, dy: at.frame.minY - at.bounds.minY)
            layer = current.superlayer
        }
        return rect
    }
    #endif

    /// A jump to the top (the "N new" pill) is under way until it lands or the person drags.
    private var jumpingToTop = false {
        didSet {
            if control.jumpingToTop != jumpingToTop { control.jumpingToTop = jumpingToTop }
            // Landed: heights held through the jump go in once it is over (never during it: a row changing
            // height re-aims the jump), after the turn that ends it.
            if oldValue, !jumpingToTop {
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.applyHeldHeights() } }
            }
        }
    }
    /// Landings of the jump under way whose top did not hold (``finishJump()``).
    private var landingTries = 0
    private var landingCheckScheduled = false
    /// Layout passes one landing runs before it calls the top not held.
    static let landingPasses = 4
    /// Landings one jump tries before it stops where it is.
    static let landingTryLimit = 3

    func scrollToTop(animated: Bool) {
        guard let collectionView else { return }
        let top = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
        let animates = animated && abs(collectionView.contentOffset.y - top.y) > 0.25
        landingTries = 0
        jumpingToTop = true
        trace("jump from \(Int(collectionView.contentOffset.y)) to \(Int(top.y)) animated=\(animates)")
        listPlaced = true
        collectionView.setContentOffset(top, animated: animates)
        // The count clears once the top holds (finishJump), so the pill keeps it through the jump
        // and keeps it when a touch stops the jump on the way.
        if !animates { finishJump() }
    }

    /// Lands the jump: the top, laid out until it holds; only then is the jump over and the count cleared.
    /// Touching the top is not landing: UIKit measures the rows it had only estimated as the jump reaches
    /// them and moves the offset to keep the rows it showed in place (taps that stopped 454 and 669 pt
    /// short, with the pill gone, on a Feed of tall asks).
    private func finishJump() {
        guard jumpingToTop, let collectionView else { return }
        if settleAtTop(collectionView) {
            trace("landed")
            jumpingToTop = false
            // A jump to the top is to the Feed's top: with newer events on disk it returns to them, and
            // they land at the top (not above a kept row) until the return is in.
            if store.newerOnDisk > 0 {
                jumpReturn = true
                keptAnchor = nil
                store.restoreWindow()
            }
        } else {
            landingTries += 1
            trace("top did not hold at \(Int(collectionView.contentOffset.y)), try \(landingTries)")
            if landingTries < Self.landingTryLimit { scheduleLandingCheck() } else { jumpingToTop = false }
        }
        syncAtTop()
    }

    /// Sets the top and lays the list out, again while laying out moved it: true once a pass leaves it there.
    private func settleAtTop(_ view: UITableView) -> Bool {
        for _ in 0..<Self.landingPasses {
            let top = -view.adjustedContentInset.top
            if abs(view.contentOffset.y - top) > 0.25 {
                trace("land \(Int(view.contentOffset.y))->\(Int(top))")
                // Stops a scroll animation still running (a plain set leaves it to move the list on).
                view.setContentOffset(CGPoint(x: view.contentOffset.x, y: top), animated: false)
            }
            view.layoutIfNeeded()
            if abs(view.contentOffset.y + view.adjustedContentInset.top) <= 0.25 { return true }
        }
        return false
    }

    /// Whether a finger is on the list (a test stands one in: none can put a finger down).
    var fingerOnList: @MainActor (UITableView) -> Bool = { $0.isTracking }

    /// A jump at its top (or pushed off it after) lands once this pass is over, if no animation end did.
    /// A finger on the list (resting there since before the tap: no touch began, no drag) stops the jump
    /// where it is, as a touch during it does; left armed, the jump would wait for the next commit, and
    /// the next tap on a row would only stop it.
    private func scheduleLandingCheck() {
        guard !landingCheckScheduled else { return }
        landingCheckScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.landingCheckScheduled = false
                guard self.jumpingToTop, let view = self.collectionView else { return }
                if self.fingerOnList(view) { self.stopJump(view, why: "finger on the list") } else { self.finishJump() }
            }
        }
    }

    /// Whether the list shows its true top (within half a point), read from the live offset and published to
    /// the screen. Read where it decides something, never from the last scroll callback: a jump's
    /// landing can reach the top with no `scrollViewDidScroll` at the final offset, and a stale
    /// "not at top" made every new event keep the reader's row in place, pushing the list back down
    /// by each event's height right after the pill landed it at the top.
    @discardableResult
    private func syncAtTop() -> Bool {
        guard let collectionView else { return control.atTop }
        // The true top only (FEED-15): a reader a few points below it keeps their row when rows arrive.
        let atOffsetTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top <= 0.5
        // While newer events wait on disk (the reader went deep, MEM-CAP) the list's first row is not
        // the Feed's top: a page read back there lands above the reader with their row kept, the pill
        // keeps counting arrivals, and only a jump (`finishJump`) returns the Feed to its newest.
        if store.newerOnDisk > 0 { sawDeep = true }
        let top = atOffsetTop && ((store.newerOnDisk == 0 && !sawDeep) || jumpReturn)
        if top != control.atTop { control.atTop = top }
        // A jump clears the count when it lands (finishJump), not when it first touches the top.
        if top, !jumpingToTop { reachedTop() }
        // Left the top before a return to the newest it asked for began: the reader stays where they are.
        if !atOffsetTop, !jumpingToTop {
            store.cancelReturnToNewest()
            jumpReturn = false
        }
        return top
    }

    /// The events above have been seen: the pill's count clears.
    private func reachedTop() {
        if control.newAbove != 0 { control.newAbove = 0 }
        store.clearUnseen()
    }

    /// A touch on the list while a jump to the top moves it: the jump stops where it is (as a touch
    /// stops a fling), and the touch is the list's, never the row's that moved under the finger.
    @objc private func touchDuringJump(_ catcher: FeedJumpTouchCatcher) {
        guard catcher.state == .began, let collectionView else { return }
        stopJump(collectionView, why: "touch during jump")
    }

    /// The jump ends where the list is, its animation stopped; at the top already (the jump's last
    /// frame), it stays there.
    private func stopJump(_ view: UITableView, why: String) {
        trace("\(why) at \(Int(view.contentOffset.y))")
        jumpingToTop = false
        let here = control.atTop ? CGPoint(x: 0, y: -view.adjustedContentInset.top) : view.contentOffset
        view.setContentOffset(here, animated: false)
        syncAtTop()
    }

    /// A snapshot applied during a jump to the top can move or stop the animated offset: aim at
    /// the top again so the jump still lands there.
    private func continueJumpToTop() {
        guard jumpingToTop, let collectionView else { return }
        trace("re-aim at \(Int(collectionView.contentOffset.y))")
        let top = -collectionView.adjustedContentInset.top
        // At the top no animation would run, and none would end to land it.
        if abs(collectionView.contentOffset.y - top) <= 0.25 { return finishJump() }
        collectionView.setContentOffset(CGPoint(x: 0, y: top), animated: true)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        animatingScroll = false
        defer { releaseHeld() }
        trace("animation end at \(Int(scrollView.contentOffset.y)) jumping=\(jumpingToTop) top=\(control.atTop)")
        // Land exactly at the top, whatever changed while the list moved.
        if jumpingToTop { finishJump() } else { syncAtTop() }
    }

    func scrollTo(id: String, animated: Bool) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return }
        let frame = collectionView.rectForRow(at: indexPath)
        // The row's top under the bars (scrollToItem(.top) ignores the safe area's top inset).
        let maxY = max(-collectionView.adjustedContentInset.top,
                       collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = min(frame.minY - collectionView.adjustedContentInset.top, maxY)
        listPlaced = true
        if animated, abs(collectionView.contentOffset.y - y) > 0.25 { animatingScroll = true }
        // Moving from now: what is measured before its first frame waits too (`applyHeldHeights`).
        if animated { markMoving() }
        collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
    }

    // MARK: Cells

    /// Exact heights for the rows the table shows: the header's measured height, each row's from
    /// its layout (laid out here if prefetch did not get to it). Other rows hold the estimate.
    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard indexPath.section != 0 else { return headerHeight }
        heightQueries += 1
        guard let id = dataSource?.itemIdentifier(for: indexPath) else { return 1 }
        if let height = shownHeights[id] { return height }
        guard let layout = layout(for: id) else { return Self.estimatedRowHeight }
        shownHeights[id] = layout.height
        return layout.height
    }

    /// The table's figure for a row it has not laid out, or no longer remembers (a batch update, a
    /// rebuilt section): the row's own height when the list knows it, so a jump up over rows not
    /// shown since meets no 140 pt guess that UIKit corrects by moving the offset. A row whose new
    /// layout waits until it comes near gives its last layout's height at this width and text size (at
    /// another, after a rotation, its last height is a guess too). A lookup, never a layout.
    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        guard indexPath.section != 0 else { return headerHeight > 0 ? headerHeight : Self.estimatedRowHeight }
        estimateQueries += 1
        guard let id = dataSource?.itemIdentifier(for: indexPath) else { return Self.estimatedRowHeight }
        let last = layouts.latest(id).flatMap { $0.key.width == Int(width.rounded()) && $0.key.textSize == textSize ? $0.height : nil }
        return shownHeights[id] ?? shownKeys[id].flatMap { layouts.cached($0)?.height } ?? last ?? Self.estimatedRowHeight
    }

    // MARK: Prefetch

    /// Rows a prefetch is laying out now.
    private var prefetching: Set<String> = []

    /// UIKit's prefetch (about a screen ahead in the scroll direction) is the list's overscan: those
    /// rows are laid out off the main thread, so they scroll in with their layout ready.
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        #if DEBUG
        let cpu0 = Self.threadCPU()
        defer { prefetchMainCPU += Self.threadCPU() - cpu0 }
        #endif
        guard let dataSource else { return }
        let ids = indexPaths.filter { $0.section != 0 }.compactMap { dataSource.itemIdentifier(for: $0) }
        // Rows already laid out measure their web bodies now; the others once their layouts arrive.
        measureAhead(ids.compactMap { id in items[id].flatMap { layouts.cached(key(for: $0)) } })
        layOutAhead(ids)
    }

    /// Lays `ids` out off the main thread (those not laid out or sized yet), then measures their web bodies.
    private func layOutAhead(_ ids: [String]) {
        let keys = ids
            .filter { !prefetching.contains($0) && shownHeights[$0] == nil }
            .compactMap { id in items[id].map { key(for: $0) } }
            .filter { layouts.cached($0) == nil }
        guard !keys.isEmpty else { return }
        prefetching.formUnion(keys.map(\.item.id))
        rowsLaidOut += keys.count
        rowsPrefetched += keys.count
        let styles = styles, scale = scale
        queue.async { [weak self] in
            #if DEBUG
            let build0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            #endif
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            #if DEBUG
            let builtOnMain = Thread.isMainThread
            let buildCPU = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - build0) / 1e9
            #endif
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    #if DEBUG
                    let cpu0 = Self.threadCPU()
                    if builtOnMain { self.prefetchLaidOutOnMain += built.count }
                    self.prefetchBuildCPU += buildCPU
                    defer { self.prefetchMainCPU += Self.threadCPU() - cpu0 }
                    #endif
                    var stored: [FeedRowLayout] = []
                    for layout in built {
                        let id = layout.key.item.id
                        self.prefetching.remove(id)
                        // A row that changed meanwhile is laid out when it shows.
                        guard let item = self.items[id], self.key(for: item) == layout.key else { continue }
                        self.layouts.store(layout, for: layout.key)
                        stored.append(layout)
                    }
                    // The rows about to scroll in: a shape none has drawn yet is drawn once at rest
                    // (the warm-up), not in the frame the row first shows; their web bodies are measured now.
                    if !stored.isEmpty { self.scheduleWarmUp(stored.map(\.key.item.id)) }
                    self.measureAhead(stored)
                }
            }
        }
    }

    /// Web bodies of rows about to scroll in are measured now, off screen, by the renderer's one measurer:
    /// the row comes in at its own height, and its web view's paint does not move it (or the rows after it).
    private func measureAhead(_ rows: [FeedRowLayout]) {
        for layout in rows {
            guard case .web(let markdown, _, _) = layout.body.content, layout.key.state.webHeight == nil else { continue }
            let id = layout.key.item.id
            WebMarkdownRenderer.shared.measure(markdown, style: .body, width: layout.body.frame.width) { [weak self] height in
                self?.measuredAhead(id, markdown: markdown, height: height)
            }
        }
    }

    /// A height measured ahead: the row keeps it. Rows the table has not sized yet take it when they come in
    /// (`heightForRowAt` lays them out with it); rows it has sized take it in the settle batch, with the heights
    /// their web views drew while the Feed moved (`applyHeldHeights`).
    private func measuredAhead(_ id: String, markdown: String, height: CGFloat) {
        guard let item = items[id], item.markdown == markdown, states[id]?.webHeight == nil else { return }
        guard shownHeights[id] == nil else {
            heldHeights[id] = (markdown, height)
            return applyHeldHeights()
        }
        states[id, default: FeedRowState()].webHeight = Double(height)
        measuredAheadIDs.insert(id)
        guard measuredAheadIDs.count == 1 else { return }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let ids = Array(self.measuredAheadIDs)
                self.measuredAheadIDs.removeAll()
                // Laid out again with the height, off the main thread; a row the table sized meanwhile takes it
                // once the Feed is still.
                self.layOutAhead(ids.filter { self.shownHeights[$0] == nil })
                for id in ids where self.shownHeights[id] != nil {
                    guard let height = self.states[id]?.webHeight, let markdown = self.items[id]?.markdown else { continue }
                    self.states[id]?.webHeight = nil
                    self.heldHeights[id] = (markdown, CGFloat(height))
                }
                self.applyHeldHeights()
            }
        }
    }

    // MARK: Web bodies

    /// The one place a Feed row is said to need a web view (each is a WebContent process), from where it is,
    /// on every layout pass of the table:
    /// - a row the table shows, its frame on screen: `visible`. It takes one once the Feed is settled (never mid-
    ///   scroll), and keeps one it holds while the Feed moves;
    /// - a row the table shows within a screen of it (the table makes cells only for rows it shows, so this is
    ///   rare: a cell kept just past the edge): `near`;
    /// - a row leaving with an animation (a stack folding away): keeps what it holds until it is gone
    ///   (`didEndDisplaying`), so it leaves drawn, not as its text;
    /// - every other cell (off screen, parked for reuse, made by an accessibility walk or a sizing pass, the
    ///   warm-up cell): `none`, and it shows its body's text at the same height.
    ///
    /// Out of its window (another tab, a screen pushed over it) its rows are `kept`: each keeps its web view, and
    /// what it drew, until a body with more demand needs one; back in the window they show at once.
    func syncWebBodies() {
        guard let table = collectionView else { return }
        let bounds = table.bounds
        if table.window == nil || table.isHidden {
            for cell in webRows.allObjects { cell.setWebDemand(.kept, mayTake: false) }
            return
        }
        var granted = Set<ObjectIdentifier>()
        let near = bounds.insetBy(dx: 0, dy: -bounds.height)
        // From the rows the table shows, by their own rects: a cell an accessibility walk prepared can sit in
        // `visibleCells` (announced to willDisplay) at a frame that is not its row's.
        for path in table.indexPathsForVisibleRows ?? [] where path.section != 0 {
            let rect = table.rectForRow(at: path)
            guard rect.intersects(near), let cell = table.cellForRow(at: path) as? FeedRowCell,
                  abs(cell.frame.minY - rect.minY) < 1 else { continue }
            cell.setWebDemand(rect.intersects(bounds) ? .visible : .near, mayTake: rowsSettled)
            granted.insert(ObjectIdentifier(cell))
            webRows.add(cell)
        }
        for case let cell as FeedRowCell in table.visibleCells where !granted.contains(ObjectIdentifier(cell)) {
            cell.setWebDemand(.none, mayTake: false)
        }
        for cell in webRows.allObjects where !granted.contains(ObjectIdentifier(cell)) {
            if Self.animatesOut(cell, in: table) {
                cell.setWebDemand(.visible, mayTake: false)
                continue
            }
            cell.setWebDemand(.none, mayTake: false)
            webRows.remove(cell)
        }
    }

    /// The screen and one screen above and below it: where a row the table shows, or is taking in or letting go
    /// through an update, can be.
    private static func nearScreen(_ table: UITableView) -> CGRect {
        table.bounds.insetBy(dx: 0, dy: -table.bounds.height)
    }

    /// A row deleted with an animation (a stack folding away): its cell is still drawn on screen, its row gone.
    private static func animatesOut(_ cell: UITableViewCell, in table: UITableView) -> Bool {
        cell.superview != nil && !cell.isHidden && table.indexPath(for: cell) == nil && cell.frame.intersects(table.bounds)
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        shownCells[ObjectIdentifier(cell)] = nil
        // Off screen now: its web view goes back at once, not when the table next reuses the cell. The whole Feed
        // leaving its window is not a row leaving the screen: its rows keep theirs (`syncWebBodies`). A row animating
        // out keeps its drawing until it is gone (`syncWebBodies`, every layout pass of the animation).
        guard let row = cell as? FeedRowCell, tableView.window != nil, !tableView.isHidden,
              !Self.animatesOut(row, in: tableView) else { return }
        row.setWebDemand(.none, mayTake: false)
        webRows.remove(row)
    }

    // MARK: Heights held while the Feed moves

    /// Web bodies' drawn heights that came in while the Feed moved (or a jump landed): the rows keep the heights
    /// they have until it is still (`applyHeldHeights`). A row that changes height under a moving list moves what
    /// the reader is looking at, and pays the table's relayout in that frame.
    private var heldHeights: [String: (markdown: String, height: CGFloat)] = [:]
    /// The held heights' layouts are being built off the main thread.
    private var heldBatchBuilding = false

    /// A row's web body drew at `height`. Still: the row takes it now. Moving: it is held for the settle batch.
    func rowWebHeight(_ id: String, _ height: CGFloat) {
        guard let item = items[id] else { return }
        let current = states[id]?.webHeight.map { CGFloat($0) } ?? shownKeys[id].flatMap { layouts.cached($0) }?.body.fullHeight
        #if DEBUG
        heightReports = Array((heightReports + ["\(id):\(Int(height.rounded()))<-\(current.map { String(Int($0.rounded())) } ?? "nil")"]).suffix(10))
        #endif
        guard current.map({ abs($0 - height) > 0.5 }) ?? true else {
            heldHeights[id] = nil
            return
        }
        heldHeights[id] = (item.markdown, height)
        applyHeldHeights()
    }

    /// The held heights go in, in one table update, once the Feed is still and no jump is landing: their layouts
    /// built off the main thread first, then applied at once, the reader's place kept (``refreshRows``: the
    /// reader's row is the apply's, ``readerRow(changing:)``; rows changing above it move the list by what they gain).
    private func applyHeldHeights() {
        guard rowsSettled, !jumpingToTop, !heldBatchBuilding, !heldHeights.isEmpty else { return }
        // And only at rest (FEED-15, ``holdsForScroll``): `rowsSettled` turns on under a finger that rests, or
        // while rows wait for rest; a row resized then kept the reader's row with an offset the gesture undid.
        // The rest check applies them (``releaseHeld``).
        if let view = collectionView, holdsForScroll(view) {
            watchForRest()
            return
        }
        let held = heldHeights
        heldHeights.removeAll()
        var keys: [FeedRowKey] = []
        var heights: [String: Double] = [:]
        for (id, body) in held {
            // A row whose body changed since it drew takes the next measurement instead.
            guard let item = items[id], item.markdown == body.markdown else { continue }
            var rowState = state(for: id)
            rowState.webHeight = Double(body.height)
            var laidOut = item
            laidOut.isRead = false
            laidOut.createdAt = .distantPast
            let key = FeedRowKey(item: laidOut, state: rowState, width: Int(width.rounded()), textSize: textSize)
            if layouts.cached(key) == nil { keys.append(key) }
            heights[id] = rowState.webHeight
        }
        guard !heights.isEmpty else { return }
        // The rows' state changes only when their layouts are ready, in the update that shows them: a row laid
        // out in between keeps the height its row has.
        let apply = {
            for (id, height) in heights { self.states[id, default: FeedRowState()].webHeight = height }
            self.refreshHeldRows(Array(heights.keys))
        }
        guard !keys.isEmpty else { return apply() }
        heldBatchBuilding = true
        rowsLaidOut += keys.count
        let styles = styles, scale = scale
        queue.async { [weak self, heights] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.heldBatchBuilding = false
                    for layout in built { self.layouts.store(layout, for: layout.key) }
                    // Moving again meanwhile: the rows keep their heights until the next settle (their layouts
                    // are ready by then). A newer height for a row wins.
                    let holds = self.collectionView.map { self.holdsForScroll($0) } ?? false
                    if holds { self.watchForRest() }
                    guard self.rowsSettled, !self.jumpingToTop, !holds else {
                        for (id, height) in heights where self.heldHeights[id] == nil {
                            if let item = self.items[id] { self.heldHeights[id] = (item.markdown, CGFloat(height)) }
                        }
                        return
                    }
                    for (id, height) in heights where self.heldHeights[id] == nil {
                        self.states[id, default: FeedRowState()].webHeight = height
                    }
                    self.refreshHeldRows(Array(heights.keys))
                    self.applyHeldHeights()
                }
            }
        }
    }

    /// The held rows take their new layouts in one table update, nothing on screen moving (`refreshRows`).
    private func refreshHeldRows(_ ids: [String]) {
        #if DEBUG
        heldBatches += 1
        #endif
        // The list's own move to keep the reader's place is not the Feed moving: rows on screen still take web
        // views at once.
        placingHeldRows = true
        defer { placingHeldRows = false }
        refreshRows(ids, animated: false)
    }

    /// A settle batch is moving the list to keep the reader's place (`refreshHeldRows`).
    private var placingHeldRows = false

    #if DEBUG
    /// Settle batches applied (tests).
    private(set) var heldBatches = 0
    /// Heights held now (tests).
    var heldHeightCount: Int { heldHeights.count }
    /// The held heights, `id:height` (tests: cmux#72002).
    var heldHeightIDs: [String] { heldHeights.map { "\($0.key):\(Int($0.value.height.rounded()))" }.sorted() }
    /// Times the Feed was marked moving, and the offset and content height of the last few (tests: cmux#72002).
    private(set) var movingMarks = 0
    private(set) var movingOffsets: [String] = []
    /// The last drawn heights rows reported: `id:height<-the height the row had` (tests: cmux#72002).
    private(set) var heightReports: [String] = []
    #endif

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // Only a row on or near the screen: an accessibility walk (XCTest's snapshot, VoiceOver) is handed a
        // prepared cell for every row, off screen too, announced here and never ended (didEndDisplaying), and the
        // record kept them all (#72334: a 5,000-row snapshot timed out). The row's rect is geometry and ends nothing.
        if let row = cell as? FeedRowCell {
            let near = Self.nearScreen(tableView)
            let rect = tableView.rectForRow(at: indexPath)
            if near.intersects(rect) {
                // At most two cells a row: this one and one other, the one at the row's rect when there is one. A
                // walk repeated over the same rows (each snapshot prepares new copies) never grows the record.
                if let id = row.layout?.key.item.id {
                    let others = shownCells.filter { $0.value !== row && $0.value.layout?.key.item.id == id }
                    let keep = others.first { abs($0.value.frame.minY - rect.minY) < 0.5 }?.key ?? others.first?.key
                    for key in others.keys where key != keep { shownCells[key] = nil }
                }
                shownCells[ObjectIdentifier(row)] = row
            }
            // A walk's copy of a row on screen is recorded too: it goes when its row leaves the screen's reach.
            shownCells = shownCells.filter { _, cell in
                // A cell whose row is gone (deleted, or never configured) stays only while it animates out; a walk's
                // copy of a deleted row gets no didEndDisplaying and would be kept for good.
                guard let id = cell.layout?.key.item.id, let path = dataSource?.indexPath(for: id) else {
                    return Self.animatesOut(cell, in: tableView)
                }
                return near.intersects(tableView.rectForRow(at: path))
            }
        }
        // A reused cell may have missed redraws (a read flag, the minute) while off screen.
        if let cell = cell as? FeedRowCell, let shown = cell.layout?.key, let item = items[shown.item.id] {
            // A cell the table kept just off screen through a width or text size change (a relayout
            // reconfigures the rows on screen only) comes back with the old width's layout: it takes
            // the row's layout now, at the height the table gives the row.
            if shown.width != Int(width.rounded()) || shown.textSize != textSize, let layout = layout(for: shown.item.id) {
                cell.apply(layout, item: item)
            }
            if cell.shownRead != item.isRead { cell.redraw(item) }
            if CACurrentMediaTime() - cell.timeDrawnAt > 30 { cell.refreshTime() }
        }
        // Near either edge: the events that left memory come back from disk before the person gets there.
        if indexPath.section != 0 { requestEdgePages(top: indexPath.row, end: indexPath.row) }
        #if DEBUG
        if FeedCellTiming.enabled { FeedCellTiming.logger.notice("FEEDCELL willDisplay \(indexPath.row, privacy: .public) y=\(Int(tableView.contentOffset.y), privacy: .public)") }
        #endif
    }

    /// Rows kept between the reader's visible rows and where a slide may drop events.
    static let edgeMargin = 5

    /// Near the end, the next older page of spilled events; near the top while newer events wait on
    /// disk (the reader went deep, MEM-CAP), the next newer page, which lands above the reader while
    /// their row stays put (the apply keeps the anchor off the top). A page that slides the window
    /// waits until the list shows what the store holds (no apply held for rest, none scheduled), and
    /// it drops nothing within `edgeMargin` rows of the reader's visible rows (the store reads part of
    /// the page, or none, when that leaves no room): the list's rows are folded and filtered, so a
    /// row count says nothing of how many events lie between the reader and an edge.
    /// `atRest`: the rest check asks (``checkEdgePages``), not a row coming on screen: the window
    /// grows only as rows come on screen near its end, as before the cap (a rest check read one page
    /// more than the reader reached, FeedReadBackPillTests on the fleet).
    private func requestEdgePages(top: Int, end: Int, atRest: Bool = false) {
        guard let view = collectionView, view.numberOfSections > 1, store.olderOnDisk > 0 || store.newerOnDisk > 0 else { return }
        let rows = view.numberOfRows(inSection: 1)
        guard rows > 0 else {
            // No row to show (a filter that matches nothing in the window): newer matches may wait on disk.
            returnToNewestAtTop(view)
            return
        }
        let nearEnd = end >= rows - Self.loadOlderLead
        // A page that grows the window without sliding it moves nothing above the reader: it loads
        // during a fling too, as before the cap.
        if nearEnd, store.olderOnDisk > 0, store.olderPageFits {
            if !atRest, store.loadOlder() {
                #if DEBUG
                logEdge("grow old=\(store.olderOnDisk)")
                #endif
            }
            return
        }
        guard !committing, !heldUntilRest, !applyScheduled, !batchInFlight, latest.first?.id == store.visibleItems.first?.id,
              latest.last?.id == store.visibleItems.last?.id else {
            #if DEBUG
            logEdge("skip behind c=\(committing) h=\(heldUntilRest) a=\(applyScheduled) b=\(batchInFlight)")
            #endif
            edgeSkipped = true
            return
        }
        // A non-animated update puts its starting offset back a turn later (``restoreAfterUpdate``):
        // the rows shown meanwhile asked for a newer page or a second slide the reader never reached
        // (fleet run at be275280).
        // A finger or a fling moves the list: the reader is where the rows are. Motion the list or UIKit
        // made (the put-back, a restore) and the moment after a commit wait for rest.
        let now = CACurrentMediaTime()
        let userMoves = view.isTracking || view.isDecelerating
        guard userMoves || (now - committedAt >= Self.restQuiet && now - lastMotion >= Self.restQuiet) else {
            edgeSkipped = true
            watchForRest()
            return
        }
        edgeSkipped = false
        let visible = (view.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map(\.row)
        guard let first = visible.min(), let last = visible.max() else { return }
        let reach = Self.loadOlderLead + Self.edgeMargin
        #if DEBUG
        logEdge("edge rows=\(rows) \(first)...\(last) top=\(top) y=\(Int(view.contentOffset.y + view.adjustedContentInset.top)) row0=\(Int(view.rectForRow(at: IndexPath(row: 0, section: 1)).minY)) old=\(store.olderOnDisk) new=\(store.newerOnDisk)")
        #endif
        // No newer page to ask for: the window's rows end within reach below (a short or folded
        // window), or a filter shows them (its page may add no row to show and so never asks for the next).
        if store.filter != .all || last + reach >= rows, returnToNewestAtTop(view) { return }
        // Within reach of both edges at once (few rows: long runs folded): a page at one edge would
        // bring the other edge's request, which undoes it, again and again with the reader still.
        // Neither slides; the window stays at the cap, as a short list's does.
        if first < Self.loadOlderLead, last >= rows - Self.loadOlderLead, store.newerOnDisk > 0 || !store.olderPageFits { return }
        // No room for an older page above the reader's bound (the window's rows above them are its
        // own, or the whole window shows on one screen, a single chat folded): nothing slides. A slide
        // there would drop the rows on screen, and at the list's true top `restoreWindow` would send it
        // straight back to the newest. Expanding the fold or scrolling on gives the rows room.
        // Each bound lies past the other edge's trigger: after a slide the reader is at least that far
        // from the edge it trimmed, so that edge's request never fires to undo it.
        if nearEnd, store.olderOnDisk > 0, first - reach >= 0, let bound = rowTime(first - reach),
           store.loadOlder(keepingFrom: bound) {
            #if DEBUG
            logEdge("slide from row \(first - reach)")
            #endif
            return
        }
        if top < Self.loadOlderLead, store.newerOnDisk > 0, store.filter == .all, last + reach < rows,
           let bound = rowTime(last + reach) {
            #if DEBUG
            logEdge("newer through row \(last + reach)")
            #endif
            store.loadNewer(keepingThrough: bound)
        }
    }

    /// At the list's top, at rest, with newer events on disk: the Feed returns to its newest, as a jump
    /// does. The rows the reader is on are the window's top, so no place is lost. True if it asked.
    @discardableResult
    private func returnToNewestAtTop(_ view: UITableView) -> Bool {
        // At the window's top: its first event row shows whole (the chips above it may be scrolled away).
        let visibleTop = view.contentOffset.y + view.adjustedContentInset.top
        let firstRowTop = view.numberOfSections > 1 && view.numberOfRows(inSection: 1) > 0
            ? view.rectForRow(at: IndexPath(row: 0, section: 1)).minY : 0
        guard store.newerOnDisk > 0, visibleTop <= firstRowTop + 0.5 else { return false }
        guard !committing, !heldUntilRest, !applyScheduled, !batchInFlight, latest.first?.id == store.visibleItems.first?.id,
              latest.last?.id == store.visibleItems.last?.id else {
            // Behind the store: the next commit asks again.
            edgeSkipped = true
            return true
        }
        // A scroll's end callback comes in the frame of its last move: the rest check asks again once
        // the list is still (it calls `checkEdgePages`).
        guard !isMoving(view) else {
            watchForRest()
            return true
        }
        #if DEBUG
        logEdge("return to newest new=\(store.newerOnDisk) y=\(Int(visibleTop))")
        #endif
        // The newest land at the Feed's top, the chips above them shown (nothing on screen moves but
        // the chips coming back).
        // A place kept for the deep window is not put back over the return (reviews 16, 17).
        keptAnchor = nil
        if visibleTop > 0.5 {
            restoringOffset = true
            view.contentOffset.y = -view.adjustedContentInset.top
            restoringOffset = false
        }
        jumpReturn = true
        store.restoreWindow()
        syncAtTop()
        return true
    }

    /// Whether the list's offset is at its true top (within half a point).
    private func atOffsetTop(_ view: UITableView?) -> Bool {
        guard let view else { return false }
        return view.contentOffset.y + view.adjustedContentInset.top <= 0.5
    }

    /// Clears the marks of a window away from the Feed's top once the rows committed were taken with
    /// nothing newer on disk; true if it cleared any.
    @discardableResult
    private func settleNewest() -> Bool {
        guard pendingShowsNewest, store.newerOnDisk == 0, sawDeep || jumpReturn else { return false }
        sawDeep = false
        jumpReturn = false
        return true
    }

    /// The time of the event a list row shows (a fold line: its stack's newest event).
    private func rowTime(_ row: Int) -> Date? {
        guard let id = dataSource?.itemIdentifier(for: IndexPath(row: row, section: 1)) else { return nil }
        let event = FeedStacks.head(ofFold: id) ?? id
        return items[event]?.createdAt ?? store.item(id: event)?.createdAt
    }

    /// At rest: the edges are checked again (a request skipped while the list was behind the store).
    /// The request itself waits while rows are held, so a slide asked for mid-motion lands at rest.
    private func checkEdgePages() {
        guard let view = collectionView else { return }
        let rows = (view.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map(\.row)
        guard let low = rows.min(), let high = rows.max() else {
            // No row to show still asks: newer matches of a filter may wait on disk.
            if view.numberOfSections > 1, view.numberOfRows(inSection: 1) == 0 { requestEdgePages(top: 0, end: 0, atRest: true) }
            return
        }
        requestEdgePages(top: low, end: high, atRest: true)
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        #if DEBUG
        FeedShiftProbe.shared.scrolled(scrollView)
        #endif
        if !restoringOffset { lastMotion = CACurrentMediaTime() }
        // Back at the top: what scrolling brought back from disk goes back there, and with newer
        // events on disk the Feed shows its newest again (`FeedStore.restoreWindow`).
        if syncAtTop(), !scrollView.isTracking { store.restoreWindow() }
        #if DEBUG
        // A jump moves only toward the top: a step away from it is something else moving the list.
        if jumpingToTop, scrollView.contentOffset.y > lastTracedOffset + 0.5 {
            trace("moved away \(Int(lastTracedOffset))->\(Int(scrollView.contentOffset.y)) size=\(Int(scrollView.contentSize.height))")
        }
        lastTracedOffset = scrollView.contentOffset.y
        #endif
        // At the top: the jump lands once this pass is over (finishJump), whether or not its animation
        // reports its end, and it is aimed back if this pass moves it off.
        if jumpingToTop, abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) <= 0.25 {
            trace("reached top")
            scheduleLandingCheck()
        }
        #if DEBUG
        if !placingHeldRows {
            movingMarks += 1
            movingOffsets = Array((movingOffsets + ["\(Int(scrollView.contentOffset.y))/\(Int(scrollView.contentSize.height))"]).suffix(6))
        }
        #endif
        if !placingHeldRows { markMoving() }
    }

    /// A status-bar tap jumps as the pill does (`scrollToTop`): with newer events on disk it returns
    /// the Feed to its newest (UIKit's own scroll would stop at the window's first row).
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard store.newerOnDisk > 0 || sawDeep else { return true }
        scrollToTop(animated: true)
        return false
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        trace("drag at \(Int(scrollView.contentOffset.y)) jumping=\(jumpingToTop)")
        jumpReturn = false
        // The person took over: a jump to the top in flight ends where they caught it.
        if jumpingToTop {
            jumpingToTop = false
            syncAtTop()
        }
        animatingScroll = false
        #if DEBUG
        // G-04: a finger-driven scroll is one frame-interval window (CMUX_MOBILE_FRAMELOG=1).
        if FeedStressRig.shared.config.autoscrollPasses == nil { FrameIntervalLog.shared.begin("feed-scroll") }
        #endif
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scrollEnded(); releaseHeld() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scrollEnded(); releaseHeld() }

    /// While the list moves away from the top, changes wait (FEED-15): a finger is on it, a drag or a
    /// deceleration runs, or UIKit moved the offset within `restQuiet`. Once rows wait, every change
    /// waits with them until the list is at rest (`releaseHeld`): one apply then, never one in the
    /// middle of a motion that a flag read as over (green-43: Fling feed-live moved the rows 47-60 pt
    /// against a deceleration). Not during a jump to the top (it keeps no anchor), not at the very
    /// top (new rows show there) and not before the first snapshot.
    private func holdsForScroll(_ view: UITableView) -> Bool {
        guard !releasing, !jumpingToTop, dataSource?.snapshot().numberOfSections ?? 0 > 0 else { return false }
        guard heldUntilRest || headerHeld || isMoving(view) else { return false }
        return !syncAtTop()
    }

    /// UIKit moves the offset, or did a moment ago: a finger down (resting or creeping; ``fingerOnList``, the
    /// landing check's seam, so a test can hold the list), a drag, a deceleration (its tail too, where the list
    /// looks still), a bounce.
    private func isMoving(_ view: UITableView) -> Bool {
        fingerOnList(view) || view.isDecelerating || CACurrentMediaTime() - lastMotion < Self.restQuiet
    }

    /// The pill counts the held rows that are new above the reader's row while they wait (the apply at
    /// rest counts them again, with the row kept in place).
    private func countHeld(_ next: [FeedItem]) {
        let fresh = FeedListPlan.heldNewAbove(next.map(\.id), anchor: visibleAnchor()?.id) {
            shownSet.contains($0) || everShown.contains($0)
        }
        if fresh != heldCounted {
            control.newAbove += fresh - heldCounted
            heldCounted = fresh
        }
    }

    /// A held apply's backstop: a tap that stops a deceleration can end it with neither
    /// `scrollViewDidEndDecelerating` nor `didEndDragging`, and a finger that rested and lifted never
    /// dragged. Checked every 0.1 s while rows wait; it releases only once the list is at rest: no
    /// finger, no drag or deceleration, and the offset left alone for `restQuiet` (the end callbacks
    /// come first).
    private var restTimer: Timer?
    private func watchForRest() {
        guard restTimer == nil else { return }
        // The controller's deinit invalidates it (a gone controller leaves nothing to release).
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let view = self.collectionView else { return }
                guard !self.isMoving(view), !self.jumpingToTop else { return }
                self.trace("released by the rest check")
                self.releaseHeld()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    /// At rest: what waited applies in one pass, with the reader's row kept in place.
    private var releasing = false
    private func releaseHeld() {
        restTimer?.invalidate()
        restTimer = nil
        if headerHeld {
            headerHeld = false
            releasing = true
            measureHeader()
            releasing = false
        }
        // Web bodies' heights held for rest go in as one settle batch (``applyHeldHeights``).
        releasing = true
        applyHeldHeights()
        releasing = false
        // Every way to rest ends here (the end callbacks and the rest timer): the edges are checked
        // again, for a page request skipped while the list was behind the store.
        defer { checkEdgePages() }
        guard heldUntilRest else { return }
        trace("released at rest")
        dropHold()
        releasing = true
        applyScheduled = true
        applyPending()
        releasing = false
    }

    /// The held rows leave the pill's count (the apply that shows them counts the ones above the reader).
    private func dropHold() {
        heldUntilRest = false
        control.newAbove = max(0, control.newAbove - heldCounted)
        heldCounted = 0
    }

    private func scrollEnded() {
        #if DEBUG
        if FeedStressRig.shared.config.autoscrollPasses == nil { FrameIntervalLog.shared.end() }
        #endif
    }

    /// The Feed moved: rows coming on screen show their bodies' text until it has been still for a moment.
    private func markMoving() {
        rowsSettled = false
        lastScroll = CACurrentMediaTime()
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            // A bounded debounce, not synchronization: 150 ms without a scroll event is "settled".
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let view = self.collectionView else { return }
                if CACurrentMediaTime() - self.lastScroll >= 0.15, !view.isTracking, !view.isDecelerating { break }
            }
            guard let self else { return }
            self.settleTask = nil
            self.rowsSettled = true
            // The rows' web bodies are granted by where they are (`syncWebBodies`), not told the Feed settled.
            self.applyHeldHeights()
            self.syncWebBodies()
            self.scheduleSpare()
        }
    }

    // MARK: Swipe actions

    /// The row's trailing actions, UIKit's own: the outermost is the full swipe.
    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard indexPath.section != 0, let id = dataSource?.itemIdentifier(for: indexPath), !FeedStacks.isFold(id), let item = items[id] else {
            return UISwipeActionsConfiguration(actions: [])
        }
        let context = context
        return item.swipeActions(store: store, open: { context.open(item) }).configuration
    }

    /// No leading actions: a rightward swipe from the leading edge opens the team drawer.
    func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        UISwipeActionsConfiguration(actions: [])
    }

    func tableView(_ tableView: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        guard let id = dataSource?.itemIdentifier(for: indexPath) else { return }
        openRow = id
        registerOpenRow(in: tableView)
    }

    /// Tells the drawer a row is open: a rightward swipe closes it and never opens the drawer (Mail).
    /// A swipe on the table is UIKit's: its own swipe recognizer drags the row closed under the
    /// finger, so closing it here too ran a second, animated close against that one, and the row
    /// jumped up a row's height for a moment. The drawer closes it only for a swipe that starts off
    /// the table. Left to UIKit, the row stays registered (the drawer drops a closer it called): a
    /// short drag springs it back open, and the row must still count as open.
    private func registerOpenRow(in tableView: UITableView) {
        RowSwipeActions.shared.setOpen(registrationKey, close: { [weak self, weak tableView] in
            guard let self, let tableView else { return }
            guard !tableView.isTracking else { return self.registerOpenRow(in: tableView) }
            tableView.setEditing(false, animated: true)
        })
    }

    func tableView(_ tableView: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        // UIKit may end the row it closed after it began the next one: only the open row's end counts.
        let id = indexPath.flatMap { dataSource?.itemIdentifier(for: $0) }
        guard id == nil || id == openRow else { return }
        openRow = nil
        RowSwipeActions.shared.setOpen(registrationKey, close: nil)
    }

    /// The row whose actions are open (UIKit keeps one open at a time).
    private var openRow: String?

    private var registrationKey: String { "feed.\(ObjectIdentifier(swipe))" }

    private func observeSwipe() {
        withObservationTracking {
            _ = swipe.demoSerial
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.swipeChanged()
                self.observeSwipe()
            }
        }
    }

    private var lastDemoSerial = 0

    private func swipeChanged() {
        guard swipe.demoSerial != lastDemoSerial else { return }
        lastDemoSerial = swipe.demoSerial
        // UIKit opens a row's actions only under a finger; the demo performs the action itself.
        if let (id, action) = swipe.demoPerform, let item = items[id] {
            let context = context
            item.swipeActions(store: store, open: { context.open(item) }).first { $0.id == action }?.action()
        }
    }

    // MARK: Row actions

    func rowOpen(_ id: String) {
        guard let item = items[id] else { return }
        context.open(item)
    }

    func rowToggleExpanded(_ id: String) {
        mutateState(id) { $0.expanded.toggle() }
    }

    func rowToggleQuote(_ id: String) {
        mutateState(id) { $0.quoteExpanded.toggle() }
    }

    func rowToggleReply(_ id: String) {
        let opening = !(states[id]?.replying ?? false)
        // No scroll before the keyboard rises: a scroll to the row's bottom here moved the row down
        // to where the keyboard then covered the field. The keyboard's frame says whether the field
        // needs a move at all (keyboardWillChangeFrame), and the list makes it with the keyboard. Once
        // the row's update ends, the field is shown again: that end puts back the offset the update
        // began with, and a keyboard already up (another row's reply) posts no frame. The field opens and
        // closes below the text being read, so the row keeps its top (``readerAnchor``).
        replyAsk.ask(opening ? id : nil)
        mutateState(id) { $0.replying = opening } then: { [weak self] in
            guard let self else { return }
            self.replyAsk.updateEnded(id)
            guard opening else { return }
            self.withKeyboardAnimation { self.revealReply(id, "opened") }
        }
        guard opening else { return }
        replyKeyboardDocked = nil
        cell(id)?.focusComposer()
    }

    func rowReplyDraft(_ id: String, _ text: String) {
        guard states[id]?.replyDraft != text else { return }
        var state = states[id] ?? FeedRowState()
        let before = items[id].map { key(for: $0) }
        state.replyDraft = text
        states[id] = state
        // Only a new line count changes the row; otherwise the field grows nothing.
        guard let item = items[id], let before, let old = layouts.cached(before) else { return growReply(id) }
        let layout = makeLayout(key(for: item))
        layouts.store(layout, for: layout.key)
        if abs(layout.height - old.height) > 0.25 || (layout.composer?.height != old.composer?.height) {
            growReply(id)
        } else {
            shownKeys[id] = layout.key
            shownHeights[id] = layout.height
            cell(id)?.apply(layout, item: items[id])
        }
    }

    /// A new line grew the reply field (or one went): the field stays above the keyboard. The row grows in
    /// one pass with its top kept, and the list moves for the grown field in that pass, just before the
    /// table's update begins (``refreshRows``, ``revealGrownReply``): the update begins at that offset, so
    /// its end, which puts back the offset it began with, undoes nothing, and each line moves the list once
    /// at most. A field that already shows moves nothing (kept from the row below, the first row on screen
    /// went up a line with each line).
    private func growReply(_ id: String) {
        refreshRows([id], animated: false, read: id, reveal: id)
    }

    /// The list's move for row `id`'s grown reply field, made inside the row's update; how far it moved.
    /// Lines faster than the table (a burst of keys, a held Return) start an update while the last one is
    /// in flight: ``refreshRows`` ends that one first, so this move comes after its end put back the offset it
    /// began with, and the place this update keeps (the moved one) goes back when this one ends
    /// (``restoreAfterUpdate``). The table has the row's old height until
    /// the update: the list's end it may move to is the one the row's growth makes (a pasted draft on the
    /// last row grows past the room below its field, and a move capped at the old end left it under the keyboard).
    private func revealGrownReply(_ id: String) -> CGFloat {
        guard let list = collectionView, let indexPath = dataSource?.indexPath(for: id) else { return 0 }
        let grown = (items[id].flatMap { layouts.cached(key(for: $0)) }?.height ?? 0) - list.rectForRow(at: indexPath).height
        let before = list.contentOffset.y
        revealReply(id, "new line", grown: max(0, grown))
        return list.contentOffset.y - before
    }

    // MARK: Keyboard

    /// The keyboard's end frame from its last notification, in screen coordinates.
    private var keyboardEnd: CGRect?
    private var keyboardDuration: TimeInterval = 0.25
    private var keyboardCurve = UIView.AnimationCurve.easeInOut.rawValue
    /// The list's bottom inset with no keyboard: room for the New Task button over its bottom.
    private var bottomRoom: CGFloat = 0
    /// The row whose Reply was just tapped: its field shows above the keyboard once the keyboard's frame is
    /// known (``FeedReplyAsk``).
    private var replyAsk = FeedReplyAsk()
    /// Whether the keyboard's last frame since Reply was tapped covers the list: nil until one comes. A
    /// field moves for no docked keyboard only once a frame has said so (a hardware keyboard), never
    /// before the keyboard's first frame.
    private var replyKeyboardDocked: Bool?

    func setBottomRoom(_ room: CGFloat) {
        guard abs(room - bottomRoom) > 0.25 else { return }
        bottomRoom = room
        applyBottomInset()
    }

    /// The keyboard rises, changes height or goes down: the list's bottom inset follows it, and a reply
    /// field with the keyboard shows above it, both in the keyboard's own animation.
    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        guard let info = note.userInfo, let end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        keyboardEnd = end
        keyboardDuration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval ?? 0.25
        keyboardCurve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? UIView.AnimationCurve.easeInOut.rawValue
        guard let list = collectionView else { return }
        // Off the window (a chat pushed over the Feed, another tab), the inset goes back to the room: a
        // keyboard that went down there left its inset for the list's return, and nothing measured it again.
        guard list.window != nil else { return applyBottomInset() }
        let up = keyboardTop(list) != nil
        replyKeyboardDocked = up
        // With no docked keyboard (a hardware keyboard, a floating one) the field that has the keyboard
        // still shows, above the list's bottom.
        let focused = visibleCells.first(where: \.replyFocused)?.layout?.key.item.id
        let updating = replyAsk.updating
        let reply = replyAsk.keyboardFrame(docked: up, focused: focused) { states[$0]?.replying == true }
        withKeyboardAnimation {
            self.applyBottomInset()
            // A row whose Reply update is in flight shows its field once the update ends (``rowToggleReply``):
            // that end puts back the offset the update began with, so a move made now went back and then came
            // again (Reduce Motion, the keyboard's frame before the update's end).
            if let reply, reply != updating { self.revealReply(reply, "keyboard") }
        }
    }

    /// The safe area changed (the host lays the list out above the keyboard, or gives the keyboard as
    /// safe area, or takes it back): the bottom inset is measured again at the end of the run-loop turn,
    /// before it is drawn. The host takes the keyboard's area back as the keyboard goes down, just before
    /// the keyboard's frame comes to the list: measured at once, the inset went first to the keyboard's
    /// height above the bars, then to the New Task room (0 -> 252 -> 68).
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        guard !insetScheduled else { return }
        insetScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.insetScheduled = false
                self.applyBottomInset()
            }
        }
    }

    /// A safe-area change's inset is measured at the end of this turn.
    private var insetScheduled = false

    /// The docked keyboard's top in the list's coordinates; nil when no keyboard covers the window's
    /// bottom (hidden, or floating on an iPad).
    private func keyboardTop(_ list: UIScrollView) -> CGFloat? {
        guard let end = keyboardEnd, let window = list.window else { return nil }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.minY < window.bounds.maxY - 0.5, frame.maxY >= window.bounds.maxY - 1 else { return nil }
        return list.convert(frame, from: window).minY
    }

    private func applyBottomInset() {
        guard let list = collectionView else { return }
        let top = keyboardTop(list)
        let inset = FeedReplyReveal.bottomInset(keyboardUp: top != nil, covered: top.map { max(0, list.bounds.maxY - $0) } ?? 0,
                                                systemInset: list.adjustedContentInset.bottom - list.contentInset.bottom, room: bottomRoom)
        guard abs(list.contentInset.bottom - inset) > 0.25 else { return }
        trace("bottom inset \(Int(list.contentInset.bottom))->\(Int(inset)) keyboard=\(top.map { "\(Int($0 - list.contentOffset.y))" } ?? "none")")
        list.contentInset.bottom = inset
        list.verticalScrollIndicatorInsets.bottom = inset
    }

    /// Moves the list as little as it can so row `id`'s reply field shows `FeedReplyReveal.gap` above the
    /// keyboard: not at all when it already does. With no docked keyboard, once the keyboard's frame has
    /// said so (a hardware keyboard, a floating one), a field that has the keyboard shows above the list's
    /// bars and its New Task room; before that frame nothing moves. Runs in the caller's animation. `why`:
    /// what asked for the move, in the DEBUG trace. `grown`: what the row grows in the update about to begin
    /// (the list's end moves down by it).
    private func revealReply(_ id: String, _ why: StaticString, grown: CGFloat = 0) {
        guard let list = collectionView, let indexPath = dataSource?.indexPath(for: id),
              let item = items[id], let composer = layouts.cached(key(for: item))?.composer else { return }
        let top = keyboardTop(list)
        let row = list.rectForRow(at: indexPath)
        let field = composer.offsetBy(dx: row.minX, dy: row.minY)
        let inset = list.adjustedContentInset
        guard let y = FeedReplyReveal.target(
            field: field, offset: list.contentOffset.y, visibleTop: list.contentOffset.y + inset.top, keyboardTop: top,
            docked: replyKeyboardDocked, focused: cell(id)?.replyFocused == true, listBottom: list.bounds.maxY,
            systemInset: inset.bottom - list.contentInset.bottom, ownInset: list.contentInset.bottom,
            minOffset: -inset.top, maxOffset: list.contentSize.height + grown + inset.bottom - list.bounds.height
        ) else { return }
        trace("reply \(id) (\(why)) field \(Int(field.minY - list.contentOffset.y))-\(Int(field.maxY - list.contentOffset.y)) keyboard \(top.map { "\(Int($0 - list.contentOffset.y))" } ?? "none") offset \(Int(list.contentOffset.y))->\(Int(y))")
        // The list places its rows (``keepReader(during:)`` keeps them there), and its own move is no motion:
        // a move the person asked for (SH-11 c), not a shift.
        listPlaced = true
        restoringOffset = true
        #if DEBUG
        FeedShiftProbe.shared.correcting { list.contentOffset.y = y }
        #else
        list.contentOffset.y = y
        #endif
        restoringOffset = false
    }

    /// Runs `changes` on the keyboard's curve and duration (its last notification's).
    private func withKeyboardAnimation(_ changes: @escaping () -> Void) {
        guard keyboardDuration > 0 else { return changes() }
        let curve = UIView.AnimationOptions(rawValue: UInt(max(0, keyboardCurve)) << 16)
        UIView.animate(withDuration: keyboardDuration, delay: 0, options: [curve, .beginFromCurrentState, .allowUserInteraction]) {
            changes()
        }
    }

    func rowSendReply(_ id: String) {
        guard let item = items[id] else { return }
        let text = (states[id]?.replyDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if item.opensTerminal {
            // Typed into the terminal's agent on its Mac; the state (sending, sent, refused) lives on the item.
            mutateState(id) { $0.replyFailure = nil; $0.replying = false; $0.replyDraft = "" }
            let route = FeedRouting.shared.replyToTerminal
            store.replyToTerminal(id, text: text) { item, text in
                guard let route else { return "Open the terminal to reply." }
                return await route(item, text)
            }
            return
        }
        let sent = FeedRouting.shared.sendPrompt?(item, text) ?? .failed("Open this chat to reply.")
        switch sent {
        case .sent(let chat):
            store.reply(id, text: text)
            if replyChats[id] !== chat {
                replyChats[id] = chat
                observeReplyChat(id, chat)
            }
            mutateState(id) { $0.replyFailure = chat.clientError; $0.replying = false; $0.replyDraft = "" }
        case .failed(let reason):
            mutateState(id) { $0.replyFailure = reason; $0.replying = false; $0.replyDraft = "" }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// The chat the reply went to: its refusal (the Mac's reason) shows under the reply.
    private func observeReplyChat(_ id: String, _ chat: AgentChatStore) {
        withObservationTracking { _ = chat.clientError } onChange: { [weak self, weak chat] in
            Task { @MainActor in
                // The chain ends when the row leaves the list or its chat changes.
                guard let self, let chat, self.replyChats[id] === chat, self.items[id] != nil else { return }
                if self.states[id]?.replyFailure != chat.clientError { self.mutateState(id, animated: false) { $0.replyFailure = chat.clientError } }
                self.observeReplyChat(id, chat)
            }
        }
    }

    func rowCopy(_ id: String) {
        guard let item = items[id] else { return }
        UIPasteboard.general.string = item.markdown
        if states[id]?.copied != true { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7) }
        mutateState(id, animated: false) { $0.copied = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.mutateState(id, animated: false) { $0.copied = false }
        }
    }

    func rowCopyCommand(_ id: String) {
        guard let item = items[id], case .permission(let request) = item.kind else { return }
        UIPasteboard.general.string = request.toolCall.command
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
    }

    func rowShare(_ id: String, from source: UIView) {
        guard let item = items[id], let host = collectionView?.window?.rootViewController else { return }
        var top = host
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        let sheet = UIActivityViewController(activityItems: [item.markdown], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = source
        sheet.popoverPresentationController?.sourceRect = source.bounds
        top.present(sheet, animated: true)
    }

    func rowRespond(_ id: String, optionID: String) {
        guard let item = items[id], case .permission(let request) = item.kind,
              let option = request.phoneOptions.first(where: { $0.id == optionID }) else { return }
        store.respond(id, option: option)
    }

    func rowDecline(_ id: String) {
        store.decline(id)
    }

    func rowQuestion(_ id: String, _ input: AgentQuestionCardState.Input) {
        guard let item = items[id], case .question(let question) = item.kind, question.isPending else { return }
        var state = states[id]?.question
            ?? QuestionDraftStore.shared.draft(for: question.id)?.restore(into: question)
            ?? AgentQuestionCardState(question: question)
        let effect = state.send(input)
        switch effect {
        case .submit(let answer):
            // The card state and draft stay until the question stops pending (a refused answer
            // brings the card back with the person's picks); applyPending clears them then.
            QuestionDraftStore.shared.save(QuestionDraft(state), for: question.id)
            mutateState(id, animated: false) { $0.question = state }
            store.answer(id, answer: answer)
        default:
            QuestionDraftStore.shared.save(QuestionDraft(state), for: question.id)
            mutateState(id) { $0.question = state }
            if effect == .beginOtherEditing { cell(id)?.focusQuestionOther() }
            if effect == .resign { cell(id)?.resignQuestionOther() }
        }
    }

    func rowCodeExpand(_ id: String) {
        mutateState(id) { $0.codeExpanded = true }
    }

    func rowMenu(_ id: String) -> UIMenu {
        guard let item = items[id] else { return UIMenu() }
        let store = store, context = context
        var children: [UIMenuElement] = [
            UIAction(title: "Open Tab", image: UIImage(systemName: "arrow.up.right.square")) { _ in context.open(item) },
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = item.markdown },
        ]
        // Everything the trailing swipe leaves out lives here (SPEC swipe rules).
        children.append(item.isRead
            ? UIAction(title: "Mark as Unread", image: UIImage(systemName: "envelope.badge")) { _ in store.markUnread(item.id) }
            : UIAction(title: "Mark as Read", image: UIImage(systemName: "envelope.open")) { _ in store.markRead(item.id) })
        children.append(UIAction(title: "Done", image: UIImage(systemName: "checkmark")) { _ in store.markDone(item.id) })
        children.append(UIAction(title: "Mute This Workspace", image: UIImage(systemName: "bell.slash")) { _ in
            _ = store.mutedWorkspaces.insert(item.workspaceID)
        })
        return UIMenu(title: item.createdAt.formatted(.dateTime.weekday(.wide).hour().minute()), options: .displayInline, children: children)
    }

    // MARK: Demo driver

    #if DEBUG
    func demo(_ command: DemoDirector.Command) {
        switch command {
        case .feedExpand(let id):
            mutateState(id) { $0.expanded = true }
        case .feedStack(let id, let expanded):
            setStack(head: id, expanded: expanded)
        case .feedReply(let id, let text):
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mutateState(id) { $0.replying = true }
                try? await Task.sleep(for: .milliseconds(500))
                var typed = ""
                for character in text {
                    typed.append(character)
                    self.rowReplyDraft(id, typed)
                    try? await Task.sleep(for: .milliseconds(35))
                }
                try? await Task.sleep(for: .milliseconds(300))
                self.rowSendReply(id)
            }
        case .answerQuestion(let questionID, let picks):
            guard let item = items.values.first(where: { if case .question(let q) = $0.kind { return q.id == questionID }; return false }),
                  case .question(let question) = item.kind else { return }
            let id = item.id
            Task { @MainActor [weak self] in
                for (index, ids) in picks.enumerated() where question.items.indices.contains(index) {
                    let entry = question.items[index]
                    try? await Task.sleep(for: .milliseconds(700))
                    for pick in ids {
                        if let row = entry.options.firstIndex(where: { $0.id == pick }) {
                            self?.rowQuestion(id, .click(row: row))
                            try? await Task.sleep(for: .milliseconds(600))
                        }
                    }
                    if entry.multiSelect { self?.rowQuestion(id, index == question.items.count - 1 ? .submit : .nextItem) }
                }
            }
        default:
            break
        }
    }
    #endif
}

/// The Feed's diffable source. A diffable table source answers no to
/// `canEditRowAt` by default, which turns off every swipe action: event rows
/// say yes (their actions are the delegate's trailing configuration), the
/// header row no.
final class FeedTableDataSource: UITableViewDiffableDataSource<FeedListController.Section, String> {
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        // A stack's fold line has no swipe actions.
        indexPath.section != 0 && itemIdentifier(for: indexPath).map { !FeedStacks.isFold($0) } ?? true
    }
}
#endif
