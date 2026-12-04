#if os(iOS)
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import Observation
import OSLog
import SwiftUI
import UIKit

/// Engine A's scroll view: tells the list before each layout pass (rows coming into view get their
/// real heights first, so nothing on screen is ever laid out at an estimate) and after it.
@MainActor
final class EngineACollectionView: UICollectionView {
    var willLayout: (() -> Void)?
    var didLayout: (() -> Void)?
    var didLayoutList: (() -> Void)?

    /// Content insets are manual; the system top edge effect needs the transcript's top boundary.
    var edgeTopInset: CGFloat = 0 {
        didSet { if edgeTopInset != oldValue { safeAreaInsetsDidChange() } }
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = max(insets.top, edgeTopInset)
        return insets
    }

    override func layoutSubviews() {
        willLayout?()
        super.layoutSubviews()
        didLayoutList?()
        didLayout?()
    }
}

/// Engine A's transcript list: one diffable section per turn, one item per row (the same rows the
/// current engine builds, `ChatTranscriptBuilder`), laid out by ``EngineALayout`` from
/// ``EngineAGeometry``.
///
/// Heights are known before rows show. A native row's layout (attributed text measured with TextKit at
/// the column's width, `ChatNativeLayout`) is made off the main thread for every row the transcript
/// holds, newest first; a SwiftUI row is measured once by an offscreen cell while the list rests.
/// Rows that come into view before theirs landed (a fling past the precomputed band) are made in the
/// layout pass before they draw (`settleViewport`). Each landing changes the geometry with the
/// reader's row held in place (`mutateGeometry`): a height that changes above the reader moves the
/// offset by exactly that change in the same main-thread turn, so the row being read moves 0 pt.
@MainActor
final class EngineAList: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    let collectionView: EngineACollectionView
    let geometry: EngineAGeometry
    let layout: EngineACompositionalLayout
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    private(set) var source: ChatTranscriptSource
    var context: ChatRowContext { lookup.context }
    private var builder: ChatTranscriptBuilder
    private let lookup: ChatRowLookup
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    private var sizer: EngineAHostedSizer!

    /// Told when the content height changed outside a layout pass (the controller places the content
    /// against the composer in the same turn: a following reader stays on the newest row).
    var contentChanged: (() -> Void)?
    /// The controller's scroll handling (following, the jump button, the keyboard).
    weak var scrollDelegate: (any UIScrollViewDelegate)?
    /// The top of what the reader sees, under the header (content y): set by the controller.
    var readerTop: () -> CGFloat = { 0 }
    /// Whether the transcript opens on its newest rows.
    var opensOnNewest: () -> Bool = { true }

    // MARK: State

    private struct ShownTurn {
        var generation: Int
        var ids: [String]
        var rows: [ChatRow]
    }

    /// Each turn as last shown: its build generation and rows.
    private var shownTurns: [String: ShownTurn] = [:]
    /// The turn order last applied to the data source, and each turn's row ids there.
    private var appliedOrder: [String] = []
    private var appliedIDs: [String: [String]] = [:]
    /// Rows redrawn on the next reload although their content is the same.
    private var forced: Set<String> = []
    /// Rows that arrived live (after the replayed history): they fade in when first shown.
    private var fadeIn: Set<String> = []
    /// Older turns that came in above the rows shown: held out once, until their native rows are laid
    /// out, so they go in at their real heights.
    private var heldOnce: Set<String> = []
    private var loaded = false
    private var primed = false
    private var shownDisclosures = -1
    private var appliedHeldRefresh = 0

    /// SwiftUI rows' measured heights, per row: a few (revision, disclosures, width) states each.
    private struct Measured: Equatable {
        var revision: Int
        var fold: Int
        var width: CGFloat
        var height: CGFloat
    }
    private var measured: [String: [Measured]] = [:]
    /// SwiftUI rows to measure while the list rests, nearest the reader first.
    private var measureQueue: [String] = []
    private var measureScheduled = false
    /// Native rows whose off-main layout is on its way.
    private var pendingNative: Set<String> = []
    /// A disclosure spring is running: rows keep the heights the spring animates to.
    private var foldSprings = 0
    /// Heights the on-screen SwiftUI rows reported during a spring, applied when it ends.
    private var reportedDuringSpring: [String: (revision: Int, fold: Int, height: CGFloat)] = [:]
    private var reportsScheduled = false
    private var reported: [String: (revision: Int, fold: Int, height: CGFloat)] = [:]

    // MARK: Counters (tests, the rig's log, the bench)

    private(set) var reloads = 0
    private(set) var snapshotApplies = 0
    private(set) var rowsWeighed = 0
    private(set) var settledNow = 0
    private(set) var anchorMoves = 0
    private(set) var reloadTime: Duration = .zero
    /// The reader's row moved on screen with no finger, coast or scroll animation (`watchReader`),
    /// the largest such move, their sum, and the change that made the largest (``Change``).
    private(set) var readerMoves = 0
    private(set) var readerMoveMaxPt: CGFloat = 0
    private(set) var readerMoveSumPt: CGFloat = 0
    private(set) var readerMoveCause = 0

    /// What changed the geometry last (the reader watch names it).
    enum Change: Int {
        case none = 0, reload, settle, native, measure, report, environment, fold, offset = 9
    }
    private var lastChange: Change = .none
    private var watched: (id: String, y: CGFloat)?

    init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
        let source = ChatTranscriptSource.chat(store)
        self.source = source
        lookup = ChatRowLookup(context: ChatRowContext(store: store, surface: surface, turns: source.turns))
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        let geometry = EngineAGeometry()
        self.geometry = geometry
        let capBox = ColumnCapBox()
        self.capBox = capBox
        layout = EngineALayout.make(geometry: geometry) { width in capBox.columnWidth(in: width) }
        collectionView = EngineACollectionView(frame: .zero, collectionViewLayout: layout)
        super.init()
        layout.rowID = { [weak geometry] indexPath in geometry?.id(at: indexPath) }
        sizer = EngineAHostedSizer(in: collectionView)
        dataSource = makeDataSource()
        lookup.showAll = { [weak self] id in self?.showAll(id) }
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.selfSizingInvalidation = .disabled
        collectionView.willLayout = { [weak self] in self?.settleViewport() }
        collectionView.didLayoutList = { [weak self] in self?.watchReader() }
        collectionView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: EngineACollectionView, _: UITraitCollection) in
            self?.environmentChanged()
        }
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        store.shown(by: self)
        observe()
        reload()
    }

    /// The column's cap (Text and Width), read by the layout's section provider.
    private let capBox: ColumnCapBox

    @MainActor
    private final class ColumnCapBox {
        var cap: CGFloat?
        func columnWidth(in width: CGFloat) -> CGFloat {
            guard let cap else { return width }
            return min(width, cap + 40)
        }
    }

    var columnWidth: CGFloat { capBox.columnWidth(in: collectionView.bounds.width) }

    /// The tab's session was replaced: show the new store's turns.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        self.store.hidden(by: self)
        store.shown(by: self)
        self.store = store
        source = .chat(store)
        lookup.context = ChatRowContext(store: store, surface: surface, turns: source.turns)
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        lookup.rows = [:]
        lookup.revisions.removeAll()
        lookup.layouts.reset()
        lookup.shownNative = [:]
        lookup.shownPool = [:]
        measured = [:]
        measureQueue = []
        pendingNative = []
        shownTurns = [:]
        fadeIn = []
        heldOnce = []
        primed = false
        loaded = false
        observe()
        reload()
    }

    // MARK: Cells

    private func makeDataSource() -> UICollectionViewDiffableDataSource<String, String> {
        var native: [String: UICollectionView.CellRegistration<ChatNativeRowCell, String>] = [:]
        for key in ChatRow.nativeReuseKeys {
            native[key] = UICollectionView.CellRegistration<ChatNativeRowCell, String> { [weak self] cell, _, id in
                self?.configureNative(cell, id)
            }
        }
        let nativeFallback = UICollectionView.CellRegistration<ChatNativeRowCell, String> { [weak self] cell, _, id in
            self?.configureNative(cell, id)
        }
        var hosted: [String: UICollectionView.CellRegistration<EngineAHostedCell, String>] = [:]
        for key in ChatRow.hostedReuseKeys {
            hosted[key] = UICollectionView.CellRegistration<EngineAHostedCell, String> { [weak self] cell, _, id in
                self?.configureHosted(cell, id)
            }
        }
        let hostedFallback = UICollectionView.CellRegistration<EngineAHostedCell, String> { [weak self] cell, _, id in
            self?.configureHosted(cell, id)
        }
        let lookup = lookup
        return UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, id in
            let row = lookup.rows[id]
            if lookup.isNative(id) {
                let registration = row.flatMap { native[$0.nativeReuseKey] } ?? nativeFallback
                return view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
            }
            let registration = row.flatMap { hosted[$0.hostedReuseKey] } ?? hostedFallback
            return view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
    }

    private func configureNative(_ cell: ChatNativeRowCell, _ id: String) {
        lookup.configureNative(cell, id: id)
    }

    private func configureHosted(_ cell: EngineAHostedCell, _ id: String) {
        lookup.stale.remove(id)
        guard let row = lookup.rows[id] else { return }
        lookup.shownNative[id] = false
        lookup.shownPool[id] = "H:" + row.hostedReuseKey
        let revision = lookup.revisions[id] ?? 0
        let fold = lookup.fold(row)
        let marked = id == lookup.findMarked
        cell.setFindMarked(marked)
        cell.show(row: row, context: lookup.context, marked: marked) { [weak self] height in
            self?.hostedReported(id, revision: revision, fold: fold, height: height)
        }
    }

    private func redraw(_ cell: UICollectionViewCell, _ id: String) {
        if let native = cell as? ChatNativeRowCell {
            configureNative(native, id)
        } else if let hosted = cell as? EngineAHostedCell {
            configureHosted(hosted, id)
        }
    }

    func cell(for id: String) -> UICollectionViewCell? {
        dataSource.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) }
    }

    func row(_ id: String) -> ChatRow? { lookup.rows[id] }

    /// The rows whose cells are on screen, top first.
    var visibleRowIDs: [String] {
        collectionView.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }
    }

    // MARK: Delegate

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        let shownID = dataSource.itemIdentifier(for: indexPath)
        if let id = shownID, lookup.stale.contains(id) { redraw(cell, id) }
        if shownID == "session-start", store.hasEarlierHistory { store.loadEarlier() }
        guard !fadeIn.isEmpty, let id = shownID, fadeIn.remove(id) != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        cell.contentView.alpha = 0
        // motion: allow a 0.15 s fade of a newly arrived row; Reduce Motion skips it.
        UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { cell.contentView.alpha = 1 }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        cell.contentView.alpha = 1
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let ids = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        prepareNative(ids, urgent: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidScroll?(scrollView)
        readAheadIfNear()
        lookAhead()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { scrollDelegate?.scrollViewWillBeginDragging?(scrollView) }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        scrollDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
        if !decelerate { rested() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndDecelerating?(scrollView)
        rested()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndScrollingAnimation?(scrollView)
        rested()
    }

    private func rested() {
        spillIfResting()
        pumpMeasure()
    }

    // MARK: Paging and memory

    /// Older history is read well before the top shows (the shared paged-list measure).
    private func readAheadIfNear() {
        guard loaded, !surface.holdsTranscript, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        let screensAbove = collectionView.pagedScreensToEdge(.up)
        guard screensAbove.isFinite else { return }
        store.readAhead(screensAbove: Double(screensAbove))
    }

    /// The reader rests at the newest turn: turns past the window go to disk.
    func spillIfResting() {
        guard surface.following, !surface.holdsTranscript, !collectionView.isTracking,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    func relieveMemoryPressure() {
        sizer.reset()
        let reading = surface.following ? nil : geometry.firstRow(below: readerTop()).flatMap { lookup.rows[$0.id]?.turnID }
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
    }

    // MARK: Store changes

    private func observe() {
        let store = store
        let surface = surface
        let source = source
        withObservationTracking {
            _ = source.turns()
            _ = store.pendingPermission?.request.id
            _ = store.pendingQuestion?.id
            _ = surface.permissionBarHidden
            _ = store.diffs.version
            _ = surface.holdsTranscript
            _ = surface.heldRefresh
            _ = surface.disclosures.revision
            _ = surface.find?.currentBlock
            _ = store.hasEarlierHistory
            _ = DiffViewedStore.shared.isViewed(Self.viewedProbe)
        } onChange: { [weak self, weak store, weak surface] in
            Task { @MainActor [weak self, weak store, weak surface] in
                guard let self, let store, let surface, self.store === store else { return }
                self.observe()
                if surface.holdsTranscript, surface.heldRefresh == self.appliedHeldRefresh {
                    surface.noteHeldChange()
                    return
                }
                self.appliedHeldRefresh = surface.heldRefresh
                self.reload()
            }
        }
    }

    private static let viewedProbe = DiffFile(path: "", status: .modified, lines: [], hasFullContext: false)

    /// A disclosure changed since the last reload.
    var disclosuresPending: Bool { surface.disclosures.revision != shownDisclosures }

    func reloadIfDisclosuresChanged() {
        guard disclosuresPending else { return }
        reload()
    }

    /// The width rows lay out at (the column less its margins).
    private var rowWidth: CGFloat { max(columnWidth - 40, 100) }

    func reload() {
        guard lookup.layouts.environment != nil || collectionView.bounds.width > 0 else { return }
        if lookup.layouts.environment?.wrapCode != CmuxMobilePreferences.wrapCode() { environmentChanged(); return }
        let start = ContinuousClock.now
        defer { reloadTime += start.duration(to: .now) }
        reloads += 1
        // A long history opened at its newest turn: the turns past the window go to disk before any
        // row is built (the current engine builds them all, then spills).
        if !loaded, opensOnNewest() { spillIfResting() }
        noteDisclosureAndMarks()
        let turns = source.turns()
        let built = builder.build(turns: turns, pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: store.hasEarlierHistory)
        let runningTurn = source.runningTurn()
        let width = rowWidth
        var entries: [EngineAGeometry.Entry] = []
        entries.reserveCapacity(built.count)
        var order: [String] = []
        order.reserveCapacity(built.count)
        var changed: [String] = []
        var seen = Set<String>()
        var missingNative: [String] = []
        var heldMissing: [String] = []
        var structureChanged = false
        // Turns that arrived above the rows shown (a page read ahead): held once, until laid out.
        var holdable = Set<String>()
        if loaded, let top = appliedOrder.first, let topIndex = built.firstIndex(where: { $0.turnID == top }) {
            for turn in built[..<topIndex] where heldOnce.insert(turn.turnID).inserted { holdable.insert(turn.turnID) }
        }
        // The newest rows on the first reload: real heights now, about a screen and a half of them.
        var prime = Set<String>()
        if !primed, opensOnNewest() {
            primed = true
            var height: CGFloat = 0
            let want = max(collectionView.bounds.height, 600) * 1.5
            outer: for turn in built.reversed() {
                for row in turn.rows.reversed() {
                    prime.insert(row.id)
                    height += row.gap + row.estimatedHeight(width: width)
                    if height > want { break outer }
                }
            }
        }
        for turn in built {
            if let shown = shownTurns[turn.turnID], shown.generation == turn.generation, !shown.ids.contains(where: seen.contains),
               geometry.section(turn.turnID) != nil {
                seen.formUnion(shown.ids)
                entries.append(.init(id: turn.turnID, rows: nil))
                order.append(turn.turnID)
                continue
            }
            let previous = shownTurns[turn.turnID]
            var ids: [String] = []
            var rows: [ChatRow] = []
            var geometryRows: [EngineAGeometry.Row] = []
            ids.reserveCapacity(turn.rows.count)
            for (position, var row) in turn.rows.enumerated() {
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                if let previous, position < previous.rows.count, previous.ids[position] == row.id, previous.rows[position] == row,
                   lookup.rows[row.id] == row, !forced.contains(row.id), let kept = geometry.row(row.id) {
                    ids.append(row.id)
                    rows.append(row)
                    geometryRows.append(EngineAGeometry.Row(id: row.id, gap: row.gap, height: kept.height, exact: kept.exact))
                    continue
                }
                rowsWeighed += 1
                if lookup.rows[row.id] != row {
                    let isNew = lookup.rows[row.id] == nil
                    if !isNew { changed.append(row.id) }
                    lookup.revisions.bump(row.id)
                    lookup.rows[row.id] = row
                    if loaded, isNew, !store.isReplayed(Self.storeID(row)) { fadeIn.insert(row.id) }
                }
                if forced.remove(row.id) != nil, !changed.contains(row.id) { changed.append(row.id) }
                // The streaming answer's changed block, and the rows the reader sees first: now.
                let now = prime.contains(row.id) || (loaded && row.turnID == runningTurn && streamsInView(row.id))
                let weight = weigh(row, now: now, width: width)
                if !weight.exact, lookup.eligible(row), !lookup.layouts.has(row.id, revision: lookup.revisions[row.id] ?? 0,
                                                                                  expanded: lookup.expanded(row.id)) {
                    missingNative.append(row.id)
                }
                ids.append(row.id)
                rows.append(row)
                geometryRows.append(EngineAGeometry.Row(id: row.id, gap: row.gap, height: weight.height, exact: weight.exact))
            }
            if holdable.contains(turn.turnID) {
                let unlaid = ids.filter { id in
                    guard let row = lookup.rows[id], lookup.eligible(row) else { return false }
                    return !lookup.layouts.has(id, revision: lookup.revisions[id] ?? 0, expanded: lookup.expanded(id))
                }
                if !unlaid.isEmpty {
                    heldMissing += unlaid
                    continue
                }
            }
            shownTurns[turn.turnID] = ShownTurn(generation: turn.generation, ids: ids, rows: rows)
            entries.append(.init(id: turn.turnID, rows: geometryRows))
            order.append(turn.turnID)
            if appliedIDs[turn.turnID] != ids { structureChanged = true }
        }
        if order != appliedOrder { structureChanged = true }
        let gap = CGFloat(ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last))
        // Rows that left.
        if seen.count < lookup.rows.count {
            let live = seen
            lookup.rows = lookup.rows.filter { live.contains($0.key) }
            lookup.revisions.retain(live)
            lookup.layouts.retain(live)
            lookup.shownNative = lookup.shownNative.filter { live.contains($0.key) }
            lookup.shownPool = lookup.shownPool.filter { live.contains($0.key) }
            lookup.stale.formIntersection(live)
            measured = measured.filter { live.contains($0.key) }
            pendingNative.formIntersection(live)
            let turnIDs = Set(turns.map(\.id))
            shownTurns = shownTurns.filter { turnIDs.contains($0.key) }
            heldOnce.formIntersection(turnIDs)
        }
        lastChange = .reload
        mutateGeometry {
            geometry.trailingGap = gap
            geometry.set(entries)
        }
        applyCells(order: order, structureChanged: structureChanged, changed: changed)
        loaded = true
        if !heldMissing.isEmpty { prepareNative(heldMissing, urgent: true) }
        if !missingNative.isEmpty { prepareNative(missingNative.reversed(), urgent: false) }
        if !measureQueue.isEmpty { pumpMeasure() }
        spillIfResting()
        if store.hasEarlierHistory, !store.isLoadingEarlier {
            Task { @MainActor [weak self] in self?.readAheadIfNear() }
        }
    }

    /// Disclosures and Find's mark: which shown rows draw again.
    private func noteDisclosureAndMarks() {
        let disclosures = surface.disclosures.revision
        if disclosures != shownDisclosures {
            if shownDisclosures >= 0 {
                shownTurns = [:]
                for (id, native) in lookup.shownNative {
                    guard let row = lookup.rows[id] else { continue }
                    if lookup.eligible(row) != native { forced.insert(id) }
                }
            }
            shownDisclosures = disclosures
        }
        let marked = surface.find?.currentBlock.map(ChatTranscriptList.rowID(findBlock:))
        if marked != lookup.findMarked {
            for id in [lookup.findMarked, marked].compactMap(\.self) where lookup.rows[id] != nil { forced.insert(id) }
            lookup.findMarked = marked
        }
        for (id, native) in lookup.shownNative where native {
            guard let row = lookup.rows[id], case .editedFiles(let changes) = row.kind else { continue }
            if lookup.viewedShown[id] != ChatNativeRowActions.viewed(changes) { forced.insert(id) }
        }
    }

    /// Whether a streaming row is where the reader looks (following, or its cell is on screen).
    private func streamsInView(_ id: String) -> Bool {
        surface.following || cell(for: id) != nil
    }

    /// A row's height: its native layout's or its measured SwiftUI height when known (`now`: made or
    /// measured here), else an estimate.
    private func weigh(_ row: ChatRow, now: Bool, width: CGFloat) -> (height: CGFloat, exact: Bool) {
        let revision = lookup.revisions[row.id] ?? 0
        let open = lookup.expanded(row.id)
        if lookup.eligible(row) {
            if let height = lookup.layouts.height(row.id, revision: revision, expanded: open) { return (height, true) }
            if lookup.layouts.has(row.id, revision: revision, expanded: open) {
                // Laid out as SwiftUI (math): measured below.
            } else if now, let made = lookup.layouts.makeNow(row, revision: revision, expanded: open) {
                return (made.height, true)
            } else if !now {
                return (row.estimatedHeight(width: width), false)
            }
        }
        let fold = lookup.fold(row)
        if let known = measured[row.id]?.last(where: { $0.revision == revision && $0.fold == fold && $0.width == columnWidth }) {
            return (known.height, true)
        }
        if now { return (measureHosted(row, revision: revision, fold: fold), true) }
        if !measureQueue.contains(row.id) { measureQueue.append(row.id) }
        return (row.estimatedHeight(width: width), false)
    }

    private func measureHosted(_ row: ChatRow, revision: Int, fold: Int) -> CGFloat {
        let width = columnWidth
        let height = sizer.height(of: row, context: lookup.context, width: width)
        record(row.id, Measured(revision: revision, fold: fold, width: width, height: height))
        return height
    }

    private func record(_ id: String, _ value: Measured) {
        var states = measured[id] ?? []
        states.removeAll { $0.fold == value.fold }
        states.append(value)
        if states.count > 4 { states.removeFirst(states.count - 4) }
        measured[id] = states
    }

    /// Puts the rows in the data source: a new snapshot when the rows or turns changed, else the
    /// changed rows drawn again in place (a streamed token: no snapshot, no batch update).
    private func applyCells(order: [String], structureChanged: Bool, changed: [String]) {
        var reconfigure: [String] = []
        var reloadIDs: [String] = []
        for id in changed {
            if let was = lookup.shownPool[id], was != lookup.pool(for: id) { reloadIDs.append(id) } else { reconfigure.append(id) }
        }
        if !forced.isEmpty {
            for id in forced where lookup.rows[id] != nil && !changed.contains(id) { reconfigure.append(id) }
            forced = []
        }
        if structureChanged {
            var snapshot = NSDiffableDataSourceSnapshot<String, String>()
            snapshot.appendSections(order)
            var ids: [String: [String]] = [:]
            for turnID in order {
                let rowIDs = shownTurns[turnID]?.ids ?? []
                snapshot.appendItems(rowIDs, toSection: turnID)
                ids[turnID] = rowIDs
            }
            let before = Set(appliedIDs.values.joined())
            snapshot.reconfigureItems(reconfigure.filter { before.contains($0) && snapshot.indexOfItem($0) != nil })
            snapshot.reloadItems(reloadIDs.filter { before.contains($0) && snapshot.indexOfItem($0) != nil })
            appliedOrder = order
            appliedIDs = ids
            snapshotApplies += 1
            dataSource.apply(snapshot, animatingDifferences: false)
        } else if !reloadIDs.isEmpty {
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(reconfigure.filter { snapshot.indexOfItem($0) != nil })
            snapshot.reloadItems(reloadIDs.filter { snapshot.indexOfItem($0) != nil })
            snapshotApplies += 1
            dataSource.apply(snapshot, animatingDifferences: false)
        } else {
            for id in reconfigure {
                lookup.stale.insert(id)
                if let cell = cell(for: id) { redraw(cell, id) }
            }
        }
    }

    // MARK: Geometry changes

    /// Changes the geometry with the reader's row held in place: a following reader stays on the
    /// newest row (the controller pins the bottom), any other keeps the row they read at the same
    /// place on screen. The layout is invalidated once.
    func mutateGeometry(_ change: () -> Void) {
        let anchor = surface.following || !loaded || foldSprings > 0 ? nil
            : geometry.rows(from: readingLine, to: readingLine).first.map { (id: $0.id, top: $0.top) }
                ?? geometry.anchor(top: readerTop(), bottom: readerTop() + collectionView.bounds.height)
        let before = geometry.contentHeight
        change()
        geometry.resolve()
        layout.invalidateLayout()
        if let anchor, let top = geometry.top(of: anchor.id), abs(top - anchor.top) > 0.25 {
            anchorMoves += 1
            var offset = collectionView.contentOffset
            offset.y += top - anchor.top
            collectionView.contentOffset = offset
        }
        if abs(geometry.contentHeight - before) > 0.25 { contentChanged?() }
    }

    /// After each layout pass: the row on the reading line (a third down the rows shown) must not
    /// move on screen unless a finger, a coast or a scroll animation moves the transcript. A move
    /// is counted with the change that made it (the bench reads the counts).
    private func watchReader() {
        guard loaded, collectionView.bounds.height > 0 else { return }
        let change = lastChange
        lastChange = .none
        let offset = collectionView.contentOffset.y
        let moving = collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
            || foldSprings > 0 || surface.following || readerMovesExpected()
        guard let row = geometry.rows(from: readingLine, to: readingLine).first else { watched = nil; return }
        let y = row.top - offset
        if !moving, let watched, watched.id == row.id {
            let moved = abs(y - watched.y)
            if moved > 0.5 {
                readerMoves += 1
                readerMoveSumPt += moved
                if moved > readerMoveMaxPt {
                    readerMoveMaxPt = moved
                    readerMoveCause = (change == .none ? Change.offset : change).rawValue
                }
            }
        }
        watched = (row.id, y)
    }

    /// Content y of the line a still reader reads: a third down the rows shown under the header.
    private var readingLine: CGFloat {
        let top = readerTop()
        return top + (collectionView.bounds.height - (top - collectionView.contentOffset.y)) / 3
    }

    /// The controller scrolls the transcript on purpose (a jump, a find, the keyboard).
    var readerMovesExpected: () -> Bool = { false }

    /// Before each layout pass: rows in or near the viewport take their real heights now (a native
    /// row's layout made here, a SwiftUI row measured), so none is drawn at an estimate.
    private func settleViewport() {
        guard loaded, collectionView.bounds.height > 0 else { return }
        let screen = collectionView.bounds.height
        // A following reader sees the newest rows, wherever the offset is before the controller pins
        // the bottom (the first pass of an open runs at offset 0: the oldest rows, never shown).
        let viewTop = surface.following ? max(0, geometry.contentHeight - screen) : collectionView.contentOffset.y
        let top = viewTop - screen * 0.25
        let bottom = viewTop + screen * 1.25
        let pending = geometry.rows(from: top, to: bottom).filter { !$0.exact }
        guard !pending.isEmpty else { return }
        let width = rowWidth
        var heights: [(String, CGFloat)] = []
        for entry in pending {
            guard let row = lookup.rows[entry.id] else { continue }
            let weight = weigh(row, now: true, width: width)
            heights.append((entry.id, weight.height))
            settledNow += 1
        }
        lastChange = .settle
        mutateGeometry {
            for (id, height) in heights { geometry.setHeight(id, height, exact: true) }
        }
    }

    /// Every few hundred points of scroll: rows within four screens either way that still have
    /// estimates are laid out off the main thread (native) or queued to measure (SwiftUI).
    private var lookAheadY: CGFloat = .nan

    private func lookAhead() {
        let y = collectionView.contentOffset.y
        let screen = max(collectionView.bounds.height, 1)
        guard lookAheadY.isNaN || abs(y - lookAheadY) > screen * 0.5 else { return }
        lookAheadY = y
        let near = geometry.rows(from: y - screen * 4, to: y + screen * 5).filter { !$0.exact }.map(\.id)
        guard !near.isEmpty else { return }
        prepareNative(near, urgent: true)
    }

    /// Lays out the native rows among `ids` off the main thread, in chunks (nearest first), each
    /// landing in its own geometry change.
    private func prepareNative(_ ids: [String], urgent: Bool) {
        var jobs: [ChatNativeLayouts.Job] = []
        for id in ids where !pendingNative.contains(id) {
            guard let job = lookup.job(for: id) else { continue }
            jobs.append(job)
            pendingNative.insert(id)
        }
        guard !jobs.isEmpty else { return }
        let chunk = urgent ? 24 : 64
        var start = 0
        while start < jobs.count {
            let slice = Array(jobs[start..<min(start + chunk, jobs.count)])
            lookup.layouts.prepare(slice, urgent: urgent) { [weak self] landed in self?.nativeLanded(landed, asked: slice.map(\.id)) }
            start += chunk
        }
    }

    private func nativeLanded(_ ids: [String], asked: [String]) {
        pendingNative.subtract(asked)
        var heights: [(String, CGFloat)] = []
        for id in ids {
            guard let row = lookup.rows[id] else { continue }
            let revision = lookup.revisions[id] ?? 0
            let open = lookup.expanded(id)
            if let height = lookup.layouts.height(id, revision: revision, expanded: open) {
                heights.append((id, height))
            } else if lookup.layouts.has(id, revision: revision, expanded: open), !measureQueue.contains(id) {
                // No native layout (math): a SwiftUI row.
                measureQueue.append(id)
            }
            _ = row
        }
        // A held older turn now has its layouts: a reload puts it in.
        if ids.contains(where: { id in lookup.rows[id].map { !appliedOrder.contains($0.turnID) } ?? false }) {
            reload()
            return
        }
        guard !heights.isEmpty else { pumpMeasure(); return }
        lastChange = .native
        mutateGeometry {
            for (id, height) in heights { geometry.setHeight(id, height, exact: true) }
        }
        pumpMeasure()
    }

    /// Measures queued SwiftUI rows while the list rests, a few per main-queue turn.
    private func pumpMeasure() {
        guard !measureScheduled, !measureQueue.isEmpty else { return }
        measureScheduled = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.measureScheduled = false
                if self.collectionView.isTracking || self.collectionView.isDecelerating { return }
                let width = self.rowWidth
                var heights: [(String, CGFloat)] = []
                var spent = 0.0
                let begin = CACurrentMediaTime()
                while !self.measureQueue.isEmpty, spent < 0.004 {
                    let id = self.measureQueue.removeLast()
                    guard let row = self.lookup.rows[id], self.geometry.row(id)?.exact == false else { continue }
                    heights.append((id, self.weigh(row, now: true, width: width).height))
                    spent = CACurrentMediaTime() - begin
                }
                if !heights.isEmpty {
                    self.lastChange = .measure
                    self.mutateGeometry {
                        for (id, height) in heights { self.geometry.setHeight(id, height, exact: true) }
                    }
                }
                self.pumpMeasure()
            }
        }
    }

    /// An on-screen SwiftUI row laid itself out at a new height (its own state changed: an image
    /// loaded, a question's field opened).
    private func hostedReported(_ id: String, revision: Int, fold: Int, height: CGFloat) {
        let height = max(1, ceil(height))
        guard lookup.revisions[id] == revision, let row = lookup.rows[id], lookup.fold(row) == fold,
              let current = geometry.row(id), abs(current.height - height) > 0.5 else { return }
        if foldSprings > 0 {
            reportedDuringSpring[id] = (revision, fold, height)
            return
        }
        reported[id] = (revision, fold, height)
        guard !reportsScheduled else { return }
        reportsScheduled = true
        Task { @MainActor [weak self] in self?.applyReports() }
    }

    private func applyReports() {
        reportsScheduled = false
        let reports = reported
        reported = [:]
        var heights: [(String, CGFloat)] = []
        for (id, report) in reports {
            guard lookup.revisions[id] == report.revision, let row = lookup.rows[id], lookup.fold(row) == report.fold else { continue }
            record(id, Measured(revision: report.revision, fold: report.fold, width: columnWidth, height: report.height))
            heights.append((id, report.height))
        }
        guard !heights.isEmpty else { return }
        lastChange = .report
        mutateGeometry {
            for (id, height) in heights { geometry.setHeight(id, height, exact: true) }
        }
    }

    // MARK: Environment

    /// Width, text size or code wrapping changed: every row is weighed again.
    func environmentChanged() {
        let width = columnWidth - 40
        guard width > 0 else { return }
        let environment = ChatNativeEnvironment(width: width, category: collectionView.traitCollection.preferredContentSizeCategory,
                                                wrapCode: CmuxMobilePreferences.wrapCode())
        guard environment != lookup.layouts.environment else { return }
        let wereNative = lookup.shownNative.compactMap { id, native in native ? id : nil }
        lookup.layouts.environment = environment
        layout.cache?.removeAll()
        measured = [:]
        measureQueue = []
        pendingNative = []
        shownTurns = [:]
        primed = false
        forced.formUnion(wereNative)
        forced.formUnion(lookup.shownNative.compactMap { id, native in native != lookup.isNativeCandidate(id) ? id : nil })
        reload()
    }

    /// Text and Width's column cap (nil: the whole screen).
    func setColumnCap(_ cap: CGFloat?) {
        guard capBox.cap != cap else { return }
        capBox.cap = cap
        environmentChanged()
    }

    /// Find in Chat: the row's real height before a scroll to it.
    func layOutNow(_ id: String) {
        guard let row = lookup.rows[id], geometry.row(id)?.exact == false else { return }
        let height = weigh(row, now: true, width: rowWidth).height
        mutateGeometry { geometry.setHeight(id, height, exact: true) }
    }

    /// "Show all N lines" on a native code card.
    private func showAll(_ id: String) {
        surface.disclosures.set("code-\(id)", true)
        if let row = lookup.rows[id] { shownTurns[row.turnID] = nil }
        forced.insert(id)
        reload()
    }

    // MARK: Disclosures

    /// `TranscriptFoldHold.swap`: a tapped disclosure's row shows its SwiftUI view now, in the state
    /// it drew, with no animation.
    func showSettlingRows() {
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
            collectionView.layoutIfNeeded()
        }
    }

    /// `TranscriptFoldHold.resize`: the disclosure changed inside its SwiftUI animation. The rows take
    /// their new heights (measured now, for the state the row draws after the change) and move there
    /// on a UIKit spring of the same curve; the opening row clips its body to its growing edge.
    func resizeForFold() {
        foldSprings += 1
        let around = collectionView.bounds.insetBy(dx: 0, dy: -2 * collectionView.bounds.height)
        layout.springFrom = Dictionary(geometry.rows(from: around.minY, to: around.maxY).map { ($0.id, $0.top) },
                                       uniquingKeysWith: { first, _ in first })
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
        }
        // Rows on screen whose disclosures changed are measured at their new state now.
        var heights: [(String, CGFloat)] = []
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell), let id = dataSource.itemIdentifier(for: indexPath),
                  let row = lookup.rows[id], let current = geometry.row(id) else { continue }
            let weight = weigh(row, now: true, width: rowWidth)
            if abs(weight.height - current.height) > 0.25 { heights.append((id, weight.height)) }
        }
        let cells = collectionView.visibleCells.filter { !$0.clipsToBounds }
        for cell in cells { cell.clipsToBounds = true }
        mutateGeometry {
            for (id, height) in heights { geometry.setHeight(id, height, exact: true) }
        }
        let animations = { self.collectionView.performBatchUpdates(nil) }
        let completion: (Bool) -> Void = { [weak self] _ in
            for cell in cells { cell.clipsToBounds = false }
            guard let self else { return }
            self.foldSprings -= 1
            guard self.foldSprings == 0 else { return }
            self.layout.springFrom = [:]
            let late = self.reportedDuringSpring
            self.reportedDuringSpring = [:]
            for (id, report) in late { self.hostedReported(id, revision: report.revision, fold: report.fold, height: report.height) }
        }
        if UIAccessibility.isReduceMotionEnabled {
            UIView.performWithoutAnimation(animations)
            completion(true)
        } else {
            UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: animations, completion: completion)
        }
    }

    // MARK: Ids

    /// The id the store marks replayed for this row (`TurnRow.id`, or the turn's).
    private static func storeID(_ row: ChatRow) -> String {
        if case .block = row.kind, let hash = row.id.firstIndex(of: "#") { return String(row.id[..<hash]) }
        if row.id.hasPrefix("u-") || row.id.hasPrefix("cx-") { return row.turnID }
        return row.id
    }
}
#endif
