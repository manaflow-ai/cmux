#if os(iOS)
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxMobileSupport
import Observation
import SwiftUI
import UIKit

/// A row's content in a `TGListView`: the row's cell (the transcript's native or SwiftUI cell,
/// as the collection view engine draws it) under the gap that separates it from the row above.
@MainActor
final class TGRowContent: UIView {
    enum Cell {
        case native(ChatNativeRowCell)
        case hosted(ChatRowCell)
        var view: UIView {
            switch self {
            case .native(let cell): cell
            case .hosted(let cell): cell
            }
        }
    }

    private(set) var cell: Cell
    private(set) var poolKey: String
    var gap: CGFloat = 0
    var columnWidth: CGFloat = 0
    /// The row and revision the cell draws.
    var drawn: (id: String, revision: Int, width: CGFloat)?

    init(cell: Cell, poolKey: String) {
        self.cell = cell
        self.poolKey = poolKey
        super.init(frame: .zero)
        addSubview(cell.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Trades cells with `other` (a row that changed between native and SwiftUI keeps its wrapper).
    func swapCells(with other: TGRowContent) {
        let mine = cell, key = poolKey
        cell = other.cell
        poolKey = other.poolKey
        other.cell = mine
        other.poolKey = key
        addSubview(cell.view)
        other.addSubview(other.cell.view)
        let drew = drawn
        drawn = other.drawn
        other.drawn = drew
        setNeedsLayout()
        other.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = columnWidth > 0 ? min(columnWidth, bounds.width) : bounds.width
        let frame = CGRect(x: (bounds.width - width) / 2, y: gap, width: width, height: max(1, bounds.height - gap))
        if cell.view.frame != frame { cell.view.frame = frame }
    }
}

/// The agent chat's rows in a `TGListView`: the part Telegram's `ChatHistoryListNode` plays for
/// its `ListView`. It builds the rows from the store's turns, turns each store change into one
/// list change with the right anchor and animation, reads older history as the reader nears the
/// oldest row shown, and keeps memory bounded (the store's window, and views only near the
/// viewport).
@MainActor
final class TGChatHistory {
    final class RowItem: TGListItem {
        let id: String
        var revision = 0
        var row: ChatRow
        var fold = 0
        /// A SwiftUI row's height, measured for a revision at a width.
        var hosted: (revision: Int, width: CGFloat, height: CGFloat)?
        /// The content measured for the row before the list asked for it.
        var prepared: TGRowContent?
        weak var live: TGRowContent?
        weak var history: TGChatHistory?
        private var lastHeight: CGFloat = 44

        init(row: ChatRow, history: TGChatHistory) {
            id = row.id
            self.row = row
            self.history = history
        }

        func height(width: CGFloat) -> CGFloat {
            if let history { lastHeight = history.height(of: self, width: width) }
            return lastHeight
        }
        func makeContent(size: CGSize) -> UIView { history?.makeContent(for: self, size: size) ?? UIView() }
        func update(_ content: UIView, size: CGSize) { history?.update(content, for: self, size: size) }
        func recycle(_ content: UIView) { history?.recycle(content, of: self) }
    }

    let list = TGListView()
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    private(set) var source: ChatTranscriptSource
    private let lookup: ChatRowLookup
    var context: ChatRowContext { lookup.context }
    private var builder: ChatTranscriptBuilder
    private var items: [String: RowItem] = [:]
    /// Row ids, oldest first.
    private var order: [String] = []
    /// The list's rows, newest first.
    private var listItems: [RowItem] = []
    private var version = 0
    private var shownTurns: [String: (generation: Int, ids: [String])] = [:]
    private var shownDisclosures = -1
    private var appliedHeldRefresh = 0
    private var loaded = false
    private var pools: [String: [TGRowContent]] = [:]
    private let sizingHost = UIView()
    private var fadeIn: Set<String> = []
    private var heightsPending = false
    /// Rows measured in a cell the list has not taken yet.
    private var preparedItems: [RowItem] = []
    /// A disclosure's spring runs: rows report no heights of their own until it lands.
    private var foldSprings = 0
    var columnCap: CGFloat? {
        didSet { if columnCap != oldValue { environmentChanged() } }
    }
    /// Space between the newest row and the composer's side inset.
    private(set) var trailingGap: CGFloat = 24
    /// The rows changed (the controller settles the follow and the jump button).
    var onChange: (() -> Void)?
    /// The list's insets now (the controller's): a change of rows and of the gap under the newest
    /// one reach the list as one change.
    var insets: (() -> (near: CGFloat, far: CGFloat)?)?
    private var observation = 0
    private var readsPausedUntil: CFTimeInterval = 0

    // MARK: Counters (the perf dashboard and the bench)

    private(set) var reloads = 0
    private(set) var hostedMeasures = 0
    private(set) var maxReloadSeconds: Double = 0
    var rowCount: Int { order.count }
    var layoutsOnMain: Int { lookup.layouts.madeNow }
    var layoutsOffMain: Int { lookup.layouts.madeOffMain }

    init(store: AgentChatStore, surface: AgentChatSurface) {
        self.store = store
        self.surface = surface
        let source = ChatTranscriptSource.chat(store)
        self.source = source
        lookup = ChatRowLookup(context: ChatRowContext(store: store, surface: surface, turns: source.turns))
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        builder.turnRows = source.turnRows
        sizingHost.alpha = 0
        sizingHost.isUserInteractionEnabled = false
        sizingHost.isAccessibilityElement = false
        sizingHost.accessibilityElementsHidden = true
        list.insertSubview(sizingHost, at: 0)
        lookup.showAll = { [weak self] id in self?.showAll(id) }
        list.onWidthChange = { [weak self] in self?.environmentChanged(reloads: false) }
        list.onLoadedRange = { [weak self] range in self?.loadedRangeChanged(range) }
        list.onApplied = { [weak self] in self?.releasePrepared() }
        list.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: TGListView, _: UITraitCollection) in
            self?.environmentChanged()
        }
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        if source.pagesHistory { store.shown(by: self) }
        observe()
        reload()
    }

    /// The tab's session was replaced: show the new store's turns.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        self.store.hidden(by: self)
        store.shown(by: self)
        self.store = store
        source = .chat(store)
        let foldHold = lookup.context.foldHold
        lookup.context = ChatRowContext(store: store, surface: surface, turns: source.turns)
        lookup.context.foldHold = foldHold
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        lookup.rows = [:]
        lookup.revisions.removeAll()
        lookup.layouts.reset()
        lookup.shownNative = [:]
        lookup.shownPool = [:]
        lookup.viewedShown = [:]
        releasePrepared()
        items = [:]
        order = []
        listItems = []
        shownTurns = [:]
        fadeIn = []
        loaded = false
        version += 1
        list.apply(items: [], version: version, anchor: .newest, animation: nil)
        observe()
        reload()
    }

    // MARK: Environment

    private var columnWidth: CGFloat {
        guard let columnCap else { return list.bounds.width }
        return min(list.bounds.width, columnCap + 40)
    }

    /// The width, text size or code wrapping changed: native rows are laid out for it.
    private func environmentChanged(reloads: Bool = true) {
        let width = columnWidth - 40
        guard width > 0 else { return }
        let environment = ChatNativeEnvironment(width: width, category: list.traitCollection.preferredContentSizeCategory,
                                                wrapCode: CmuxMobilePreferences.wrapCode())
        guard environment != lookup.layouts.environment else { return }
        lookup.layouts.environment = environment
        for item in items.values {
            item.hosted = nil
            item.revision &+= 1
        }
        if reloads { reload(relayout: true) }
    }

    // MARK: Heights and content

    private func isNative(_ item: RowItem) -> ChatNativeLayout? {
        guard lookup.layouts.environment != nil, lookup.eligible(item.row) else { return nil }
        return lookup.layouts.makeNow(item.row, revision: lookup.revisions[item.id] ?? 0, expanded: lookup.expanded(item.id))
    }

    fileprivate func height(of item: RowItem, width: CGFloat) -> CGFloat {
        let gap = CGFloat(item.row.gap)
        if lookup.layouts.environment == nil { environmentChanged(reloads: false) }
        if let native = isNative(item) { return gap + native.height }
        let column = columnWidth
        if let hosted = item.hosted, hosted.revision == item.revision, abs(hosted.width - column) < 0.5 { return gap + hosted.height }
        // A SwiftUI row: measured in its own cell, which the list then shows.
        let content: TGRowContent
        if let live = item.live, case .hosted = live.cell {
            content = live
        } else if let prepared = item.prepared, case .hosted = prepared.cell {
            content = prepared
        } else {
            content = dequeue(native: false, row: item.row)
            item.prepared = content
            preparedItems.append(item)
            sizingHost.addSubview(content)
        }
        guard case .hosted(let cell) = content.cell else { return gap + 44 }
        configureHosted(content, cell: cell, item: item, width: column)
        hostedMeasures += 1
        UIView.performWithoutAnimation {
            if abs(cell.bounds.width - column) > 0.5 { cell.bounds.size = CGSize(width: column, height: max(cell.bounds.height, 44)) }
            cell.contentView.setNeedsLayout()
            cell.contentView.layoutIfNeeded()
        }
        let fitted = cell.contentView.systemLayoutSizeFitting(
            CGSize(width: column, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let height = max(1, ceil(fitted.height))
        item.hosted = (item.revision, column, height)
        return gap + height
    }

    private func dequeue(native: Bool, row: ChatRow) -> TGRowContent {
        let key = native ? "N:" + row.nativeReuseKey : "H:" + row.hostedReuseKey
        if let reused = pools[key]?.popLast() { return reused }
        return TGRowContent(cell: native ? .native(ChatNativeRowCell(frame: .zero)) : .hosted(ChatRowCell(frame: .zero)), poolKey: key)
    }

    fileprivate func makeContent(for item: RowItem, size: CGSize) -> UIView {
        let native = isNative(item) != nil
        var content = item.prepared ?? dequeue(native: native, row: item.row)
        item.prepared = nil
        if !fits(content, item) {
            pool(content)
            content = dequeue(native: native, row: item.row)
        }
        content.removeFromSuperview()
        item.live = content
        draw(content, item: item, size: size)
        if fadeIn.remove(item.id) != nil, !UIAccessibility.isReduceMotionEnabled {
            content.alpha = 0
            // motion: allow a 0.15 s fade of a newly arrived row; Reduce Motion skips it.
            UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { content.alpha = 1 }
        } else {
            content.alpha = 1
        }
        return content
    }

    fileprivate func update(_ content: UIView, for item: RowItem, size: CGSize) {
        guard let content = content as? TGRowContent else { return }
        draw(content, item: item, size: size)
    }

    /// Whether the content's cell type is the one the row draws in now.
    private func fits(_ content: TGRowContent, _ item: RowItem) -> Bool {
        let native = isNative(item) != nil
        if case .native = content.cell { return native }
        return !native
    }

    private func draw(_ content: TGRowContent, item: RowItem, size: CGSize) {
        let column = columnWidth
        if !fits(content, item) {
            // The row changed between native and SwiftUI (a tool row opened): its wrapper takes
            // the other kind of cell, the one its height was just measured in when there is one.
            let other: TGRowContent
            if let prepared = item.prepared, fits(prepared, item) {
                other = prepared
            } else {
                other = dequeue(native: isNative(item) != nil, row: item.row)
            }
            if let stale = item.prepared, stale !== other { pool(stale) }
            item.prepared = nil
            content.swapCells(with: other)
            pool(other)
        }
        content.gap = CGFloat(item.row.gap)
        content.columnWidth = column
        UIView.performWithoutAnimation {
            content.bounds.size = size
            content.setNeedsLayout()
            content.layoutIfNeeded()
        }
        switch content.cell {
        case .native(let cell):
            if content.drawn.map({ $0.id != item.id || $0.revision != item.revision || abs($0.width - column) > 0.5 }) ?? true {
                lookup.configureNative(cell, id: item.id)
                content.drawn = (item.id, item.revision, column)
            }
        case .hosted(let cell):
            configureHosted(content, cell: cell, item: item, width: column)
        }
    }

    private func configureHosted(_ content: TGRowContent, cell: ChatRowCell, item: RowItem, width: CGFloat) {
        if let drawn = content.drawn, drawn.id == item.id, drawn.revision == item.revision, abs(drawn.width - width) < 0.5 { return }
        content.drawn = (item.id, item.revision, width)
        let row = item.row
        let context = lookup.context
        let keepsState = row.keepsViewState
        let marked = item.id == lookup.findMarked
        let id = item.id
        cell.contentConfiguration = UIHostingConfiguration {
            ChatRowTop {
                ChatRowView(row: row, context: context)
                    // VoiceOver hears which row holds Find in Chat's current match.
                    .accessibilityAddTraits(marked ? .isSelected : [])
                    .id(keepsState ? row.id : "reused")
                    // The row's own height as SwiftUI draws it: a change the list did not make (an
                    // image that loaded, a diff that landed, a card's own state) resizes the row.
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self] height in
                        self?.hostedHeightChanged(id, height)
                    }
            }
        }
        .margins(.horizontal, 20)
        .margins(.vertical, 0)
        cell.setFindMarked(marked)
    }

    /// A SwiftUI row drew at a height the list did not give it.
    private func hostedHeightChanged(_ id: String, _ height: CGFloat) {
        guard foldSprings == 0, let item = items[id], let hosted = item.hosted, hosted.revision == item.revision else { return }
        let height = max(1, ceil(height))
        guard abs(hosted.height - height) > 1 else { return }
        item.hosted = (hosted.revision, hosted.width, height)
        guard !heightsPending else { return }
        heightsPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.heightsPending = false
            self.applyToList(anchor: .automatic, animation: nil)
        }
    }

    fileprivate func recycle(_ content: UIView, of item: RowItem) {
        guard let content = content as? TGRowContent else { return }
        if item.live === content { item.live = nil }
        pool(content)
    }

    private func pool(_ content: TGRowContent) {
        content.removeFromSuperview()
        content.alpha = 1
        if case .native(let cell) = content.cell { cell.prepareForReuse() }
        guard pools[content.poolKey, default: []].count < 6 else { return }
        pools[content.poolKey, default: []].append(content)
    }

    /// "Show all N lines" on a native code card.
    private func showAll(_ id: String) {
        surface.disclosures.set("code-\(id)", true)
    }

    // MARK: Store changes

    private func observe() {
        let store = store
        let surface = surface
        let source = source
        observation += 1
        let observation = observation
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
            _ = store.startLabels
            _ = store.ratingPromptStore.activePrompt
            _ = DiffViewedStore.shared.isViewed(Self.viewedProbe)
        } onChange: { [weak self, weak store, weak surface] in
            Task { @MainActor [weak self, weak store, weak surface] in
                guard let self, let store, let surface, self.store === store, self.observation == observation else { return }
                self.observe()
                // Held (the page is a card on the tab grid): one reload on release or refresh.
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

    /// Builds the rows from the store and gives the list one change.
    func reload(relayout: Bool = false, fold: TGListAnimation? = nil) {
        let start = CACurrentMediaTime()
        defer {
            reloads += 1
            maxReloadSeconds = max(maxReloadSeconds, CACurrentMediaTime() - start)
        }
        var relayout = relayout
        if let environment = lookup.layouts.environment, environment.wrapCode != CmuxMobilePreferences.wrapCode() {
            environmentChanged(reloads: false)
            relayout = true
        }
        let turns = source.turns()
        let ratingPrompt: AppRatingPromptRow? = source.frame() == nil
            ? store.ratingPromptStore.activePrompt(forSession: store.summary.id).map(AppRatingPromptRow.init)
            : nil
        var built = builder.build(turns: turns, pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: source.pagesHistory && store.hasEarlierHistory,
                                  startLabels: store.startLabels,
                                  ratingPrompt: ratingPrompt,
                                  folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) })
        if let frame = source.frame() {
            if let parent = frame.parent {
                let pill = ChatRow(id: "subagent-of", turnID: "subagent-of", kind: .subagentOf(parent), gap: 0)
                built.insert(ChatTurnRows(turnID: pill.turnID, rows: [pill], generation: -1), at: 0)
            }
            let footer = ChatRow(id: "subagent-footer", turnID: "subagent-footer", kind: .subagentFooter(frame.footer), gap: 18)
            built.append(ChatTurnRows(turnID: footer.turnID, rows: [footer], generation: -2))
        }
        var ids: [String] = []
        ids.reserveCapacity(order.count + 4)
        var seen = Set<String>()
        var arrived: [String] = []
        for turn in built {
            if let shown = shownTurns[turn.turnID], shown.generation == turn.generation, turn.generation >= 0,
               !shown.ids.contains(where: seen.contains) {
                seen.formUnion(shown.ids)
                ids += shown.ids
                continue
            }
            var turnIDs: [String] = []
            turnIDs.reserveCapacity(turn.rows.count)
            for var row in turn.rows {
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                if let item = items[row.id] {
                    if item.row != row {
                        item.row = row
                        item.revision &+= 1
                        lookup.revisions.bump(row.id)
                        lookup.rows[row.id] = row
                    }
                } else {
                    let item = RowItem(row: row, history: self)
                    item.fold = lookup.fold(row)
                    items[row.id] = item
                    lookup.rows[row.id] = row
                    lookup.revisions.bump(row.id)
                    arrived.append(row.id)
                    if loaded, !store.isReplayed(Self.storeID(row)) { fadeIn.insert(row.id) }
                }
                turnIDs.append(row.id)
            }
            shownTurns[turn.turnID] = (turn.generation, turnIDs)
            ids += turnIDs
        }
        trailingGap = CGFloat(ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last))
        // A disclosure opened or closed: the rows that draw it are drawn again, held on their top edge.
        var toggled: [String] = []
        let disclosures = surface.disclosures.revision
        if disclosures != shownDisclosures {
            if shownDisclosures >= 0 {
                for id in ids {
                    guard let item = items[id] else { continue }
                    let now = lookup.fold(item.row)
                    if now != item.fold {
                        item.fold = now
                        item.revision &+= 1
                        item.hosted = nil
                        toggled.append(id)
                    }
                }
            }
            shownDisclosures = disclosures
        }
        // Find in Chat's current match moved: the rows losing and taking the mark draw again.
        let marked = surface.find?.currentBlock.map(ChatTranscriptList.rowID(findBlock:))
        if marked != lookup.findMarked {
            for id in [lookup.findMarked, marked].compactMap(\.self) { items[id]?.revision &+= 1 }
            lookup.findMarked = marked
        }
        if ids.count < items.count {
            let live = Set(ids)
            for (id, item) in items where !live.contains(id) {
                if let prepared = item.prepared { pool(prepared) }
                item.prepared = nil
            }
            items = items.filter { live.contains($0.key) }
            lookup.rows = lookup.rows.filter { live.contains($0.key) }
            lookup.revisions.retain(live)
            lookup.layouts.retain(live)
            lookup.shownNative = lookup.shownNative.filter { live.contains($0.key) }
            lookup.shownPool = lookup.shownPool.filter { live.contains($0.key) }
            lookup.viewedShown = lookup.viewedShown.filter { live.contains($0.key) }
            fadeIn.formIntersection(live)
            let turnIDs = Set(built.map(\.turnID))
            shownTurns = shownTurns.filter { turnIDs.contains($0.key) }
        }
        bumpRowsWhoseCellChanged()
        let newestChanged = ids.last != order.last
        if ids != order {
            order = ids
            version += 1
            listItems = ids.reversed().compactMap { items[$0] }
        }
        // Rows that draw a disclosure the person just toggled keep their top edge; everything
        // else is the list's own rule (the newest row on the composer, or the reader's rows still).
        var anchor = TGListAnchor.automatic
        let ratingChanged = items.values.contains {
            if case .ratingPrompt = $0.row.kind { return $0.hosted?.revision != $0.revision }
            return false
        }
        var animation: TGListAnimation? = loaded && !relayout ? .spring(duration: ratingChanged ? 0.38 : (newestChanged ? 0.4 : 0.28)) : nil
        if let first = toggled.first(where: { list.frame(of: $0) != nil }) {
            anchor = .rowFarEdge(first)
            animation = fold ?? .spring(duration: 0.35)
        }
        applyToList(anchor: anchor, animation: animation, relayout: relayout)
        loaded = true
        prepareAround(list.loadedRange)
        readEarlierIfNear(list.loadedRange)
        spillIfResting()
        onChange?()
    }

    private func applyToList(anchor: TGListAnchor, animation: TGListAnimation?, relayout: Bool = false) {
        list.apply(items: listItems, version: version, anchor: anchor, animation: animation, insets: insets?(), relayout: relayout)
    }

    /// Cells measured for rows the list did not show after all go back to their pools.
    private func releasePrepared() {
        guard !preparedItems.isEmpty else { return }
        for item in preparedItems {
            if let prepared = item.prepared { pool(prepared) }
            item.prepared = nil
        }
        preparedItems = []
    }

    /// The id the store marks replayed for this row (`TurnRow.id`, or the turn's).
    private static func storeID(_ row: ChatRow) -> String {
        if case .block = row.kind, let hash = row.id.firstIndex(of: "#") { return String(row.id[..<hash]) }
        if row.id.hasPrefix("u-") || row.id.hasPrefix("cx-") { return row.turnID }
        return row.id
    }

    // MARK: Disclosures

    /// Rows with views whose cell type changed with nothing else (a disclosure settling) draw again.
    private func bumpRowsWhoseCellChanged() {
        for row in list.loadedRows() {
            guard let item = items[row.id], let live = item.live else { continue }
            if !fits(live, item) {
                item.revision &+= 1
                item.hosted = nil
            } else if case .native = live.cell, case .editedFiles(let changes) = item.row.kind,
                      lookup.viewedShown[row.id] != ChatNativeRowActions.viewed(changes) {
                // A file was marked viewed in Changes: the card draws its marks again.
                item.revision &+= 1
            }
        }
    }

    /// `TranscriptFoldHold.swap`: a settling row shows its SwiftUI view now, before the change.
    func showSettlingRows() {
        UIView.performWithoutAnimation { reload() }
    }

    /// `TranscriptFoldHold.resize`: the rows move to their new heights on the disclosure's spring.
    func resizeForFold() {
        foldSprings += 1
        reload(fold: .spring(duration: 0.35))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            self.foldSprings -= 1
            guard self.foldSprings == 0 else { return }
            // Bodies that resolved their height after the spring began take it now.
            var changed = false
            for row in self.list.loadedRows() {
                guard let item = self.items[row.id], let live = item.live, case .hosted(let cell) = live.cell, let hosted = item.hosted else { continue }
                let fitted = cell.contentView.systemLayoutSizeFitting(
                    CGSize(width: hosted.width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
                let height = max(1, ceil(fitted.height))
                if abs(height - hosted.height) > 1 {
                    item.hosted = (hosted.revision, hosted.width, height)
                    changed = true
                }
            }
            if changed { self.applyToList(anchor: .automatic, animation: .spring(duration: 0.2)) }
        }
    }

    // MARK: Paging and memory

    /// Rows this many past the ones with views are laid out ahead, off the main thread.
    private static let layoutAhead = 60

    private func loadedRangeChanged(_ range: ClosedRange<Int>) {
        releasePrepared()
        prepareAround(range)
        readEarlierIfNear(range)
    }

    /// Native rows near the ones on screen are laid out off the main thread before the list
    /// needs them: a row that scrolls in has its height and its text layout waiting.
    private func prepareAround(_ range: ClosedRange<Int>?) {
        guard let range, lookup.layouts.environment != nil, !listItems.isEmpty else { return }
        let low = max(0, range.lowerBound - Self.layoutAhead / 2)
        let high = min(listItems.count - 1, range.upperBound + Self.layoutAhead)
        guard low <= high else { return }
        var jobs: [ChatNativeLayouts.Job] = []
        for index in low...high where !range.contains(index) {
            if let job = lookup.job(for: listItems[index].id) { jobs.append(job) }
        }
        guard !jobs.isEmpty else { return }
        lookup.layouts.prepare(jobs, urgent: true) { _ in }
    }

    /// Older history is read before the oldest row shows: when the rows with views come within
    /// `readAheadRows` of it (the list knows rows, not screens, away from its viewport).
    private static let readAheadRows = 40

    private func readEarlierIfNear(_ range: ClosedRange<Int>?) {
        guard loaded, !surface.holdsTranscript, let range, CACurrentMediaTime() >= readsPausedUntil else { return }
        guard listItems.count - 1 - range.upperBound < Self.readAheadRows else { return }
        if let earlier = source.earlier {
            if earlier.canLoad() { earlier.load() }
            return
        }
        guard source.pagesHistory, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        store.loadEarlier()
    }

    /// The reader rests at the newest turn: turns past the window go to disk.
    func spillIfResting() {
        guard source.pagesHistory, surface.following, !surface.holdsTranscript, !list.isMoving,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    /// A memory warning: every turn above the one the reader is on goes to disk, and pooled
    /// cells go.
    func relieveMemoryPressure() {
        pools = [:]
        guard source.pagesHistory else { return }
        let reading = surface.following ? nil
            : list.loadedRows().first(where: { $0.frame.maxY > list.farInset }).flatMap { items[$0.id]?.row.turnID }
        // The page just spilled is not read straight back.
        readsPausedUntil = CACurrentMediaTime() + 5
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
    }

    // MARK: For the controller

    var isEmpty: Bool { order.isEmpty }
    func row(_ id: String) -> ChatRow? { items[id]?.row }

    func scrollToNewest(animated: Bool) {
        applyToList(anchor: .newest, animation: animated ? .curve(duration: 0.3, .curveEaseOut) : nil)
    }

    func scrollToOldest(animated: Bool) {
        guard let oldest = order.first else { return }
        applyToList(anchor: .row(oldest, fromFar: 0), animation: animated ? .curve(duration: 0.3, .curveEaseOut) : nil)
    }

    /// Brings the row under the header, `clearance` points below it, at `position` (0...1) of its height.
    func reveal(_ id: String, position: Double, clearance: CGFloat, animated: Bool) {
        guard let item = items[id] else { return }
        let height = item.height(width: list.bounds.width)
        let into = max(0, height * CGFloat(position) - 24)
        applyToList(anchor: .row(id, fromFar: clearance - into), animation: animated ? .curve(duration: 0.3, .curveEaseOut) : nil)
    }
}

#endif
