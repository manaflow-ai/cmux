#if os(iOS)
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileModel
import Observation
import SwiftUI
import UIKit

/// Engine B's transcript: the store's turns as rows (`ChatTranscriptBuilder`, as the current engine),
/// placed by hand in `BListView`, native rows laid out and drawn off the main thread (`BRowStore`), the
/// rest in SwiftUI (`BHostedNode`).
///
/// Rows inserted, grown or measured above a reader who scrolled up never move what they read: every
/// change to the geometry goes through `keepingAnchor`, which moves the offset by how far the first row
/// under the header moved.
@MainActor
final class BTranscriptList: NSObject, BListSource, UIScrollViewDelegate {
    let view = BListView()
    var index: BLayoutIndex { view.index }
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    private(set) var source: ChatTranscriptSource
    let rows: BRowStore
    var context: ChatRowContext { rows.context }
    private var builder: ChatTranscriptBuilder
    /// The controller's scroll handling (follow mode, the jump button, the keyboard).
    weak var scrollDelegate: (any UIScrollViewDelegate)?
    private var columnCap: CGFloat?

    private struct ShownTurn {
        var generation: Int
        var ids: [String]
        var rows: [ChatRow]
    }
    private var shownTurns: [String: ShownTurn] = [:]
    private var shownIDs: [String] = []
    /// Each row's height as the index has it (reused for rows a reload does not weigh again).
    private var heights: [String: CGFloat] = [:]
    /// Weigh every row again on the next reload (a new width, text size or look).
    private var reweighAll = false
    /// Rows that arrived live (after the replayed history): they fade in when first shown.
    private var fadeIn: Set<String> = []
    /// Older turns that came in above the rows shown are held out once, until their rows are drawn.
    private var heldOnce: Set<String> = []
    private var heldRows: Set<String> = []
    private var loaded = false
    private var primed = false
    private var findMarked: String?
    private var shownDisclosures = -1
    private var viewedShown: [String: Set<Int>] = [:]
    private var appliedHeldRefresh = 0
    /// Heights found while binding and drawing this layout pass, applied together after it.
    private var pendingHeights: [String: CGFloat] = [:]
    /// The last reload put rows in at the bottom (the follow animation takes the append curve).
    var appended = false
    /// Disclosure springs running (`resizeForFold`).
    private var foldSprings = 0
    private var foldHold: Int?
    private(set) var reloads = 0
    private(set) var reloadTime: Duration = .zero
    // Main-thread time (the bench's engine counters): reloads, SwiftUI rows measured, drawings landing.
    private(set) var reloadMs: Double = 0
    private(set) var slowReloads = 0
    private(set) var hostedMeasureMs: Double = 0
    private(set) var hostedMeasures = 0
    private(set) var landedMs: Double = 0

    init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
        let source = ChatTranscriptSource.chat(store)
        self.source = source
        rows = BRowStore(context: ChatRowContext(store: store, surface: surface, turns: source.turns))
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        builder.turnRows = source.turnRows
        super.init()
        view.source = self
        view.delegate = self
        view.backgroundColor = .clear
        rows.distance = { [weak self] id in self?.distance(id) ?? .greatestFiniteMagnitude }
        rows.landed = { [weak self] ids in self?.landed(ids) }
        view.registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self, UITraitPreferredContentSizeCategory.self]) {
            [weak self] (_: BListView, _: UITraitCollection) in
            self?.environmentChanged()
        }
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        if source.pagesHistory { store.shown(by: self) }
        observe()
    }

    /// The tab's session was replaced: show the new store's turns.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        self.store.hidden(by: self)
        store.shown(by: self)
        self.store = store
        source = .chat(store)
        rows.reset(context: ChatRowContext(store: store, surface: surface, turns: source.turns))
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        shownTurns = [:]
        shownIDs = []
        heights = [:]
        fadeIn = []
        heldOnce = []
        heldRows = []
        loaded = false
        primed = false
        index.reset(ids: [], gaps: [], heights: [])
        view.recycleAll()
        environmentChanged(force: true)
        observe()
        reload()
    }

    // MARK: Geometry

    var contentHeight: CGFloat { index.contentHeight }

    /// The column the rows take: the whole width, or Text and Width's cap.
    var columnWidth: CGFloat { min(columnCap ?? .greatestFiniteMagnitude, view.bounds.width) }

    /// How far the row is from what must show (0 inside `BListView.guardedRect`: on screen, drawn
    /// mid-animation or held), the same region spot draws fill, so eviction never drops a row it drew.
    private func distance(_ id: String) -> CGFloat {
        // A row not placed yet (an older page held out until it is laid out) comes after the screen's.
        guard let top = index.top(of: id), let height = index.height(of: id) else { return 100_000 }
        let visible = view.lastGuardedRect ?? view.guardedRect
        if top + height < visible.minY { return visible.minY - (top + height) }
        if top > visible.maxY { return top - visible.maxY }
        return 0
    }

    /// Runs `change` on the geometry, then moves the offset by how far the row being read moved.
    ///
    /// Also while following the newest row: a row above the screen that changes moves nothing on it
    /// (the offset moves with it), and only growth at the bottom is left for the follow animation.
    /// Rows that change place by design, never the row a reader is kept on: `session-start` heads the
    /// oldest turn loaded, so it moves to the top of each older page that goes in.
    static let movingRows: Set<String> = ["session-start"]

    func keepingAnchor(_ change: () -> Void) {
        let readTop = view.contentOffset.y + view.adjustedContentInset.top
        let anchors = !loaded || view.bounds.height == 0
            ? [] : index.anchors(below: readTop, through: view.contentOffset.y + view.bounds.height, skipping: Self.movingRows)
        change()
        view.syncContentSize()
        if let shift = index.shift(keeping: anchors), abs(shift) > 0.25 {
            UIView.performWithoutAnimation { view.contentOffset.y += shift }
        }
        view.setNeedsLayout()
    }

    private func setHeight(_ height: CGFloat, of id: String) -> Bool {
        guard let row = index.row(of: id) else { return false }
        heights[id] = height
        return index.setHeight(height, at: row) != 0
    }

    /// The controller laid out the list's frame: a new width lays the native rows out again, a new
    /// height sizes the pixel budget again.
    func boundsMayHaveChanged() {
        if abs(view.columnWidth - columnWidth) > 0.5 { environmentChanged() }
        sizeRasterBudget()
    }

    private var budgetedFor: CGSize = .zero

    /// Pixels for about five screens (on screen, the preload and the screen beyond it each way); rows
    /// past the drawn band (`prepareBand`: the preload and a screen) and a quarter screen of slack drop
    /// theirs first, so a row the band draws is never the row the budget drops. Sized from the list's
    /// real height: the first pass can come before the frame, and a budget for a 600 pt guess is
    /// smaller than the band it must hold (rows drawn, evicted and drawn again on every frame).
    private func sizeRasterBudget() {
        let width = columnWidth
        let screen = max(view.bounds.height, 600)
        let size = CGSize(width: width, height: screen)
        guard width > 40, size != budgetedFor else { return }
        budgetedFor = size
        let scale = rows.baseRequest?.scale ?? (view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : 3)
        rows.rasterBudget = max(48 << 20, Int(width * scale * screen * scale * 4 * 5))
        rows.keepDistance = BListView.preload + screen * 1.25
    }

    func setColumnCap(_ cap: CGFloat?) {
        guard columnCap != cap else { return }
        columnCap = cap
        environmentChanged()
    }

    /// The width, text size or look changed: rows are laid out and drawn again (those on screen now).
    private func environmentChanged(force: Bool = false) {
        let width = columnWidth
        guard width > 40 else { return }
        view.columnWidth = width
        let traits = view.traitCollection
        let environment = ChatNativeEnvironment(width: width - 40, category: traits.preferredContentSizeCategory,
                                                wrapCode: CmuxMobilePreferences.wrapCode())
        let scale = traits.displayScale > 0 ? traits.displayScale : 3
        let request = BRasterRequest(style: traits.userInterfaceStyle == .dark ? .dark : .light, category: traits.preferredContentSizeCategory,
                                     scale: scale, width: width, margin: BDrawnNode.margin)
        let newEnvironment = environment != rows.environment
        let newLook = request != rows.baseRequest
        guard force || newEnvironment || newLook else { return }
        rows.setEnvironment(environment)
        rows.setBaseRequest(request)
        budgetedFor = .zero
        sizeRasterBudget()
        reweighAll = true
        kinds = [:]
        if loaded {
            // What shows now is laid out and drawn again now, on every core; the rest as it comes near.
            let visible = view.visibleRect
            rows.drawNow(index.rows(from: visible.minY, to: visible.maxY).map { index.ids[$0] }, spot: false)
        }
        reload()
    }

    // MARK: BListSource

    /// Each row's node kind, for its revision, drawing and the disclosures (eligibility is not free).
    private var kinds: [String: (key: Int, kind: BNodeKind)] = [:]

    func nodeKind(for id: String) -> BNodeKind {
        let key = token(for: id)
        if let cached = kinds[id], cached.key == key { return cached.kind }
        guard let row = rows.rows[id] else { return .hosted("other") }
        var kind = BNodeKind.hosted(row.hostedReuseKey)
        if rows.isNative(id), let layout = rows.drawing(id)?.layout {
            switch layout.content {
            case .drawn: kind = .drawn
            case .code: kind = .code
            case .table: kind = .table
            }
        }
        // Keyed by the token after `isNative`, which may have laid the row out.
        kinds[id] = (token(for: id), kind)
        return kind
    }

    /// What a node of the row shows: its revision, its drawing, the disclosures, the find mark and the width.
    func token(for id: String) -> Int {
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(rows.revisions[id] ?? 0)
        hasher.combine(rows.commits[id] ?? 0)
        hasher.combine(shownDisclosures)
        hasher.combine(id == findMarked)
        hasher.combine(view.columnWidth)
        return hasher.finalize()
    }

    func makeNode(_ kind: BNodeKind) -> BRowNode {
        switch kind {
        case .drawn: BDrawnNode()
        case .code: BCodeNode()
        case .table: BTableNode()
        case .hosted(let key): BHostedNode(reuseKey: key)
        }
    }

    func bind(_ node: BRowNode, id: String) {
        node.rowID = id
        node.token = token(for: id)
        guard let row = rows.rows[id] else { return }
        let marked = id == findMarked
        switch node {
        case let drawn as BDrawnNode:
            guard let drawing = rows.drawing(id), let layout = drawing.layout else { break }
            drawn.apply(layout, actions: actions(for: row), raster: drawing.raster, request: rows.request(for: id))
            noteHeight(layout.height, of: id)
        case let code as BCodeNode:
            guard let layout = rows.drawing(id)?.layout, case .code(let card) = layout.content else { break }
            code.apply(card) { [weak self] in self?.showAll(id) }
            noteHeight(layout.height, of: id)
        case let table as BTableNode:
            guard let layout = rows.drawing(id)?.layout, case .table(let grid) = layout.content else { break }
            let context = context
            table.apply(grid) { url in context.open(url) }
            noteHeight(layout.height, of: id)
        case let hosted as BHostedNode:
            hosted.reported = { [weak self, weak hosted] height in
                guard let self, let hosted, hosted.rowID == id else { return }
                // The content's own height is the row's (no vertical margins): only a change measures again.
                guard abs(ceil(height) - (self.heights[id] ?? 0)) > 0.5 else { return }
                self.hostedChanged(hosted, id: id)
            }
            hosted.apply(row: row, context: context, marked: marked)
            let width = view.columnWidth
            if rows.hostedIsCurrent(id, width: width), let height = rows.hostedHeight(id) {
                noteHeight(height, of: id)
            } else {
                let height = measure(hosted, width: width)
                rows.setHostedHeight(height, for: id, width: width)
                noteHeight(height, of: id)
            }
        default:
            break
        }
        node.setFindMarked(marked)
        if fadeIn.remove(id) != nil, !UIAccessibility.isReduceMotionEnabled {
            node.alpha = 0
            // motion: a newly arrived row fades in over 0.15 s; Reduce Motion skips it.
            UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { node.alpha = 1 }
        }
        if id == "session-start", source.pagesHistory, store.hasEarlierHistory, !store.isLoadingEarlier {
            // The oldest row came into view: read the page before it (the anchor keeps the reader's rows).
            Task { @MainActor [weak self] in self?.store.loadEarlier() }
        }
    }

    private func measure(_ node: BHostedNode, width: CGFloat) -> CGFloat {
        let started = CACurrentMediaTime()
        defer {
            hostedMeasureMs += (CACurrentMediaTime() - started) * 1000
            hostedMeasures += 1
        }
        return node.measure(width: width)
    }

    private func noteHeight(_ height: CGFloat, of id: String) {
        if abs((heights[id] ?? -1) - height) > 0.25 { pendingHeights[id] = height }
    }

    /// Nodes on screen with nothing drawn: drawn now, on every core at once (the fallback that keeps a
    /// fling from ever showing a blank row; counted as spot draws).
    func ensureDrawn(_ nodes: [BRowNode]) {
        let ids = nodes.compactMap(\.rowID).filter { rows.eligible($0) }
        guard !ids.isEmpty else { return }
        rows.drawNow(ids, spot: true)
        for node in nodes {
            guard let id = node.rowID else { continue }
            bind(node, id: id)
        }
    }

    func bandChanged(_ range: Range<Int>) {
        prepareBand()
    }

    func flushPendingHeights() -> Bool {
        guard !pendingHeights.isEmpty else { return false }
        let pending = pendingHeights
        pendingHeights = [:]
        var moved = false
        keepingAnchor {
            for (id, height) in pending where setHeight(height, of: id) { moved = true }
        }
        return moved
    }

    /// Ahead of the reader, nearest first: rows on screen and in the preload are laid out and drawn
    /// first of all, the screen beyond them drawn next, and rows within three screens laid out only
    /// (their pixels would not fit the budget; a layout is a few hundred bytes).
    private func prepareBand() {
        guard view.bounds.height > 0, rows.environment != nil else { return }
        let visible = view.visibleRect
        let screen = visible.height
        let near = index.rows(from: visible.minY - BListView.preload, to: visible.maxY + BListView.preload)
        let drawn = index.rows(from: visible.minY - BListView.preload - screen, to: visible.maxY + BListView.preload + screen)
        let far = index.rows(from: visible.minY - screen * 3, to: visible.maxY + screen * 3)
        rows.prepare(near.lazy.map { self.index.ids[$0] }, urgent: true)
        rows.prepare(drawn.lazy.filter { !near.contains($0) }.map { self.index.ids[$0] }, urgent: false)
        rows.prepare(far.lazy.filter { !drawn.contains($0) }.map { self.index.ids[$0] }, urgent: false, draws: false)
    }

    /// Drawings landed off the main thread: their rows take the new heights and pixels in this pass.
    private func landed(_ ids: [String]) {
        let started = CACurrentMediaTime()
        defer { landedMs += (CACurrentMediaTime() - started) * 1000 }
        keepingAnchor {
            for id in ids {
                guard let layout = rows.drawing(id)?.layout else { continue }
                _ = setHeight(layout.height, of: id)
            }
        }
        // An older page held out goes in once all its native rows are laid out.
        if ids.contains(where: heldRows.contains), heldRows.allSatisfy({ !rows.eligible($0) || rows.isCurrent($0) }) {
            reload()
        }
    }

    /// A SwiftUI row's content changed its height by itself (a card opening, a line that wraps).
    private func hostedChanged(_ node: BHostedNode, id: String) {
        let width = view.columnWidth
        let height = measure(node, width: width)
        rows.setHostedHeight(height, for: id, width: width)
        guard abs((heights[id] ?? 0) - height) > 0.5 else { return }
        if foldSprings > 0, !UIAccessibility.isReduceMotionEnabled {
            keepingAnchor { _ = setHeight(height, of: id) }
            node.clipsToBounds = true
            UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.view.layoutNodes()
            }
        } else {
            keepingAnchor { _ = setHeight(height, of: id) }
        }
    }

    private func actions(for row: ChatRow) -> ChatNativeActions {
        let context = context
        var actions = ChatNativeActions()
        actions.openLink = { url in context.open(url) }
        if case .block(let messageID, _) = row.kind { actions.message = { context.messageText(messageID) } }
        let id = row.id
        actions.showAll = { [weak self] in self?.showAll(id) }
        ChatNativeRowActions.configure(&actions, row: row, context: context)
        if case .editedFiles(let changes) = row.kind { viewedShown[row.id] = actions.viewed }
        return actions
    }

    /// "Show all N lines" on a native code card.
    private func showAll(_ id: String) {
        surface.disclosures.set("code-\(id)", true)
        reload()
    }

    /// Find in Chat: the row's real height before a scroll to it.
    func layOutNow(_ id: String) {
        guard rows.eligible(id) else { return }
        rows.makeNow(id, draws: false)
        if let layout = rows.drawing(id)?.layout {
            keepingAnchor { _ = setHeight(layout.height, of: id) }
        }
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidScroll?(scrollView)
        readAheadIfNear()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { scrollDelegate?.scrollViewWillBeginDragging?(scrollView) }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        scrollDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
        if !decelerate { spillIfResting() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndDecelerating?(scrollView)
        spillIfResting()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndScrollingAnimation?(scrollView)
    }

    /// Older history is read well before the top shows (`AgentChatStore.readAheadScreens`).
    private func readAheadIfNear() {
        guard source.pagesHistory, loaded, !surface.holdsTranscript, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        let screensAbove = view.pagedScreensToEdge(.up)
        guard screensAbove.isFinite else { return }
        store.readAhead(screensAbove: Double(screensAbove))
    }

    /// The reader rests at the newest turn: turns past the window go to disk.
    func spillIfResting() {
        guard source.pagesHistory, surface.following, !surface.holdsTranscript, !view.isTracking,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        _ = store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    /// A memory warning: turns above the one being read go to disk, and pixels off screen go.
    func relieveMemoryPressure() {
        rows.relieveMemoryPressure()
        guard source.pagesHistory else { return }
        let reading = surface.following ? nil
            : index.anchor(below: view.contentOffset.y + view.adjustedContentInset.top).flatMap { rows.rows[$0.id]?.turnID }
        _ = store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
    }

    // MARK: Store changes

    private func observe() {
        let store = store
        let surface = surface
        let source = source
        withObservationTracking {
            _ = source.turns()
            _ = source.frame()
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

    var disclosuresPending: Bool { surface.disclosures.revision != shownDisclosures }

    func reloadIfDisclosuresChanged() {
        guard disclosuresPending else { return }
        reload()
    }

    func reload() {
        guard rows.environment != nil, view.bounds.width > 0 else { return }
        let start = ContinuousClock.now
        let started = CACurrentMediaTime()
        defer {
            reloads += 1
            reloadTime += start.duration(to: .now)
            let ms = (CACurrentMediaTime() - started) * 1000
            reloadMs += ms
            if ms > 16 { slowReloads += 1 }
        }
        var forced = Set<String>()
        let disclosures = surface.disclosures.revision
        if disclosures != shownDisclosures {
            // Native rows whose cell type or drawn disclosures changed are drawn again.
            if shownDisclosures >= 0 { shownTurns = [:] }
            shownDisclosures = disclosures
        }
        let marked = surface.find?.currentBlock.map(ChatTranscriptList.rowID(findBlock:))
        if marked != findMarked {
            for id in [findMarked, marked].compactMap(\.self) { forced.insert(id) }
            findMarked = marked
        }
        var viewedChanged: [String] = []
        for (id, shown) in viewedShown {
            guard let row = rows.rows[id], case .editedFiles(let changes) = row.kind else { continue }
            if ChatNativeRowActions.viewed(changes) != shown { viewedChanged.append(id) }
        }
        let turns = source.turns()
        let built = builder.build(turns: turns, pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: source.pagesHistory && store.hasEarlierHistory)
        let width = max(columnWidth - 40, 100)
        let runningTurn = source.runningTurn()
        var ids: [String] = []
        var gaps: [CGFloat] = []
        var rowHeights: [CGFloat] = []
        ids.reserveCapacity(shownIDs.count + 4)
        var seen = Set<String>()
        var changed: [String] = []
        // Older turns that arrived above the rows shown go in once their native rows are drawn.
        var holdable = Set<String>()
        if loaded, let top = shownIDs.first.flatMap({ rows.rows[$0]?.turnID }), let topIndex = built.firstIndex(where: { $0.turnID == top }) {
            for turn in built[..<topIndex] where heldOnce.insert(turn.turnID).inserted { holdable.insert(turn.turnID) }
        }
        var held: [String] = []
        var heldMissing: [String] = []
        var carriedStart: (String, ChatRow)?
        // The newest rows on the first reload: laid out and drawn now on every core.
        if !primed {
            primed = true
            var prime: [String] = []
            var filled: CGFloat = 0
            let screen = max(view.bounds.height, 600) * 1.5
            outer: for turn in built.reversed() {
                for row in turn.rows.reversed() {
                    rows.rows[row.id] = row
                    if rows.revisions[row.id] == nil { rows.revisions.bump(row.id) }
                    if rows.eligible(row) { prime.append(row.id) }
                    filled += row.estimatedHeight(width: width) + row.gap
                    if filled > screen || prime.count >= 40 { break outer }
                }
            }
            rows.drawNow(prime, spot: false)
        }
        for turn in built {
            var turnIDs: [String] = []
            var turnRows: [ChatRow] = []
            let previous = shownTurns[turn.turnID]
            let unchangedTurn = !reweighAll && previous?.generation == turn.generation
            for (position, var row) in turn.rows.enumerated() {
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                turnIDs.append(row.id)
                turnRows.append(row)
                let same = unchangedTurn && previous.map { position < $0.rows.count && $0.ids[position] == row.id } == true
                if !same || rows.rows[row.id] != row {
                    if rows.rows[row.id] != row {
                        let isNew = rows.rows[row.id] == nil
                        rows.revisions.bump(row.id)
                        rows.rows[row.id] = row
                        if !isNew { changed.append(row.id) }
                        if loaded, isNew, !store.isReplayed(Self.storeID(row)) { fadeIn.insert(row.id) }
                        if loaded, isNew, row.turnID == runningTurn, rows.eligible(row), surface.following {
                            // A new block of the streaming answer: drawn now, so it goes in at its height.
                            rows.makeNow(row.id)
                        }
                    }
                    heights[row.id] = rows.height(of: row, width: width)
                } else if heights[row.id] == nil || forced.contains(row.id) {
                    heights[row.id] = rows.height(of: row, width: width)
                }
            }
            if holdable.contains(turn.turnID) {
                let unlaid = turnIDs.filter { rows.eligible($0) && !rows.isCurrent($0) }
                if !unlaid.isEmpty {
                    held += turnIDs
                    heldMissing += unlaid
                    // `session-start` is the first turn's row: the page held out took it from the turn below.
                    // It stays where it showed until the page goes in, so nothing above the reader shrinks
                    // (a shorter content clamps an offset at the top: 28 pt of drift in a still frame).
                    if let start = turnRows.firstIndex(where: { $0.id == "session-start" }), shownIDs.contains("session-start") {
                        carriedStart = (turnIDs[start], turnRows[start])
                    }
                    continue
                }
            }
            shownTurns[turn.turnID] = ShownTurn(generation: turn.generation, ids: turnIDs, rows: turnRows)
            if let carried = carriedStart {
                carriedStart = nil
                ids.append(carried.0)
                gaps.append(carried.1.gap)
                rowHeights.append(heights[carried.0] ?? carried.1.estimatedHeight(width: width))
            }
            for (id, row) in zip(turnIDs, turnRows) {
                ids.append(id)
                gaps.append(row.gap)
                rowHeights.append(heights[id] ?? row.estimatedHeight(width: width))
            }
        }
        reweighAll = false
        heldRows = Set(held)
        index.trailingGap = ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last)
        let live = Set(ids).union(held)
        if live.count < rows.rows.count {
            rows.retain(live)
            heights = heights.filter { live.contains($0.key) }
            viewedShown = viewedShown.filter { live.contains($0.key) }
            fadeIn.formIntersection(live)
            let turnIDs = Set(turns.map(\.id))
            shownTurns = shownTurns.filter { turnIDs.contains($0.key) }
            heldOnce.formIntersection(turnIDs)
        }
        if let last = ids.last, last != shownIDs.last, !shownIDs.contains(last) { appended = loaded }
        keepingAnchor {
            index.reset(ids: ids, gaps: gaps, heights: rowHeights)
        }
        shownIDs = ids
        // Rows changed near the screen are drawn again off the main thread; until then they show their last drawing.
        let near = view.bounds.height * 3
        rows.prepare(changed.filter { distance($0) < near }, urgent: true)
        rows.prepare(viewedChanged, urgent: true)
        if !heldMissing.isEmpty { rows.prepare(heldMissing, urgent: true, draws: false) }
        for id in forced { view.node(for: id)?.token = nil }
        loaded = true
        prepareBand()
        view.setNeedsLayout()
        spillIfResting()
        if source.pagesHistory, store.hasEarlierHistory, !store.isLoadingEarlier {
            Task { @MainActor [weak self] in self?.readAheadIfNear() }
        }
    }

    /// The id the store marks replayed for this row (`TurnRow.id`, or the turn's).
    private static func storeID(_ row: ChatRow) -> String {
        if case .block = row.kind, let hash = row.id.firstIndex(of: "#") { return String(row.id[..<hash]) }
        if row.id.hasPrefix("u-") || row.id.hasPrefix("cx-") { return row.turnID }
        return row.id
    }

    // MARK: Disclosures

    /// `TranscriptFoldHold.swap`: a tapped disclosure's row shows its SwiftUI view now, in the state it drew.
    func showSettlingRows() {
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
            view.layoutIfNeeded()
        }
    }

    /// `TranscriptFoldHold.resize`: right after the disclosure changed inside its SwiftUI animation, the
    /// rows move to their new heights on a UIKit spring of the same curve. The opening row grows from its
    /// top edge (clipped), and the rows below move with its edge.
    func resizeForFold() {
        foldSprings += 1
        let around = view.visibleRect.insetBy(dx: 0, dy: -view.bounds.height)
        // Where the rows around the screen are before the spring: rows that come into view start there.
        var tops: [String: CGFloat] = [:]
        for row in index.rows(from: around.minY, to: around.maxY) { tops[index.ids[row]] = index.top(at: row) }
        // The change, drawn and measured with no animation, and the rows' frames left where they are.
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
            for (id, node) in view.nodes where node.token != token(for: id) && nodeKind(for: id) == node.kind {
                bind(node, id: id)
            }
        }
        let resized = Set(pendingHeights.keys)
        _ = flushPendingHeights()
        view.spawnTops = tops
        if let foldHold { view.release(foldHold) }
        foldHold = view.hold(around.union(view.visibleRect.insetBy(dx: 0, dy: -view.bounds.height)))
        let clipped = view.nodes.filter { resized.contains($0.key) && !$0.value.clipsToBounds }.map(\.value)
        for node in clipped { node.clipsToBounds = true }
        UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.view.layoutNodes()
        } completion: { [weak self] _ in
            for node in clipped { node.clipsToBounds = false }
            guard let self else { return }
            self.foldSprings -= 1
            if self.foldSprings == 0 {
                self.view.spawnTops = [:]
                if let hold = self.foldHold { self.view.release(hold) }
                self.foldHold = nil
            }
        }
    }

    // MARK: Inspection

    /// The rows on screen, top first.
    var visibleRowIDs: [String] {
        let visible = view.visibleRect
        return index.rows(from: visible.minY, to: visible.maxY).map { index.ids[$0] }
    }
}
#endif
