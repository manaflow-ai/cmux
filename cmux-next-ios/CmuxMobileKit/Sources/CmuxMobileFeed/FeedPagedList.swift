#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import OSLog
import SwiftUI
import UIKit

/// One Feed row as ``PagedList`` shows it: an event, or a stack's fold line (``FeedStacks``), with what the
/// person did to it on this screen. A change to any part reconfigures the row; its height is its
/// ``FeedRowLayout``'s, which leaves out the read flag and the time (those redraw in place).
struct FeedRow: Identifiable, Equatable, Sendable {
    var item: FeedItem
    var state: FeedRowState
    /// The row is its stack's newest event: its fold line follows with no divider between them.
    var leadsStack: Bool
    var id: String { item.id }
    var isFold: Bool { state.fold != nil }
}

/// The Feed's list model on ``PagedList`` (verify/paged-list.md): the store's events folded into stacks,
/// each row's own state (Show more, Reply, a question being answered, a web body's drawn height), the
/// rows' layouts (built off the main thread before a change shows), and everything a row asks of its list
/// (``FeedRowCellDelegate``). PagedList keeps what the reader reads in place as rows arrive, change, leave
/// or pages land (FEED-15, SH-11), counts the arrivals above them for the "N new" pill, slides rows in at
/// the top, and reads older events from the store's disk spill as the reader nears the end.
@MainActor
@Observable
final class FeedPagedModel: NSObject, FeedRowCellDelegate {
    let store: FeedStore
    /// Opens an event (the screen owns the navigation path).
    @ObservationIgnored var open: (FeedItem) -> Void = { _ in }
    /// The rows, top to bottom.
    private(set) var rows: [FeedRow] = []
    /// The stacks shown open, by their newest event's id.
    @ObservationIgnored var expandedStacks: Set<String> = []

    @ObservationIgnored private var latest: [FeedItem] = []
    @ObservationIgnored private var items: [String: FeedItem] = [:]
    @ObservationIgnored private var states: [String: FeedRowState] = [:]
    @ObservationIgnored private var folds: [String: FeedFold] = [:]
    @ObservationIgnored private var stackHeads: Set<String> = []
    @ObservationIgnored private var replyChats: [String: AgentChatStore] = [:]
    @ObservationIgnored let layouts = FeedRowLayoutCache<FeedRowLayout>()
    @ObservationIgnored private var publishScheduled = false
    @ObservationIgnored private var batchInFlight = false
    @ObservationIgnored private let queue = DispatchQueue(label: "dev.cmux.mobile.feed-layout", qos: .userInitiated)
    /// The column's width and the text size the rows are laid out for.
    @ObservationIgnored private(set) var width: CGFloat = 0
    @ObservationIgnored private var textSize = UIContentSizeCategory.large.rawValue
    @ObservationIgnored private var scale: CGFloat = 3
    /// The list's scroll view (PagedList's), found from a row view once one is in it.
    @ObservationIgnored private(set) weak var list: UIScrollView?
    @ObservationIgnored private var offsetWatch: NSKeyValueObservation?
    @ObservationIgnored private var sizeWatch: NSKeyValueObservation?
    /// The newest-rows indicator's jump (scroll to the top), as PagedList last gave it.
    @ObservationIgnored var jumpToTop: (@MainActor () -> Void)?
    /// The reader is moving the list (a drag, a fling's deceleration): web views wait, heights are held.
    @ObservationIgnored private(set) var moving = false
    /// At most this many changed rows are laid out off the main thread before a change shows; past it
    /// (a rename re-keys every event of a workspace) the rest are laid out when they come into view.
    static let batchLayoutLimit = 400
    /// Rows laid out (on the main thread or off it; tests).
    @ObservationIgnored private(set) var rowsLaidOut = 0
    /// Row values published to the list (tests).
    @ObservationIgnored private(set) var publishes = 0
    @ObservationIgnored var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    init(store: FeedStore) {
        self.store = store
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        followMinuteClock()
    }

    // MARK: Store updates

    /// The store's events, newest first: shown on the next run-loop turn, one list update for a burst.
    func update(_ next: [FeedItem]) {
        var seen = Set<String>()
        // A row id is shown once: the store's order is newest first, so the newest copy stays.
        latest = next.filter { seen.insert($0.id).inserted }
        // The first rows show in the list's first frame; later changes wait for the turn's end (a burst
        // from the Mac is one list update).
        if rows.isEmpty, !publishScheduled { return publish() }
        schedulePublish()
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.publish() }
        }
    }

    /// Folds the events into stacks, gives each row its state, lays out the rows that changed off the main
    /// thread (when rows already show), then hands the rows to the list.
    private func publish() {
        publishScheduled = false
        restoreQuestionStates()
        let open = Set(states.lazy.filter { $0.value.replying || $0.value.replyFailure != nil }.map(\.key))
        let stacks = FeedStacks(latest, expanded: &expandedStacks, open: open)
        folds = stacks.folds
        stackHeads = stacks.heads
        // So is an event read back from disk at the end: never new to the reader.
        _ = store.takeReadBack()
        let next = stacks.rows.map { FeedRow(item: $0, state: state(for: $0.id), leadsStack: stacks.heads.contains($0.id)) }
        if width > 0, !rows.isEmpty, !batchInFlight {
            let shown = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var missing: [FeedRowKey] = []
            for row in next where shown[row.id] != row {
                let key = key(for: row)
                if layouts.cached(key) == nil { missing.append(key) }
                if missing.count >= Self.batchLayoutLimit { break }
            }
            if !missing.isEmpty { return layOutInBackground(missing) }
        } else if batchInFlight {
            return
        }
        items = Dictionary(next.map { ($0.id, $0.item) }, uniquingKeysWith: { first, _ in first })
        if rows != next {
            rows = next
            publishes += 1
        }
        // Rows that left the list take their state with them.
        if states.count > items.count * 2 + 64 {
            states = states.filter { items[$0.key] != nil }
            replyChats = replyChats.filter { items[$0.key] != nil }
        }
        layouts.prune(keeping: Set(items.keys))
    }

    private func layOutInBackground(_ keys: [FeedRowKey]) {
        batchInFlight = true
        rowsLaidOut += keys.count
        let styles = styles, scale = scale
        queue.async { [weak self] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.batchInFlight = false
                    for layout in built { self.layouts.store(layout, for: layout.key) }
                    self.publish()
                }
            }
        }
    }

    /// Rows about to come into view (UIKit's prefetch): laid out off the main thread, so the row costs
    /// placing views when it scrolls in.
    func layOutAhead(_ ahead: [FeedRow]) {
        guard width > 0 else { return }
        let keys = ahead.map { key(for: $0) }.filter { layouts.cached($0) == nil }
        guard !keys.isEmpty else { return }
        let styles = styles, scale = scale
        queue.async { [weak self] in
            let built = keys.map { FeedRowLayout.make($0, styles: styles, scale: scale) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for layout in built where self.layouts.cached(layout.key) == nil { self.layouts.store(layout, for: layout.key) }
                }
            }
        }
    }

    /// A pending question's card shows its saved draft; one answered or cancelled keeps no card state.
    private func restoreQuestionStates() {
        for item in latest {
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
    }

    private func state(for id: String) -> FeedRowState {
        if let fold = folds[id] { return FeedRowState(fold: fold) }
        return states[id] ?? FeedRowState()
    }

    // MARK: Older events (paging)

    /// The list's older edge: whether there are older events to read (has-more) and whether a read is under
    /// way. The one place the list learns it, so the switch to the Mac's pages (FEED-PAGE-*, `list-notifications
    /// {window}` with its cursor and `more`, paging-design.md 3.3) changes only this and ``loadOlder()``. Today the
    /// older events are the ones the store's window spilled to disk this run (`FeedStore.olderOnDisk`).
    var olderEdge: PagedListEdge {
        guard store.olderOnDisk > 0 else { return .end }
        return store.isLoadingOlder ? .loading : .more
    }

    /// Reads the next older page (PagedList asks as the reader nears the end, and on Try Again): today the
    /// store's disk spill; with the Mac's pages, the page after the cursor the last one ended at.
    func loadOlder() { store.loadOlder() }

    // MARK: Layouts

    private var styles: NativeTextStyles { NativeTextStyles(category: UIContentSizeCategory(rawValue: textSize)) }

    /// The row's layout key: the read flag and the time are drawn, not laid out.
    private func key(for row: FeedRow, width: CGFloat? = nil) -> FeedRowKey {
        var laidOut = row.item
        laidOut.isRead = false
        laidOut.createdAt = .distantPast
        return FeedRowKey(item: laidOut, state: row.state, width: Int((width ?? self.width).rounded()), textSize: textSize)
    }

    /// Row `row`'s layout at `width` (the cache's, else built now on the main thread).
    func layout(for row: FeedRow, width: CGFloat) -> FeedRowLayout {
        if let size = list?.traitCollection.preferredContentSizeCategory.rawValue, size != textSize { textSize = size }
        let key = key(for: row, width: width)
        return layouts.value(for: key) {
            rowsLaidOut += 1
            return FeedRowLayout.make(key, styles: styles, scale: scale)
        }
    }

    /// The list's column width and text size, from the list as it lays out: rows are laid out for them.
    func noteGeometry(width newWidth: CGFloat, traits: UITraitCollection) {
        if traits.displayScale > 0 { scale = traits.displayScale }
        textSize = traits.preferredContentSizeCategory.rawValue
        guard newWidth > 0, abs(newWidth - width) > 0.5 else { return }
        width = newWidth
    }

    // MARK: Row views

    /// A new row view for a host.
    func makeCell() -> FeedRowCell {
        let cell = FeedRowCell(style: .default, reuseIdentifier: nil)
        cell.delegate = self
        return cell
    }

    /// Binds a row view to `row`: its layout at the list's width, or only its read dot when only that changed.
    func configure(_ cell: FeedRowCell, _ row: FeedRow, width: CGFloat) {
        attach(from: cell)
        guard width > 0 else { return }
        let layout = layout(for: row, width: width)
        if cell.layout?.key == layout.key {
            if cell.shownRead != row.item.isRead { cell.redraw(row.item) }
            if CACurrentMediaTime() - cell.timeDrawnAt > 30 { cell.refreshTime() }
        } else {
            cell.apply(layout, item: row.item)
        }
        cell.leadsStack = row.leadsStack
        syncWebBodiesSoon()
    }

    /// The list's scroll view, from the first row view placed in it: the model watches it scroll (web views,
    /// held heights) and moves it for a reply field.
    func attach(from view: UIView) {
        guard list == nil || list?.window == nil else { return }
        guard let scroll = sequence(first: view.superview, next: { $0?.superview }).compactMap({ $0 as? UICollectionView }).first else { return }
        guard scroll !== list else { return }
        list = scroll
        offsetWatch = scroll.observe(\.contentOffset, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }
        sizeWatch = scroll.observe(\.contentSize, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.holdKeptTop() }
        }
        #if DEBUG
        if FeedStressRig.shared.config.autoscrollPasses != nil { FeedScreenRig.scroller.attach(scroll) }
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHOWN_FRAMES"] == "1" { recordShownFrames() }
        FeedShiftProbe.shared.attach(scroll, rowCount: { [weak self] in self?.rows.count ?? 0 }, rowTops: { [weak self] in
            guard let self, let list = self.list else { return [] }
            return self.shownRows().compactMap { shown in
                guard let id = shown.cell.layout?.key.item.id else { return nil }
                return (id, shown.cell.convert(shown.cell.bounds, to: list).minY)
            }
        })
        #endif
    }

    /// The reader started or stopped moving the list (PagedList's probe).
    func setMoving(_ isMoving: Bool) {
        guard moving != isMoving else { return }
        moving = isMoving
        syncWebBodies(force: true)
        if !isMoving { applyHeldHeights() }
    }

    /// When the list's offset last moved (anyone's move: a finger, a fling, a rig's display link, the list's own).
    @ObservationIgnored private var lastScroll: CFTimeInterval = 0
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// How long the list stays put before it counts as still, as the Feed's table had it: a scroll that turns
    /// around or pauses for a frame or two is not a list at rest (rows taking web views and new heights at
    /// every turn of listperf's feed-ref scroll were a tenth of the Feed's main thread, I8).
    static let stillAfter: CFTimeInterval = 0.15

    /// The list is at rest and has not moved for ``stillAfter``: rows may take web views.
    private var still: Bool { !moving && CACurrentMediaTime() - lastScroll >= Self.stillAfter }

    /// The offset moved: once it stays put for ``stillAfter``, the rows on screen take their web views and the
    /// heights held meanwhile land.
    private func markScrolled() {
        lastScroll = CACurrentMediaTime()
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            // A bounded debounce, not synchronization: `stillAfter` without an offset move is still.
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int(Self.stillAfter * 1000)))
                if CACurrentMediaTime() - self.lastScroll >= Self.stillAfter { break }
            }
            guard let self else { return }
            self.settleTask = nil
            guard !self.moving else { return }
            self.syncWebBodies(force: true)
            self.applyHeldHeights()
        }
    }

    private func scrolled() {
        #if DEBUG
        if let list {
            FeedShiftProbe.shared.scrolled(list)
            traceRestMove(list)
        }
        #endif
        markScrolled()
        holdKeptTop()
        syncWebBodies()
    }

    // MARK: Web bodies

    @ObservationIgnored private var webSyncScheduled = false

    private func syncWebBodiesSoon() {
        guard !webSyncScheduled else { return }
        webSyncScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                self?.webSyncScheduled = false
                self?.syncWebBodies()
            }
        }
    }

    /// The one place a Feed row is said to need a web view (each is a WebContent process), from where its view
    /// is: on screen `visible` (it takes one only once the list is still), within a screen `near`, any other
    /// (off screen, waiting for reuse) `none`, showing its body's text at the same height. Out of the window (a
    /// chat pushed over the Feed, another tab) rows keep what they hold (`kept`).
    func syncWebBodies(force: Bool = false) {
        guard let list else { return }
        if list.window == nil || list.isHidden {
            webSyncedAt = nil
            for cell in webRows.allObjects { cell.setWebDemand(.kept, mayTake: false) }
            return
        }
        let bounds = list.bounds
        // While the list moves no row may take a web view, so the demands only say which rows keep one: a row
        // gives its back once it is a screen away. Measured every scroll step it was the Feed's largest cost
        // of a scroll (a Time Profiler of listperf feed-ref, I8): once per third of a screen is enough.
        let settled = still
        if !force, !settled, let at = webSyncedAt, abs(bounds.minY - at) < bounds.height / 3 { return }
        webSyncedAt = bounds.minY
        let near = bounds.insetBy(dx: 0, dy: -bounds.height)
        // From the rows the list shows, at their rows' own rects: a reused cell waiting hidden in the
        // collection view, or one an accessibility walk prepared at another row's frame, is no row on screen
        // and takes no web view (each is a WebContent process).
        var granted = Set<ObjectIdentifier>()
        for shown in shownRows(within: near) {
            shown.cell.setWebDemand(shown.rect.intersects(bounds) ? .visible : .near, mayTake: settled)
            granted.insert(ObjectIdentifier(shown.cell))
            webRows.add(shown.cell)
        }
        for cell in webRows.allObjects where !granted.contains(ObjectIdentifier(cell)) {
            cell.setWebDemand(.none, mayTake: false)
            webRows.remove(cell)
        }
    }

    /// Where the list was at the last full ``syncWebBodies(force:)`` (nil: out of its window since).
    @ObservationIgnored private var webSyncedAt: CGFloat?

    /// Row views that were given a web demand: they give it back when their row leaves the screen.
    @ObservationIgnored private let webRows = NSHashTable<FeedRowCell>.weakObjects()

    /// The event rows the list shows (at most `area` around the screen, in the list's coordinates), each at
    /// its row's own rect. Not a reused cell waiting hidden in the collection view, and not a cell an
    /// accessibility walk prepared at a frame that is not its row's (#73105): both hold a row view whose
    /// row may be one on screen.
    func shownRows(within area: CGRect? = nil) -> [(cell: FeedRowCell, rect: CGRect)] {
        guard let collection = list as? UICollectionView, collection.window != nil else { return [] }
        var shown: [(cell: FeedRowCell, rect: CGRect)] = []
        for indexPath in collection.indexPathsForVisibleItems {
            guard let attributes = collection.layoutAttributesForItem(at: indexPath),
                  area.map({ attributes.frame.intersects($0) }) ?? true,
                  let item = collection.cellForItem(at: indexPath), !item.isHidden,
                  abs(item.frame.minY - attributes.frame.minY) < 1,
                  let content = item.contentView as? FeedRowContentView, let cell = content.rowView as? FeedRowCell,
                  !cell.isHidden else { continue }
            shown.append((cell, attributes.frame))
        }
        return shown
    }

    // MARK: Heights held while the Feed moves

    /// Web bodies' drawn heights that came in while the list moved: the rows keep the heights they have
    /// until it is still. A row that changes height under a moving list moves what the reader is looking at.
    @ObservationIgnored private var heldHeights: [String: (markdown: String, height: CGFloat)] = [:]

    var heldHeightCount: Int { heldHeights.count }

    func rowWebHeight(_ id: String, _ height: CGFloat) {
        guard let item = items[id] else { return }
        let row = FeedRow(item: item, state: state(for: id), leadsStack: false)
        let current = states[id]?.webHeight.map { CGFloat($0) } ?? (width > 0 ? layout(for: row, width: width).body.fullHeight : nil)
        guard current.map({ abs($0 - height) > 0.5 }) ?? true else {
            heldHeights[id] = nil
            return
        }
        heldHeights[id] = (item.markdown, height)
        applyHeldHeights()
    }

    private func applyHeldHeights() {
        // At rest, at once (a web body measured under a still list keeps the reader's row: FeedReaderPlaceTests);
        // only rows that took a web view measure one, and they take it once the list is ``still``.
        guard !moving, !heldHeights.isEmpty else { return }
        let held = heldHeights
        heldHeights.removeAll()
        for (id, body) in held {
            // A row whose body changed since it drew takes the next measurement instead.
            guard let item = items[id], item.markdown == body.markdown else { continue }
            states[id, default: FeedRowState()].webHeight = Double(body.height)
        }
        schedulePublish()
    }

    var rowsSettled: Bool { !moving }

    // MARK: Row state

    /// Changes row `id`'s state; the list shows it on the next turn (PagedList keeps the reader's place).
    private func mutateState(_ id: String, _ change: (inout FeedRowState) -> Void) {
        var state = states[id] ?? FeedRowState()
        change(&state)
        guard states[id] != state else { return }
        states[id] = state
        schedulePublish()
    }

    /// A fold line was tapped: its stack's older events show under it, or fold away again.
    func toggleStack(fold id: String) {
        guard let head = FeedStacks.head(ofFold: id) else { return }
        setStack(head: head, expanded: !expandedStacks.contains(head))
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func setStack(head: String, expanded: Bool) {
        guard stackHeads.contains(head), expandedStacks.contains(head) != expanded else { return }
        if expanded { expandedStacks.insert(head) } else { expandedStacks.remove(head) }
        schedulePublish()
    }

    // MARK: Row actions

    func rowOpen(_ id: String) {
        guard let item = items[id] else { return }
        open(item)
    }

    func rowToggleExpanded(_ id: String) {
        keepTop(of: id)
        mutateState(id) { $0.expanded.toggle() }
    }

    func rowToggleQuote(_ id: String) {
        keepTop(of: id)
        mutateState(id) { $0.quoteExpanded.toggle() }
    }

    /// The list left its newest rows or came back to them: back at them, the store's window shrinks to its
    /// size again (as the table did at its top).
    func awayChanged(_ away: Bool) {
        trace("away \(away) rows \(rows.count) items \(store.items.count) olderOnDisk \(store.olderOnDisk) offset \(Int(list?.contentOffset.y ?? 0))")
        if !away { store.restoreWindow() }
    }

    // MARK: A toggled row keeps its top

    /// The row the person just toggled (Show more or less, a quote) and where its top was on screen: it stays
    /// there while its new height lands, also when the list's top edge cuts it (the first row on screen, partly
    /// read). PagedList keeps the rows under a cut row still, so a cut row that grows would push its own top up
    /// by its growth, the Show more out of sight (FeedShowMoreAnchorUITests); the Feed's table kept it.
    @ObservationIgnored private var keptTop: (id: String, screenY: CGFloat, until: CFTimeInterval)?
    @ObservationIgnored private var holdingTop = false

    private func keepTop(of id: String) {
        guard let list, let shown = shownRows().first(where: { $0.cell.layout?.key.item.id == id }) else { return }
        keptTop = (id, shown.rect.minY - list.contentOffset.y, CACurrentMediaTime() + 1)
    }

    /// Puts the toggled row's top back where it was (each offset or content size change for a second after
    /// the toggle, while the person does not move the list), after the run-loop turn's layout: a move inside
    /// the list's layout pass is the list's own, and its keeping puts its anchor back over it.
    private func holdKeptTop() {
        guard keptTop != nil, !keptTopScheduled else { return }
        keptTopScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.keptTopScheduled = false
                self.list?.layoutIfNeeded()
                self.applyKeptTop()
            }
        }
    }

    @ObservationIgnored private var keptTopScheduled = false

    private func applyKeptTop() {
        guard !holdingTop, let kept = keptTop, let list else { return }
        guard CACurrentMediaTime() < kept.until, !list.isTracking, !list.isDecelerating else {
            keptTop = nil
            return
        }
        guard let shown = shownRows().first(where: { $0.cell.layout?.key.item.id == kept.id }) else { return }
        let drift = shown.rect.minY - list.contentOffset.y - kept.screenY
        guard abs(drift) > 0.5 else { return }
        let lowest = -list.adjustedContentInset.top
        let highest = max(lowest, list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height)
        let y = min(max(list.contentOffset.y + drift, lowest), highest)
        guard abs(y - list.contentOffset.y) > 0.5 else { return }
        trace("kept toggled \(kept.id) \(Int(list.contentOffset.y))->\(Int(y))")
        holdingTop = true
        list.contentOffset.y = y
        holdingTop = false
    }

    func rowToggleReply(_ id: String) {
        let opening = !(states[id]?.replying ?? false)
        replyAsk.ask(opening ? id : nil)
        mutateState(id) { $0.replying = opening }
        guard opening else { return }
        replyKeyboardDocked = nil
        // The field shows above the keyboard once the row has its new height (the next layout pass).
        afterNextLayout { [weak self] in
            guard let self else { return }
            self.replyAsk.updateEnded(id)
            self.cell(id)?.focusComposer()
            self.withKeyboardAnimation { self.revealReply(id, "opened") }
        }
    }

    func rowReplyDraft(_ id: String, _ text: String) {
        guard states[id]?.replyDraft != text else { return }
        let before = states[id]?.replyDraft ?? ""
        states[id, default: FeedRowState()].replyDraft = text
        guard let item = items[id] else { return }
        var was = FeedRow(item: item, state: state(for: id), leadsStack: stackHeads.contains(id))
        was.state.replyDraft = before
        let old = layout(for: was, width: width)
        let row = FeedRow(item: item, state: state(for: id), leadsStack: stackHeads.contains(id))
        let new = layout(for: row, width: width)
        if abs(new.height - old.height) > 0.25 || new.composer?.height != old.composer?.height {
            // A new line: the row grows, and the field stays above the keyboard.
            schedulePublish()
            afterNextLayout { [weak self] in self?.revealReply(id, "new line") }
        } else {
            // The draft changes no height: the row keeps its value in the list until the next change.
            cell(id)?.apply(new, item: item)
        }
    }

    func rowSendReply(_ id: String) {
        guard let item = items[id] else { return }
        let text = (states[id]?.replyDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if item.opensTerminal {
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
                guard let self, let chat, self.replyChats[id] === chat, self.items[id] != nil else { return }
                if self.states[id]?.replyFailure != chat.clientError { self.mutateState(id) { $0.replyFailure = chat.clientError } }
                self.observeReplyChat(id, chat)
            }
        }
    }

    func rowCopy(_ id: String) {
        guard let item = items[id] else { return }
        UIPasteboard.general.string = item.markdown
        if states[id]?.copied != true { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7) }
        mutateState(id) { $0.copied = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.mutateState(id) { $0.copied = false }
        }
    }

    func rowCopyCommand(_ id: String) {
        guard let item = items[id], case .permission(let request) = item.kind else { return }
        UIPasteboard.general.string = request.toolCall.command
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
    }

    func rowShare(_ id: String, from source: UIView) {
        guard let item = items[id], let host = (list?.window ?? source.window)?.rootViewController else { return }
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

    func rowDecline(_ id: String) { store.decline(id) }

    func rowQuestion(_ id: String, _ input: AgentQuestionCardState.Input) {
        guard let item = items[id], case .question(let question) = item.kind, question.isPending else { return }
        var state = states[id]?.question
            ?? QuestionDraftStore.shared.draft(for: question.id)?.restore(into: question)
            ?? AgentQuestionCardState(question: question)
        let effect = state.send(input)
        QuestionDraftStore.shared.save(QuestionDraft(state), for: question.id)
        mutateState(id) { $0.question = state }
        switch effect {
        case .submit(let answer):
            store.answer(id, answer: answer)
        case .beginOtherEditing:
            afterNextLayout { [weak self] in self?.cell(id)?.focusQuestionOther() }
        case .resign:
            cell(id)?.resignQuestionOther()
        default:
            break
        }
    }

    func rowCodeExpand(_ id: String) { mutateState(id) { $0.codeExpanded = true } }

    func rowMenu(_ id: String) -> UIMenu {
        guard let item = items[id] else { return UIMenu() }
        let store = store, open = open
        var children: [UIMenuElement] = [
            UIAction(title: "Open Tab", image: UIImage(systemName: "arrow.up.right.square")) { _ in open(item) },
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

    /// The row's trailing swipe actions (UIKit's own, through PagedList): the outermost is the full swipe.
    /// A fold line has none.
    func swipeActions(_ row: FeedRow) -> [PagedListAction] {
        guard !row.isFold, let item = items[row.id] else { return [] }
        let open = open
        return item.swipeActions(store: store, open: { open(item) }).map { action in
            PagedListAction(action.title, systemImage: action.systemImage, tint: action.tint, removesRow: action.removesRow,
                            handler: action.action)
        }
    }

    /// The demo driver's swipe: the action a full swipe would run, performed directly.
    func performSwipe(id: String, action: String) {
        guard let item = items[id] else { return }
        let open = open
        item.swipeActions(store: store, open: { open(item) }).first { $0.id == action }?.action()
    }

    // MARK: Rows on screen

    /// The view showing row `id`, if one is on screen in the list.
    func cell(_ id: String) -> FeedRowCell? {
        shownRows().first { $0.cell.layout?.key.item.id == id }?.cell
    }

    /// Runs `body` after the list's next layout pass (a row's new height is placed by then).
    private func afterNextLayout(_ body: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                self?.list?.layoutIfNeeded()
                body()
            }
        }
    }

    private func followMinuteClock() {
        withObservationTracking {
            _ = MinuteClock.shared.now
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for shown in self.shownRows() { shown.cell.refreshTime() }
                self.followMinuteClock()
            }
        }
    }

    // MARK: Keyboard

    @ObservationIgnored private var keyboardEnd: CGRect?
    @ObservationIgnored private var keyboardDuration: TimeInterval = 0.25
    @ObservationIgnored private var keyboardCurve = UIView.AnimationCurve.easeInOut.rawValue
    /// The list's bottom inset with no keyboard: room for what floats over the list's bottom.
    @ObservationIgnored private var bottomRoom: CGFloat = 0
    @ObservationIgnored private var replyAsk = FeedReplyAsk()
    @ObservationIgnored private var replyKeyboardDocked: Bool?

    func setBottomRoom(_ room: CGFloat) {
        guard abs(room - bottomRoom) > 0.25 else { return }
        bottomRoom = room
        applyBottomInset()
    }

    /// The keyboard rises, changes height or goes down: the list's bottom inset follows it, and a reply field
    /// with the keyboard shows above it, both in the keyboard's own animation.
    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        guard let info = note.userInfo, let end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        keyboardEnd = end
        keyboardDuration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval ?? 0.25
        keyboardCurve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? UIView.AnimationCurve.easeInOut.rawValue
        guard let list else { return }
        guard list.window != nil else { return applyBottomInset() }
        let up = keyboardTop(list) != nil
        replyKeyboardDocked = up
        let focused = shownRows().first(where: \.cell.replyFocused)?.cell.layout?.key.item.id
        let updating = replyAsk.updating
        let reply = replyAsk.keyboardFrame(docked: up, focused: focused) { states[$0]?.replying == true }
        withKeyboardAnimation {
            self.applyBottomInset()
            if let reply, reply != updating { self.revealReply(reply, "keyboard") }
        }
    }

    private func keyboardTop(_ list: UIScrollView) -> CGFloat? {
        guard let end = keyboardEnd, let window = list.window else { return nil }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.minY < window.bounds.maxY - 0.5, frame.maxY >= window.bounds.maxY - 1 else { return nil }
        return list.convert(frame, from: window).minY
    }

    func applyBottomInset() {
        guard let list else { return }
        let top = keyboardTop(list)
        let inset = FeedReplyReveal.bottomInset(keyboardUp: top != nil, covered: top.map { max(0, list.bounds.maxY - $0) } ?? 0,
                                                systemInset: list.adjustedContentInset.bottom - list.contentInset.bottom, room: bottomRoom)
        guard abs(list.contentInset.bottom - inset) > 0.25 else { return }
        trace("bottom inset \(Int(list.contentInset.bottom))->\(Int(inset)) keyboard=\(top.map { "\(Int($0 - list.contentOffset.y))" } ?? "none")")
        list.contentInset.bottom = inset
        list.verticalScrollIndicatorInsets.bottom = inset
    }

    /// Moves the list as little as it can so row `id`'s reply field shows above the keyboard (an action the
    /// person asked for, SH-11 c): not at all when it already does.
    private func revealReply(_ id: String, _ why: StaticString) {
        guard let list, let cell = cell(id), let item = items[id] else { return }
        let row = FeedRow(item: item, state: state(for: id), leadsStack: false)
        guard let composer = layout(for: row, width: width).composer else { return }
        let top = keyboardTop(list)
        let rowRect = cell.convert(cell.bounds, to: list)
        let field = composer.offsetBy(dx: rowRect.minX, dy: rowRect.minY)
        let inset = list.adjustedContentInset
        guard let y = FeedReplyReveal.target(
            field: field, offset: list.contentOffset.y, visibleTop: list.contentOffset.y + inset.top, keyboardTop: top,
            docked: replyKeyboardDocked, focused: cell.replyFocused, listBottom: list.bounds.maxY,
            systemInset: inset.bottom - list.contentInset.bottom, ownInset: list.contentInset.bottom,
            minOffset: -inset.top, maxOffset: list.contentSize.height + inset.bottom - list.bounds.height
        ) else { return }
        trace("reply \(id) (\(why)) field \(Int(field.minY - list.contentOffset.y))-\(Int(field.maxY - list.contentOffset.y)) keyboard \(top.map { "\(Int($0 - list.contentOffset.y))" } ?? "none") offset \(Int(list.contentOffset.y))->\(Int(y))")
        #if DEBUG
        FeedShiftProbe.shared.correcting { list.contentOffset.y = y }
        #else
        list.contentOffset.y = y
        #endif
    }

    private func withKeyboardAnimation(_ changes: @escaping () -> Void) {
        guard keyboardDuration > 0, !reducesMotion() else { return changes() }
        let curve = UIView.AnimationOptions(rawValue: UInt(max(0, keyboardCurve)) << 16)
        UIView.animate(withDuration: keyboardDuration, delay: 0, options: [curve, .beginFromCurrentState, .allowUserInteraction]) {
            changes()
        }
    }

    // MARK: Scrolling for the demo driver and the screenshot rig

    /// Scrolls row `id` to the top of the list (DEBUG rigs: a screenshot of one event).
    func scrollTo(id: String, animated: Bool) {
        guard let list, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        // PagedList's rows follow its header's section (verify/paged-list.md, "Sections").
        guard let collection = list as? UICollectionView, collection.numberOfSections > 1,
              index < collection.numberOfItems(inSection: 1) else { return }
        collection.scrollToItem(at: IndexPath(item: index, section: 1), at: .top, animated: animated && !reducesMotion())
    }

    // MARK: Trace (DEBUG)

    /// DEBUG: what moved the list (a reply field shown, the keyboard's inset), newest last, as the list's
    /// accessibility value (UI tests attach it). Release: nothing.
    private func trace(_ line: @autoclosure () -> String) {
        #if DEBUG
        jumpTrace.append(String(format: "%.2f ", CACurrentMediaTime()) + line())
        if jumpTrace.count > traceCap { jumpTrace.removeFirst(jumpTrace.count - traceCap) }
        list?.accessibilityValue = jumpTrace.joined(separator: "\n") + FeedShiftProbe.shared.stackText
        #endif
    }

    #if DEBUG
    @ObservationIgnored private var tracedOffset: CGFloat?
    @ObservationIgnored private var lastRestTrace: CFTimeInterval = 0
    /// Symbolicating a call stack takes about 9 ms of main thread (dladdr for every frame); four a second was a
    /// third of the Feed's main thread in a Time Profiler scroll and its frame hitches. Only on request.
    private static let restStacks = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_REST_STACKS"] == "1"

    /// DEBUG: an offset move of more than 2 pt while the person does not move the list goes to the trace with
    /// who made it (the Feed's own frames and PagedList's, from the call stack): a list at rest moved only by
    /// the list's own keeping, a jump to the newest, or the Feed. The callers' frames only with
    /// CMUX_MOBILE_FEED_REST_STACKS=1.
    private func traceRestMove(_ list: UIScrollView) {
        let y = list.contentOffset.y
        defer { tracedOffset = y }
        guard let was = tracedOffset, abs(y - was) > 2, !list.isTracking, !list.isDecelerating else { return }
        // The call stack costs milliseconds: never for a rig's display link moving the list every frame
        // (listperf measured it as the Feed's own cost), and at most four a second otherwise.
        guard FeedStressRig.shared.config.autoscrollPasses == nil else { return }
        let now = CACurrentMediaTime()
        guard now - lastRestTrace > 0.25 else { return }
        lastRestTrace = now
        guard Self.restStacks else {
            trace("rest move \(Int(was))->\(Int(y))")
            return
        }
        // The frames that say who moved it: the list's, the Feed's (not this observer's), accessibility's,
        // and UIKit's own offset setters, each as its symbol (up to " + offset").
        let who = Thread.callStackSymbols.dropFirst(3).prefix(40).compactMap { frame -> String? in
            guard !frame.contains("attach4from"), !frame.contains("traceRestMove") else { return nil }
            guard ["PagedList", "Feed", "ccessib", "AX", "ContentOffset", "scrollTo", "adjust", "layoutSubviews", "updateVisibleCells"]
                .contains(where: { frame.contains($0) }) else { return nil }
            let fields = frame.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 3 else { return nil }
            let symbol = fields.dropFirst(3).prefix { $0 != "+" }.joined(separator: " ")
            return String(symbol.prefix(80))
        }.prefix(8).joined(separator: " < ")
        trace("rest move \(Int(was))->\(Int(y)) by \(who)")
    }

    @ObservationIgnored private var jumpTrace: [String] = []
    @ObservationIgnored private var traceCap = 40
    @ObservationIgnored private var shownLink: CADisplayLink?
    @ObservationIgnored private var lastShown = ""

    /// DEBUG: what the screen can show of an open reply goes to the trace as a `shown` line (its row's top,
    /// its field and the keyboard's top, in the window) whenever it changed: each run-loop turn's commit, and
    /// each display frame mid-animation. UI tests: CMUX_MOBILE_FEED_SHOWN_FRAMES=1.
    func recordShownFrames() {
        guard shownLink == nil else { return }
        traceCap = 400
        let link = CADisplayLink(target: FeedShownFrameTarget(self), selector: #selector(FeedShownFrameTarget.frame(_:)))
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

    func recordShownFrame(committed: Bool) {
        guard let list, let window = list.window else { return }
        for cell in shownRows().map(\.cell) {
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

    /// Where `view` is in `window`: as committed (the model layers), or as shown now (each layer's presentation).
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

#if DEBUG
/// The frame recorder's display-link target (a link keeps its target; the model stays weak).
@MainActor private final class FeedShownFrameTarget: NSObject {
    weak var model: FeedPagedModel?
    init(_ model: FeedPagedModel) { self.model = model }
    @objc func frame(_ link: CADisplayLink) { model?.recordShownFrame(committed: false) }
}
#endif

/// The Feed's events on PagedList: the screen's list, and the one the tests host. UIKit rows (``FeedRowContent``)
/// at their ``FeedRowLayout``'s height, laid out ahead off the main thread as UIKit prefetches them; the chips and
/// states above them (`header`); the "N new" pill (`pill`); older events read as the reader nears the end.
struct FeedEventsList<Header: View, Pill: View>: View {
    let model: FeedPagedModel
    var probe: PagedListProbe?
    var refresh: (@MainActor () async -> Void)?
    @ViewBuilder var header: () -> Header
    @ViewBuilder var pill: (PagedListNewest) -> Pill

    var body: some View {
        var list = PagedList(direction: .down, items: model.rows, phase: .loaded, edge: model.olderEdge,
                             loadMore: { [model] in model.loadOlder() }, retry: { [model] in model.loadOlder() }) { _ in EmptyView() }
            .pagedUIKitRows({ [model] row in FeedRowContent(row: row, model: model) },
                            height: { [model] row, width in model.layout(for: row, width: width).height })
            .pagedPrefetch { [model] rows in model.layOutAhead(rows) }
            .pagedHeader(header)
            .pagedSwipeActions { [model] in model.swipeActions($0) }
            .pagedNewestIndicator(pill)
            .pagedProbe(probe)
            // Back at the newest events, the store's window goes back to its size: events read back from disk
            // while the reader was deep in history go back to disk (as the Feed's table did at its top).
            .pagedOnAwayChange { [model] away in model.awayChanged(away) }
            .pagedIdentifier("feed.list")
        if let refresh { list = list.pagedRefresh(refresh) }
        return list.ignoresSafeArea(.keyboard)
    }
}

/// A Feed row on PagedList (``PagedList/pagedUIKitRows(_:height:)``): the row's UIKit view (``FeedRowCell``, or
/// ``FeedFoldCell`` for a fold line), placed at its ``FeedRowLayout``'s frames. No SwiftUI and no hosting view:
/// a row that scrolls in costs placing reused views (verify/feed-perf-20261022.md).
struct FeedRowContent: UIContentConfiguration {
    let row: FeedRow
    weak var model: FeedPagedModel?

    func makeContentView() -> any UIView & UIContentView { FeedRowContentView(configuration: self) }

    func updated(for state: any UIConfigurationState) -> FeedRowContent { self }
}

/// The view a ``FeedRowContent`` draws in: one row view, the event's or the fold line's, kept as the cell is
/// reused for other rows.
final class FeedRowContentView: UIView, UIContentView {
    private var content: FeedRowContent
    private var event: FeedRowCell?
    private var fold: FeedFoldCell?

    init(configuration: FeedRowContent) {
        content = configuration
        super.init(frame: .zero)
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var configuration: any UIContentConfiguration {
        get { content }
        set {
            guard let next = newValue as? FeedRowContent else { return }
            content = next
            apply()
        }
    }

    /// The row view that shows now.
    var rowView: UIView? { content.row.isFold ? fold : event }

    private func apply() {
        guard let model = content.model else { return }
        let width = bounds.width > 0 ? bounds.width : model.width
        if content.row.isFold {
            let view = fold ?? {
                let made = FeedFoldCell(style: .default, reuseIdentifier: nil)
                made.onToggle = { [weak model] id in model?.toggleStack(fold: id) }
                addSubview(made)
                fold = made
                return made
            }()
            view.isHidden = false
            event?.isHidden = true
            if width > 0 { view.apply(model.layout(for: content.row, width: width)) }
        } else {
            let view = event ?? {
                let made = model.makeCell()
                addSubview(made)
                event = made
                return made
            }()
            view.isHidden = false
            fold?.isHidden = true
            model.configure(view, content.row, width: width)
        }
        nameCell()
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        nameCell()
    }

    /// The list's cell is the row for accessibility (UI tests, VoiceOver): it carries the row's identifier
    /// (`feed.row.<id>`, a fold line's own id), as the Feed's table cell did, and its elements are the row view's
    /// content. The row view is a table cell class kept from the table; left in the tree it read as a cell inside
    /// the cell, and a query for the row found two.
    private func nameCell() {
        let name = content.row.isFold ? content.row.id : "feed.row.\(content.row.id)"
        if let cell = superview?.superview as? UICollectionViewCell ?? superview as? UICollectionViewCell,
           cell.accessibilityIdentifier != name {
            cell.accessibilityIdentifier = name
        }
    }

    override var accessibilityElements: [Any]? {
        get {
            if content.row.isFold { return fold.map { [$0.contentView] } }
            return event.map { [$0.contentView] }
        }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let model = content.model else { return }
        model.noteGeometry(width: bounds.width, traits: traitCollection)
        if window != nil { model.attach(from: self) }
        for view in [event, fold].compactMap({ $0 }) where view.frame != bounds { view.frame = bounds }
        // Laid out for another width (the cell's first pass, a rotation): the row takes this width's layout.
        if !content.row.isFold, let event, bounds.width > 0, event.layout.map({ abs(CGFloat($0.key.width) - bounds.width) > 0.5 }) ?? true {
            model.configure(event, content.row, width: bounds.width)
        } else if content.row.isFold, let fold, bounds.width > 0 {
            fold.apply(model.layout(for: content.row, width: bounds.width))
        }
    }
}
#endif
