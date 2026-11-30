#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import Observation
import SwiftUI
import UIKit

/// What the Feed screen reads from its list and asks of it.
@MainActor
@Observable
final class FeedListControl {
    /// The list shows its top (within 60 pt).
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
    /// Every layout pass (each scroll frame, a resize) and window change: the list grants web views to the
    /// rows that show (`FeedListController.syncWebBodies`).
    var onLayout: (() -> Void)?
    private var lastWidth: CGFloat = 0
    #if DEBUG
    /// DEBUG: the list's layout passes so far (tests count what a change costs).
    private(set) var layoutPasses = 0
    #endif

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onLayout?()
    }

    override func layoutSubviews() {
        #if DEBUG
        layoutPasses += 1
        #endif
        if abs(bounds.width - lastWidth) > 0.5 {
            lastWidth = bounds.width
            let width = bounds.width
            // Not during this layout pass: the change applies snapshots and moves the offset.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated { self?.onWidthChange?(width) }
            }
        }
        super.layoutSubviews()
        onLayout?()
    }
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
    private var states: [String: FeedRowState] = [:]
    private var items: [String: FeedItem] = [:]
    /// The events as the list shows them (the applied snapshot's order).
    private var shownOrder: [String] = []
    private var shownKeys: [String: FeedRowKey] = [:]
    /// `shownOrder` as a set, rebuilt only when the order changes.
    private var shownSet: Set<String> = []
    /// Each shown row's height (its shown layout's), so a commit reads no layout it did not change.
    private var shownHeights: [String: CGFloat] = [:]
    /// The latest events from the store, applied once per run-loop turn.
    private var pending: [FeedItem]?
    /// The store's events as last given (before stacking): a fold line's tap stacks them again.
    private var latest: [FeedItem] = []
    /// The stacks among `latest` (`FeedStacks`): each fold line by its row id, and the stacks' newest events.
    private var folds: [String: FeedFold] = [:]
    private var stackHeads: Set<String> = []
    /// The next commit is a fold line's toggle: its rows come and go with the table's own row animation.
    private var animatesNextCommit = false
    private var applyScheduled = false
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
    /// Event rows whose estimate the table asked for (`estimatedHeightForRowAt`).
    private(set) var estimateQueries = 0
    /// Row layouts built (`FeedRowLayout.make`), on the main thread or off it.
    private(set) var rowsLaidOut = 0
    /// Event rows handed to a snapshot's `reconfigureItems`.
    private(set) var rowsReconfigured = 0
    /// Event cells the cell provider bound to a layout.
    private(set) var cellsConfigured = 0
    /// A snapshot or a layout batch is still on its way (tests wait for it).
    var hasPendingWork: Bool { applyScheduled || batchInFlight }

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
        view.register(FeedRowCell.self, forCellReuseIdentifier: FeedRowCell.reuseID)
        view.register(FeedFoldCell.self, forCellReuseIdentifier: FeedFoldCell.reuseID)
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
                let cell = tableView.dequeueReusableCell(withIdentifier: FeedRowCell.reuseID, for: indexPath)
                guard let self, let row = cell as? FeedRowCell, let layout = self.layout(for: id) else { return cell }
                row.delegate = self
                self.cellsConfigured += 1
                row.apply(layout, item: self.items[id])
                row.leadsStack = self.stackHeads.contains(id)
                return row
            }
        }
        collectionView = view
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHOWN_FRAMES"] == "1" { recordShownFrames() }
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

    private var visibleCells: [FeedRowCell] { collectionView?.visibleCells.compactMap { $0 as? FeedRowCell } ?? [] }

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
            measureHeader()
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
        pending = stacks.rows
    }

    /// A fold line was tapped: its stack's older events show under it, or fold away again.
    private func toggleStack(fold id: String) {
        guard let head = FeedStacks.head(ofFold: id) else { return }
        setStack(head: head, expanded: !control.expandedStacks.contains(head))
        CmuxMobileTheme.standard.haptics.selectionChanged()
    }

    func setStack(head: String, expanded: Bool) {
        guard stackHeads.contains(head), control.expandedStacks.contains(head) != expanded else { return }
        if expanded { control.expandedStacks.insert(head) } else { control.expandedStacks.remove(head) }
        stack()
        animatesNextCommit = true
        applyScheduled = true
        applyPending()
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
        headerHeight = height
        reconfigureHeader()
        // The table reads the header's new height.
        UIView.performWithoutAnimation { collectionView?.performBatchUpdates(nil) }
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
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { FeedCellTiming.log("applyPending y=\(Int(collectionView?.contentOffset.y ?? 0))", t0) }
        #endif
        applyScheduled = false
        guard let next = pending, width > 0, collectionView != nil else { return }
        // A pending question's card shows its saved draft (a relaunch keeps a partly answered question
        // where the person left it); a question answered or cancelled keeps no card state or draft.
        for item in next {
            guard case .question(let question) = item.kind else { continue }
            if question.isPending {
                if var state = states[item.id]?.question {
                    state.update(question)
                    states[item.id, default: FeedRowState()].question = state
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
        let keys: [(String, FeedRowKey)] = next.map { item in
            if !relayingOut, let shown = shownKeys[item.id], let old = items[item.id], shown.width == widthKey, shown.textSize == size,
               shown.state == state(for: item.id), old == item {
                unchanged.insert(item.id)
                return (item.id, shown)
            }
            return (item.id, key(for: item))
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
        // Changed rows above the screen and up to one screen below it are laid out off the main thread
        // before the change shows: a row above moves everything under it, so its height is known when the
        // list moves for it (``gainsAbove``) and no estimate is put right later, under the reader. Rows
        // further below when they come in. A first load shows at once: the table asks the heights of the
        // rows it shows, and those are laid out then.
        if !shownOrder.isEmpty {
            let near = nearIDs(next)
            let missing = keys.filter { !unchanged.contains($0.0) && near.contains($0.0) && layouts.cached($0.1) == nil }.map(\.1)
            if !missing.isEmpty { computeInBackground(missing); return }
        }
        commit(next, keys: keys, unchanged: unchanged)
    }

    /// The event rows the table shows now (it keeps cells for these only).
    private func mountedIDs() -> Set<String> {
        guard let collectionView, let dataSource else { return [] }
        return Set((collectionView.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.compactMap { dataSource.itemIdentifier(for: $0) })
    }

    /// The rows above the screen, on it and one screen below it, read at their places in `next` and in
    /// the shown order (a row inserted above shifts the places; the shown order still names the rows on screen).
    private func nearIDs(_ next: [FeedItem]) -> Set<String> {
        let rows = (collectionView?.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map(\.row)
        guard let first = rows.min(), let last = rows.max() else { return [] }
        let low = 0, high = last + (last - first + 1)
        var near = Set<String>()
        if low < next.count { for item in next[low ..< min(next.count, high + 1)] { near.insert(item.id) } }
        if low < shownOrder.count { near.formUnion(shownOrder[low ..< min(shownOrder.count, high + 1)]) }
        return near
    }

    private func computeInBackground(_ keys: [FeedRowKey]) {
        guard !batchInFlight else { return }
        batchInFlight = true
        rowsLaidOut += keys.count
        let styles = styles, scale = scale
        queue.async { [weak self] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.batchInFlight = false
                    // A layout for a key that changed meanwhile is dropped (a newer one is or will be cached).
                    let current = Dictionary((self.pending ?? []).map { ($0.id, self.key(for: $0)) }, uniquingKeysWith: { first, _ in first })
                    for layout in built where current[layout.key.item.id].map({ $0 == layout.key }) ?? true {
                        self.layouts.store(layout, for: layout.key)
                    }
                    self.applyScheduled = true
                    self.applyPending()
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
            for cell in visibleCells { if let id = cell.layout?.key.item.id { cell.leadsStack = stackHeads.contains(id) } }
        }
        let animated = animatesNextCommit && !UIAccessibility.isReduceMotionEnabled && mounted == nil
        animatesNextCommit = false
        guard !plan.isEmpty || mounted != nil || dataSource.snapshot().numberOfSections == 0 else { return }
        // A jump to the top in flight keeps no anchor: restoring one would set the offset and cut the
        // jump's animation short wherever it was (the pill then left the person mid-list).
        // A fold line's toggle keeps no anchor either: its rows come and go below it, under the table's animation.
        let keepsPlace = !(syncAtTop() || jumpingToTop || animated)
        // Shown rows whose change starts above the visible top (a permission resolved above the screen, a
        // reply's sending line or refusal landing on a row under the bar): the list moves first by what
        // they gain, as in ``refreshRows``, so the table's update begins where it must end and its end,
        // which puts back the offset it began with, undoes nothing.
        let gains = keepsPlace && mounted == nil && !reconfiguring.isEmpty
            ? gainsAbove(keys.filter { reconfiguring.contains($0.0) }.map { ($0.0, layouts.cached($0.1)) }) : [:]
        var anchor = keepsPlace ? visibleAnchor() : nil
        // The first row on screen is one of them (its top under the bar): its top moves with the list.
        if let id = anchor?.id, let own = gains[id] { anchor?.delta -= own }
        let shift = gains.values.reduce(0, +)
        let previousOrder = shownOrder
        let previousSet = shownSet
        shownOrder = next.map(\.id)
        if plan.orderChanged { shownSet = Set(shownOrder) }
        if plan.orderChanged || mounted != nil {
            shownKeys = Dictionary(keys, uniquingKeysWith: { first, _ in first })
        }
        // Each changed row's height, from the layout of the key it is shown with. A row with no layout
        // yet keeps no height: the table holds its estimate and asks when the row comes in. A relayout
        // forgets every height but the rows on screen (laid out again in applyPending).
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
            dataSource.apply(snapshot, animatingDifferences: true)
        } else {
            UIView.performWithoutAnimation {
                moveForChangesAbove(shift)
                dataSource.apply(snapshot, animatingDifferences: false)
                // A shown row has a new height: the table reads the heights again.
                if heightChanged { collectionView.performBatchUpdates(nil) }
                if let anchor { restore(anchor) }
                continueJumpToTop()
            }
        }
        if let anchor {
            // Only events never shown before count as new (an undone Done or a filter switch does not).
            let fresh = FeedListPlan.fresh(plan.inserted, seen: &everShown)
            let above = shownOrder.prefix { $0 != anchor.id }.count { fresh.contains($0) && !FeedStacks.isFold($0) }
            if above > 0 { control.newAbove += above }
        } else {
            let fresh = FeedListPlan.fresh(plan.inserted, seen: &everShown)
            if FeedArrival.springs(fresh: fresh, order: shownOrder, hadRows: !previousOrder.isEmpty, atTop: !jumpingToTop) {
                springIn(fresh)
            }
        }
        if !plan.inserted.isEmpty || !plan.reconfigure.isEmpty { scheduleWarmUp(plan.inserted + plan.reconfigure) }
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
                #if DEBUG
                let t0 = CACurrentMediaTime()
                defer { FeedCellTiming.log("warm", t0) }
                #endif
                let layout = self.warmQueue.removeFirst()
                let cell = self.warmCell
                cell.frame = CGRect(x: 0, y: 0, width: CGFloat(layout.key.width), height: layout.height)
                cell.overrideUserInterfaceStyle = self.collectionView?.traitCollection.userInterfaceStyle ?? .unspecified
                cell.apply(layout, item: self.items[layout.key.item.id])
                cell.layoutIfNeeded()
                let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
                _ = renderer.image { context in cell.layer.render(in: context.cgContext) }
                self.pumpWarmUp()
            }
        }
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
        refreshRows([id], animated: animated, then: then)
    }

    /// Lays out `ids` again at once (a row's own state changed) and reconfigures them, keeping the reader's
    /// place whoever changed the row: what is above where its change starts stays where it is on screen
    /// (``readerAnchor``). `then` runs once the table's update has ended: its end puts back the offset the
    /// update began with, so a move of the list made before then is undone (a reply field shown above the
    /// keyboard went back under it). `reveal`: a row whose reply field grew; the list moves for it in this
    /// pass, just before the update begins (``revealGrownReply``). `anchoredOnCells`: the kept row's place is read
    /// from its cell, which the table's row rect can be ahead of (the settle batch: a row above measured since the
    /// last layout pass moves the rect, not yet the cells).
    private func refreshRows(_ ids: [String], animated: Bool, reveal: String? = nil, anchoredOnCells: Bool = false,
                             then: (() -> Void)? = nil) {
        guard let dataSource, let collectionView else { return }
        // In the list's order: the reader's place is kept from the first changed row on screen.
        let present = ids.filter { shownKeys[$0] != nil && items[$0] != nil }
            .compactMap { id in dataSource.indexPath(for: id).map { (id, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
        guard !present.isEmpty else { return }
        // The new layouts first: the reader's place depends on where a row's change starts.
        var keys: [String: FeedRowKey] = [:]
        for id in present {
            guard let item = items[id] else { continue }
            let key = key(for: item)
            if layouts.cached(key) == nil { layouts.store(makeLayout(key), for: key) }
            keys[id] = key
        }
        // Kept from the row after it, a row that grew or shrank under the bar (a tap, a new line, a reply
        // refused later, a web body measured) moved the text the reader saw by the change's height.
        let first = jumpingToTop ? nil : present.lazy.compactMap { self.readerAnchor($0, to: keys[$0]) }.first
        let keepsPlace = !jumpingToTop && (first != nil || !syncAtTop())
        var anchor = first ?? (keepsPlace ? visibleAnchor(excluding: Set(present)) : nil)
        // A change that starts above the screen (or a row above it) moves nothing on screen: the list moves
        // first by what those rows gain or lose, whether or not another row is on screen to keep (a long
        // body filling the screen), so the table's update begins where it must end (its end puts back the
        // offset it began with: a move made after was undone a turn later and the reader's text moved).
        let shift = keepsPlace ? gainsAbove(present.map { ($0, keys[$0].flatMap { self.layouts.cached($0) }) }).values.reduce(0, +) : 0
        // The field's move for a new line, the last read before the update begins: a cell read after it
        // ended the update in flight and put back the offset it began with, undoing the move. The place
        // kept is the moved one.
        if anchoredOnCells, let kept = anchor, let shown = cell(kept.id) { anchor?.delta = shown.frame.minY - collectionView.contentOffset.y }
        if let reveal, present.contains(reveal) { anchor?.delta -= revealGrownReply(reveal) }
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
        let animate = animated && shift == 0 && !UIAccessibility.isReduceMotionEnabled
        let resize = {
            self.moveForChangesAbove(shift)
            dataSource.apply(snapshot, animatingDifferences: animate)
            collectionView.performBatchUpdates(nil) { _ in then?() }
            if let anchor { self.restore(anchor) }
            self.continueJumpToTop()
        }
        if animate { resize() } else { UIView.performWithoutAnimation(resize) }
    }

    /// When the last arrival's soft tap played (``FeedArrival/taps(now:last:)``).
    private var lastArrivalTap: TimeInterval?

    /// Live events just inserted at the top while the reader is there (``FeedArrival``): each new row drops
    /// in from a little above and fades up, and every row already on screen starts where it was and slides
    /// down by the new rows' height, so nothing jumps (all of them move together, on one spring). One soft
    /// tap, at most every ``FeedArrival/hapticGap`` seconds, and only while the Feed is on screen in the
    /// foreground. Reduce Motion: the new rows fade in and nothing moves. The model values are set at once
    /// (UIView animations), so a row reused mid-spring is never left offset.
    private func springIn(_ fresh: Set<String>) {
        guard let collectionView, let dataSource, collectionView.window != nil else { return }
        collectionView.layoutIfNeeded()
        let visible = (collectionView.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        var newRows: [UITableViewCell] = []
        var oldRows: [UITableViewCell] = []
        var drop: CGFloat = 0
        for indexPath in visible {
            guard let id = dataSource.itemIdentifier(for: indexPath), let row = collectionView.cellForRow(at: indexPath) else { continue }
            if fresh.contains(id) {
                newRows.append(row)
                drop += row.bounds.height
            } else {
                oldRows.append(row)
            }
        }
        guard !newRows.isEmpty else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        for row in newRows {
            row.alpha = 0
            if !reduceMotion { row.transform = CGAffineTransform(translationX: 0, y: -min(row.bounds.height * 0.4, 28)) }
        }
        if !reduceMotion {
            for row in oldRows { row.transform = CGAffineTransform(translationX: 0, y: -drop) }
        }
        let settle = {
            for row in newRows + oldRows {
                row.alpha = 1
                row.transform = .identity
            }
        }
        if reduceMotion {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: settle)
        } else {
            UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState], animations: settle)
        }
        let now = CACurrentMediaTime()
        if collectionView.window?.windowScene?.activationState == .foregroundActive,
           FeedArrival.taps(now: now, last: lastArrivalTap) {
            lastArrivalTap = now
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.6)
        }
    }

    private func cell(_ id: String) -> FeedRowCell? {
        guard let indexPath = dataSource?.indexPath(for: id) else { return nil }
        return collectionView?.cellForRow(at: indexPath) as? FeedRowCell
    }

    // MARK: Anchoring

    private struct Anchor { var id: String; var delta: CGFloat }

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

    /// The reader's place when row `id` changes to the layout of `key`: what is above the row's first
    /// changed part (``FeedRowLayout/changeTop(from:to:)``) stays where it is on screen. A change that
    /// starts on screen (or below it) keeps the row's top, so only what is below the change moves; one
    /// that starts above the screen (Show less of a body read to its end, a web body measured above the
    /// reader) gives nil, and the row after it is kept: nothing on screen moves. A row off screen gives
    /// nil too (the first row on screen is kept). With no shown layout to compare, the change starts at
    /// the row's top.
    private func readerAnchor(_ id: String, to key: FeedRowKey?) -> Anchor? {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return nil }
        // The cell holds the layout it shows; the cache keeps one layout per row, the new one by now. Read
        // first: it ends a table update still in flight, whose end puts back the offset it began with.
        let old = cell(id)?.layout, new = key.flatMap { layouts.cached($0) }
        let frame = collectionView.rectForRow(at: indexPath)
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        guard frame.maxY > visibleTop, frame.minY < visibleBottom else { return nil }
        let change = old.flatMap { old in new.map { FeedRowLayout.changeTop(from: old, to: $0) } } ?? 0
        guard frame.minY + change >= visibleTop - 0.5 else { return nil }
        return Anchor(id: id, delta: frame.minY - collectionView.contentOffset.y)
    }

    /// What each of `rows` (a changed row and its new layout; nil: none yet) gains above the visible top,
    /// for the rows the table shows (under the bar, or the top of one filling the screen) whose change starts
    /// above it (``FeedRowLayout/changeTop(from:to:)``). The table keeps the top of the first row it shows
    /// through its update, so what such a row gains above the screen moved everything under it; the list
    /// moves by their sum before the update, so nothing on screen moves. A row wholly above the ones it
    /// shows needs no move: the table keeps its rows in place through that one's change itself. The cells
    /// are read first: that ends a table update still in flight (its offset put back) before the offset is read.
    private func gainsAbove(_ rows: [(String, FeedRowLayout?)]) -> [String: CGFloat] {
        guard let collectionView, let dataSource else { return [:] }
        let shown = rows.map { cell($0.0)?.layout }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var gains: [String: CGFloat] = [:]
        for ((id, new), old) in zip(rows, shown) {
            guard let new, let old, let indexPath = dataSource.indexPath(for: id) else { continue }
            let frame = collectionView.rectForRow(at: indexPath)
            guard frame.minY < visibleTop - 0.5, abs(new.height - frame.height) > 0.25 else { continue }
            if frame.minY + FeedRowLayout.changeTop(from: old, to: new) < visibleTop - 0.5 { gains[id] = new.height - frame.height }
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
        collectionView.contentOffset.y = y
        collectionView.layoutIfNeeded()
    }

    private func restore(_ anchor: Anchor) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: anchor.id) else { return }
        collectionView.layoutIfNeeded()
        let frame = collectionView.rectForRow(at: indexPath)
        let minY = -collectionView.adjustedContentInset.top
        let maxY = max(minY, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = min(max(frame.minY - anchor.delta, minY), maxY)
        if abs(y - collectionView.contentOffset.y) > 0.25 {
            trace("restore \(Int(collectionView.contentOffset.y))->\(Int(y)) top=\(control.atTop)")
            collectionView.contentOffset.y = y
        }
    }

    // MARK: Commands

    /// DEBUG: what moved the list around a jump to the top, newest last, as the list's
    /// accessibility value (the pill UI tests attach it). Release: nothing.
    private func trace(_ line: @autoclosure () -> String) {
        #if DEBUG
        jumpTrace.append(String(format: "%.2f ", CACurrentMediaTime()) + line())
        if jumpTrace.count > traceCap { jumpTrace.removeFirst(jumpTrace.count - traceCap) }
        collectionView?.accessibilityValue = jumpTrace.joined(separator: "\n")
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

    func scrollToTop(animated: Bool) {
        guard let collectionView else { return }
        let top = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
        // Reduce Motion: the list is at its top at once.
        jumpingToTop = animated && !UIAccessibility.isReduceMotionEnabled && abs(collectionView.contentOffset.y - top.y) > 0.25
        trace("jump from \(Int(collectionView.contentOffset.y)) to \(Int(top.y)) animated=\(jumpingToTop)")
        collectionView.setContentOffset(top, animated: jumpingToTop)
        if !jumpingToTop {
            if collectionView.contentOffset != top { collectionView.contentOffset = top }
            reachedTop()
        }
        // A jump clears the count when it reaches the top (scrollViewDidScroll), so the pill keeps
        // it until then and keeps it when a touch stops the jump on the way.
    }

    /// Whether the list shows its top (within 60 pt), read from the live offset and published to
    /// the screen. Read where it decides something, never from the last scroll callback: a jump's
    /// landing can reach the top with no `scrollViewDidScroll` at the final offset, and a stale
    /// "not at top" made every new event keep the reader's row in place, pushing the list back down
    /// by each event's height right after the pill landed it at the top.
    @discardableResult
    private func syncAtTop() -> Bool {
        guard let collectionView else { return control.atTop }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top < 60
        if top != control.atTop { control.atTop = top }
        if top { reachedTop() }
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
        trace("touch during jump at \(Int(collectionView.contentOffset.y))")
        jumpingToTop = false
        // Within the last stretch (the pill already gone) the jump finishes: it lands at the top.
        let here = control.atTop ? CGPoint(x: 0, y: -collectionView.adjustedContentInset.top) : collectionView.contentOffset
        collectionView.setContentOffset(here, animated: false)
    }

    /// A snapshot applied during a jump to the top can move or stop the animated offset: aim at
    /// the top again so the jump still lands there.
    private func continueJumpToTop() {
        guard jumpingToTop, let collectionView else { return }
        trace("re-aim at \(Int(collectionView.contentOffset.y))")
        collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: true)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        trace("animation end at \(Int(scrollView.contentOffset.y)) jumping=\(jumpingToTop) top=\(control.atTop)")
        defer { syncAtTop() }
        guard jumpingToTop else { return }
        jumpingToTop = false
        // Land exactly at the top, whatever changed while the list moved.
        let top = -scrollView.adjustedContentInset.top
        if abs(scrollView.contentOffset.y - top) > 0.25 { scrollView.contentOffset.y = top }
    }

    func scrollTo(id: String, animated: Bool) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: id) else { return }
        let frame = collectionView.rectForRow(at: indexPath)
        // The row's top under the bars (scrollToItem(.top) ignores the safe area's top inset).
        let maxY = max(-collectionView.adjustedContentInset.top,
                       collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let y = min(frame.minY - collectionView.adjustedContentInset.top, maxY)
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
    /// shown since meets no 140 pt guess that UIKit corrects by moving the offset. A lookup, never a layout.
    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        guard indexPath.section != 0 else { return headerHeight > 0 ? headerHeight : Self.estimatedRowHeight }
        estimateQueries += 1
        guard let id = dataSource?.itemIdentifier(for: indexPath) else { return Self.estimatedRowHeight }
        return shownHeights[id] ?? shownKeys[id].flatMap { layouts.cached($0)?.height } ?? Self.estimatedRowHeight
    }

    // MARK: Prefetch

    /// Rows a prefetch is laying out now.
    private var prefetching: Set<String> = []

    /// UIKit's prefetch (about a screen ahead in the scroll direction) is the list's overscan: those
    /// rows are laid out off the main thread, so they scroll in with their layout ready.
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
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
        let styles = styles, scale = scale
        queue.async { [weak self] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    var stored: [FeedRowLayout] = []
                    for layout in built {
                        let id = layout.key.item.id
                        self.prefetching.remove(id)
                        // A row that changed meanwhile is laid out when it shows.
                        guard let item = self.items[id], self.key(for: item) == layout.key else { continue }
                        self.layouts.store(layout, for: layout.key)
                        stored.append(layout)
                    }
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

    /// A row deleted with an animation (a stack folding away): its cell is still drawn on screen, its row gone.
    private static func animatesOut(_ cell: UITableViewCell, in table: UITableView) -> Bool {
        cell.superview != nil && !cell.isHidden && table.indexPath(for: cell) == nil && cell.frame.intersects(table.bounds)
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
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
        guard current.map({ abs($0 - height) > 0.5 }) ?? true else {
            heldHeights[id] = nil
            return
        }
        heldHeights[id] = (item.markdown, height)
        applyHeldHeights()
    }

    /// The held heights go in, in one table update, once the Feed is still and no jump is landing: their layouts
    /// built off the main thread first, then applied at once, the reader's place kept by the rule #66322's
    /// change-above rule follows (what is on screen does not move: a row changing on or below the screen's top
    /// keeps its top, rows changing above it move the list by what they gain).
    private func applyHeldHeights() {
        guard rowsSettled, !jumpingToTop, !heldBatchBuilding, !heldHeights.isEmpty else { return }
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
                    guard self.rowsSettled, !self.jumpingToTop else {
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
        refreshRows(ids, animated: false, anchoredOnCells: true)
    }

    /// A settle batch is moving the list to keep the reader's place (`refreshHeldRows`).
    private var placingHeldRows = false

    #if DEBUG
    /// Settle batches applied (tests).
    private(set) var heldBatches = 0
    /// Heights held now (tests).
    var heldHeightCount: Int { heldHeights.count }
    #endif

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // A reused cell may have missed redraws (a read flag, the minute) while off screen.
        if let cell = cell as? FeedRowCell, let id = cell.layout?.key.item.id, let item = items[id] {
            if cell.shownRead != item.isRead { cell.redraw(item) }
            if CACurrentMediaTime() - cell.timeDrawnAt > 30 { cell.refreshTime() }
        }
        // Near the end: the events that left memory come back from disk before the person gets there.
        if indexPath.section != 0, store.olderOnDisk > 0,
           indexPath.row >= tableView.numberOfRows(inSection: indexPath.section) - Self.loadOlderLead {
            store.loadOlder()
        }
        #if DEBUG
        if FeedCellTiming.enabled { FeedCellTiming.logger.notice("FEEDCELL willDisplay \(indexPath.row, privacy: .public) y=\(Int(tableView.contentOffset.y), privacy: .public)") }
        #endif
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Back at the top: what scrolling brought back from disk goes back there.
        if syncAtTop(), !scrollView.isTracking { store.restoreWindow() }
        #if DEBUG
        // A jump moves only toward the top: a step away from it is something else moving the list.
        if jumpingToTop, scrollView.contentOffset.y > lastTracedOffset + 0.5 {
            trace("moved away \(Int(lastTracedOffset))->\(Int(scrollView.contentOffset.y)) size=\(Int(scrollView.contentSize.height))")
        }
        lastTracedOffset = scrollView.contentOffset.y
        #endif
        // At the top exactly: the jump is over, whether or not its animation reported its end.
        if jumpingToTop, abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) <= 0.25 {
            trace("reached top")
            jumpingToTop = false
        }
        if !placingHeldRows { markMoving() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        trace("drag at \(Int(scrollView.contentOffset.y)) jumping=\(jumpingToTop)")
        // The person took over: a jump to the top in flight ends where they caught it.
        jumpingToTop = false
        #if DEBUG
        // G-04: a finger-driven scroll is one frame-interval window (CMUX_MOBILE_FRAMELOG=1).
        if FeedStressRig.shared.config.autoscrollPasses == nil { FrameIntervalLog.shared.begin("feed-scroll") }
        #endif
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scrollEnded() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scrollEnded() }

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
            self.applyHeldHeights()
            self.syncWebBodies()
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
        mutateState(id) { $0.replying = opening } then: { [weak self] in
            guard let self else { return }
            self.replyAsk.updateEnded(id)
            guard opening else { return }
            self.withKeyboardAnimation { self.revealReply(id, "opened") }
        }
        replyAsk.ask(opening ? id : nil)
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
        refreshRows([id], animated: false, reveal: id)
    }

    /// The list's move for row `id`'s grown reply field, made inside the row's update; how far it moved.
    /// Lines faster than the table (a burst of keys, a held Return) start an update while the last one is
    /// in flight: reading a row's cell then ends that one, and UIKit puts back the offset it began with. A
    /// move made before that was undone (a committed frame showed the field under the keyboard until the
    /// next turn moved the list again), so the move comes after it.
    private func revealGrownReply(_ id: String) -> CGFloat {
        guard let list = collectionView else { return 0 }
        _ = cell(id)
        let before = list.contentOffset.y
        revealReply(id, "new line")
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
        let reply = replyAsk.keyboardFrame(docked: up, focused: focused) { states[$0]?.replying == true }
        withKeyboardAnimation {
            self.applyBottomInset()
            if let reply { self.revealReply(reply, "keyboard") }
        }
    }

    /// The safe area changed (the host lays the list out above the keyboard, or gives the keyboard as
    /// safe area, or takes it back): the bottom inset is measured again.
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        applyBottomInset()
    }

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
    /// what asked for the move, in the DEBUG trace.
    private func revealReply(_ id: String, _ why: StaticString) {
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
            minOffset: -inset.top, maxOffset: list.contentSize.height + inset.bottom - list.bounds.height
        ) else { return }
        trace("reply \(id) (\(why)) field \(Int(field.minY - list.contentOffset.y))-\(Int(field.maxY - list.contentOffset.y)) keyboard \(top.map { "\(Int($0 - list.contentOffset.y))" } ?? "none") offset \(Int(list.contentOffset.y))->\(Int(y))")
        list.contentOffset.y = y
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
        CmuxMobileTheme.standard.haptics.impact(.light, intensity: 1)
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
        if states[id]?.copied != true { CmuxMobileTheme.standard.haptics.impact(.light, intensity: 0.7) }
        mutateState(id, animated: false) { $0.copied = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.mutateState(id, animated: false) { $0.copied = false }
        }
    }

    func rowCopyCommand(_ id: String) {
        guard let item = items[id], case .permission(let request) = item.kind else { return }
        UIPasteboard.general.string = request.toolCall.command
        CmuxMobileTheme.standard.haptics.impact(.light, intensity: 0.7)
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
