import Foundation

/// The exact inverse of one intent's last overlay apply, so the overlay
/// can be lifted before daemon events apply to the confirmed records and
/// put back after.
enum IntentUndo: Equatable {
    case moveTab(surface: SurfaceID, fromPane: PaneID, fromIndex: Int, toPane: PaneID)
    case tabName(surface: SurfaceID, name: String?)
    case tabPinned(surface: SurfaceID, pinned: Bool)
    case paneName(pane: PaneID, name: String?)
    case screenName(screen: ScreenID, name: String?)
    case screenColor(screen: ScreenID, color: String?)
    case screenIcon(screen: ScreenID, icon: String?)
    case screenPinned(screen: ScreenID, pinned: Bool)
    case dividerVisible(screen: ScreenID, split: SplitID, visible: Bool)
    case workspaceName(key: WorkspaceKey, name: String)
    case workspaceColor(key: WorkspaceKey, color: String?)
    /// The workspace's daemon-order index and group before the apply.
    case workspacePlace(key: WorkspaceKey, index: Int, group: WorkspaceGroupID?)
    case workspaceGroupCollapsed(WorkspaceGroupID, collapsed: Bool)
    case tabGroupCollapsed(TabGroupID, collapsed: Bool)
    /// The column's row heights before the apply.
    case rowHeights(column: ColumnID, heights: [RowHeightValue])
    /// The provisional tab a create intent inserted.
    case createdTab(surface: SurfaceID, pane: PaneID)
    /// The tab's record before a session bind.
    case tabSnapshot(surface: SurfaceID, previous: TabSnapshot)
    /// The screen's split tree and columns before a provisional split, and the provisional pane
    /// (nil when the split placed the daemon's pane, which the records already list).
    case splitPane(screen: ScreenID, layout: LayoutNode, columns: [ColumnSnapshot], pane: PaneID?)
    /// The daemon's tab or pane of a creation the person closed first (``CancelledCreation``).
    case hiddenTab(HiddenTab)
    case hiddenPane(HiddenPane)
    /// The daemon tabs a close intent took out of the visible records, in removal order.
    case closedTabs([HiddenTab])
    /// A create's guessed daemon tab hidden (``ProvisionalTab/matched(_:in:)``) and its
    /// provisional tab shown, until the daemon names the tab's create.
    indirect case guessedTab(hidden: HiddenTab, provisional: IntentUndo?)
    /// The provisional screen shown in workspace `key`, and whether the workspace itself was the
    /// provisional one (inserted) rather than the daemon's.
    case createdWorkspace(key: WorkspaceKey, inserted: Bool, hidden: HiddenScreens)
    /// What a dock's overlay changed (``ProvisionalDock``).
    case dockTab(ProvisionalDock.Undo)
    /// A tab's split (``ProvisionalTabSplit``): the split's own undo, and the tab the overlay moved into the new pane
    /// (nil when the daemon's records already had it there).
    indirect case splitTab(split: IntentUndo, moved: ProvisionalTabSplit.MovedTab?)
    /// A creation whose stand-in tab the person closed while the creation goes on (a dock's fresh tab,
    /// ``CancelledCreation/closeStandIn(_:in:)``): its overlay without the stand-in, then the daemon's fresh tab
    /// hidden once the records hold it.
    indirect case closedStandIn(overlay: IntentUndo?, hidden: HiddenTab?)
    /// The pane the screen showed zoomed before the apply (nil: none).
    case screenZoom(screen: ScreenID, pane: PaneID?)
    /// The two panes a swap exchanged in the screen's tree; the same exchange again is its inverse.
    case swappedPanes(screen: ScreenID, first: PaneID, second: PaneID)
}

extension IntentUndo {
    /// The daemon tabs this undo puts back into the visible records (``DaemonStore/withOverlayLifted(writer:snapshot:_:)``
    /// drops each from a pane the apply closed).
    var hiddenTabModels: [TabModel] {
        switch self {
        case .hiddenTab(let hidden): [hidden.tab]
        case .closedTabs(let hidden): hidden.map(\.tab)
        case .guessedTab(let hidden, let provisional): [hidden.tab] + (provisional?.hiddenTabModels ?? [])
        case .closedStandIn(let overlay, let hidden): (overlay?.hiddenTabModels ?? []) + (hidden.map { [$0.tab] } ?? [])
        default: []
        }
    }
}

struct PendingIntent {
    let transaction: ClientTransactionID
    let kind: Intent
    /// The intent settles once the store's applied sequence reaches this
    /// (nil until known). The one place a `request-settled` sequence plugs in.
    var settleSequence: UInt64?
    /// The reply came on a connection that ended before the store applied
    /// its events: the next snapshot (requested on the next connection,
    /// so ordered after the reply) holds its result.
    var settlesAtSnapshot = false
    /// Inverse of the overlay apply now in the records (nil when that apply
    /// changed nothing).
    var undo: IntentUndo?
    /// A create intent whose reply named the daemon's tab: once the records hold that surface,
    /// the provisional tab is no longer shown.
    var createdSurface: SurfaceID?
    /// `createdSurface` came from the daemon naming this transaction (its echo or reply), not
    /// from ``ProvisionalTab/matched(_:in:)``'s guess. A guessed tab is only hidden (the
    /// provisional tab shows meanwhile); only a confirmed one replaces it or is ever closed.
    var createdConfirmed = false
    /// Due, but what it shows has not reached the daemon's records yet (a split's pane, cx-ry0y):
    /// it leaves the log once they hold it, or with the next snapshot.
    var awaitsRecords = false
    /// A split's daemon pane reached the records (its `pane-added`): once it
    /// leaves them, the split has nothing left to place (``ProvisionalSplit/paneGone(_:in:)``).
    var daemonPaneSeen = false
    /// The person closed what it creates before the daemon made it (``CancelledCreation``): it
    /// shows nothing, hides the daemon's tab or pane, and leaves once the records drop it.
    var closeWhenCreated = false
    /// The person closed the stand-in tab this creation shows while the rest of it goes on (a dock's fresh tab:
    /// the chat still docks). The stand-in shows no more, and the daemon's fresh tab is hidden and closed once the
    /// records hold it; it leaves once they drop it (``CancelledCreation/closeStandIn(_:in:)``).
    var standInClosed = false
    /// The daemon's surface was handed to the close (``DaemonCreations/onClose(_:)``).
    var closeRequested = false
    /// The surface the creation's reply named (a split's; a create's is `createdSurface`).
    var replySurface: SurfaceID?
    /// Closes of a cancelled creation's daemon surface sent so far (a timed-out close is sent again).
    var closeAttempts = 0
    /// A script batch's intent held back by its ``StoreStage``: in the log (ordered with the rest)
    /// but not shown, and never due, until the stage commits.
    var held = false
    /// The slow request log's clock when the intent was shown (``SlowRequestLog/uptime``); 0: no log.
    var shownAt: UInt64 = 0
    /// A tab move's place by the tabs beside it, read after its first apply: each later apply puts the tab there
    /// again, so the move's index is not used on a list that changed meanwhile (``TabMovePlace``).
    var movePlace: TabMovePlace?
}

/// The ordered log of pending intents. Pure bookkeeping: the store applies
/// and lifts the overlay (`DaemonStore+Intents.swift`).
struct IntentLog {
    private(set) var entries: [PendingIntent] = []
    /// The models Cmd-N's pending creates show (``DaemonStore/provisionalWorkspaces``).
    var workspaceModels = ProvisionalWorkspaceModels()
    /// Closes the daemon's surface of a creation the person closed first (``DaemonCreations/onClose(_:)``).
    var closeCancelled: ((ClientTransactionID, SurfaceID) -> Void)?
    /// Recently settled transactions (bounded), so a late echo, reply or
    /// rejection for one never settles it again.
    private var settled: [ClientTransactionID] = []
    let settledLimit: Int

    init(settledLimit: Int = 256) {
        self.settledLimit = settledLimit
    }

    var isEmpty: Bool { entries.isEmpty }

    func contains(_ transaction: ClientTransactionID) -> Bool {
        entries.contains { $0.transaction == transaction }
    }

    func wasSettled(_ transaction: ClientTransactionID) -> Bool { settled.contains(transaction) }

    /// Appends a new intent. False when the transaction is already pending
    /// or already settled (an id is never reused).
    mutating func append(_ intent: Intent, transaction: ClientTransactionID, held: Bool = false, shownAt: UInt64 = 0) -> Bool {
        guard !contains(transaction), !wasSettled(transaction) else { return false }
        var entry = PendingIntent(transaction: transaction, kind: intent)
        entry.held = held
        entry.shownAt = shownAt
        entries.append(entry)
        return true
    }

    /// Whether any intent is held by a stage.
    var hasHeld: Bool { entries.contains(where: \.held) }

    /// Shows the held intents with the rest (their stage committed): the next overlay restore
    /// applies them in log order.
    mutating func releaseHeld() {
        entries = entries.map { entry in
            var entry = entry
            entry.held = false
            return entry
        }
    }

    /// Records the sequence that settles `transaction`; keeps the smaller
    /// of two (either bound is sound: every event up to it is applied).
    mutating func settle(_ transaction: ClientTransactionID, at sequence: UInt64) {
        entries.modifyFirst(where: { $0.transaction == transaction }) { entry in
            entry.settleSequence = min(entry.settleSequence ?? sequence, sequence)
        }
    }

    /// The reply came but no sequence bounds it: settle at the next snapshot.
    mutating func settleAtSnapshot(_ transaction: ClientTransactionID) {
        entries.modifyFirst(where: { $0.transaction == transaction }) { $0.settlesAtSnapshot = true }
    }

    /// Removes and returns the intent for `transaction`, recording it as settled.
    mutating func remove(_ transaction: ClientTransactionID) -> PendingIntent? {
        guard let index = entries.firstIndex(where: { $0.transaction == transaction }) else { return nil }
        noteSettled(transaction)
        return entries.remove(at: index)
    }

    /// Whether a settlement would remove anything now. An intent awaiting the records leaves on
    /// the apply that brings them, never on a settlement by itself.
    func hasDue(appliedSequence: UInt64) -> Bool {
        entries.contains { !$0.awaitsRecords && Self.isDue($0, appliedSequence: appliedSequence, snapshot: false) }
    }

    /// Removes the intents whose settle sequence the store reached (and,
    /// after a snapshot, those waiting for one). A due intent whose result
    /// the records do not show yet (`awaiting`) stays until they do, so its
    /// undo and the daemon's result land in one apply; a snapshot removes it
    /// regardless, as it holds everything the daemon did.
    mutating func removeDue(appliedSequence: UInt64, snapshot: Bool = false,
                            awaiting: (PendingIntent) -> Bool = { _ in false }) -> [PendingIntent] {
        var due: [PendingIntent] = []
        var kept: [PendingIntent] = []
        for var entry in entries {
            guard entry.awaitsRecords || Self.isDue(entry, appliedSequence: appliedSequence, snapshot: snapshot) else {
                kept.append(entry)
                continue
            }
            // A cancelled creation stays while the records hold what it made, snapshot or not.
            if !snapshot || entry.closeWhenCreated || entry.standInClosed, awaiting(entry) {
                entry.awaitsRecords = true
                kept.append(entry)
            } else {
                due.append(entry)
            }
        }
        entries = kept
        for intent in due { noteSettled(intent.transaction) }
        return due
    }

    /// A new connection numbers its events from its own serial, so a settle
    /// sequence from the previous one no longer compares: an intent whose
    /// reply came settles with the new connection's first snapshot.
    mutating func connectionReplaced() {
        replacedStandIns.removeAll(); replacedStandInSurfaces.removeAll(); closedTabs.removeAll() // another daemon may reuse their surfaces
        entries = entries.map { entry in
            var entry = entry
            if entry.settleSequence != nil {
                entry.settleSequence = nil
                entry.settlesAtSnapshot = true
            }
            return entry
        }
    }

    private static func isDue(_ intent: PendingIntent, appliedSequence: UInt64, snapshot: Bool) -> Bool {
        // A held intent never showed: it leaves only after its stage released it.
        if intent.held { return false }
        if snapshot, intent.settlesAtSnapshot { return true }
        return intent.settleSequence.map { appliedSequence >= $0 } ?? false
    }

    /// Settled, but what it shows has not reached the records yet: it leaves the log on the
    /// apply that brings them, or with the next snapshot.
    mutating func awaitRecords(_ transaction: ClientTransactionID) {
        entries.modifyFirst(where: { $0.transaction == transaction }) { $0.awaitsRecords = true }
    }

    /// Recently cancelled creations (bounded), still known after their intent left the log, so a
    /// late reply never selects or focuses what the person closed.
    private var cancelled: [ClientTransactionID] = []

    func wasCancelled(_ transaction: ClientTransactionID) -> Bool { cancelled.contains(transaction) }

    /// The daemon surface each recently created stand-in tab became, by the stand-in's tab id
    /// (bounded), still known after its intent left the log: a pane's strip shows the records one
    /// observation step late, and a key acting on the stand-in it still selects acts on that tab
    /// (``DaemonCreations/replacement(ofStandIn:in:)``).
    private var replacedStandIns: [(standIn: String, surface: SurfaceID)] = []
    /// The daemon surface each recently created stand-in surface became, so a sibling stand-in anchored
    /// after an earlier stand-in keeps its slot after that earlier stand-in settles.
    private var replacedStandInSurfaces: [(standIn: SurfaceID, surface: SurfaceID)] = []
    private static let replacedStandInLimit = 64

    func replacement(ofStandIn id: String) -> SurfaceID? { replacedStandIns.last { $0.standIn == id }?.surface }
    func replacement(ofStandInSurface surface: SurfaceID) -> SurfaceID? { replacedStandInSurfaces.last { $0.standIn == surface }?.surface }
    func standIn(replacedBy surface: SurfaceID) -> String? { replacedStandIns.last { $0.surface == surface }?.standIn }

    /// The daemon tabs the person closed lately (bounded, newest last), still known after their close settled: a new
    /// tab's move that waits for its tab to be listed stops waiting for one already closed (``DaemonStore/closedLately(_:)``).
    private(set) var closedTabs: [(id: String, surface: SurfaceID)] = []

    /// Notes `tabs` closed; the overlay applies a close again on every restore, so each is listed once.
    mutating func noteClosed(_ tabs: [(id: String, surface: SurfaceID)]) {
        for tab in tabs where !closedTabs.contains(where: { $0.id == tab.id }) { closedTabs.append(tab) }
        if closedTabs.count > Self.replacedStandInLimit { closedTabs.removeFirst(closedTabs.count - Self.replacedStandInLimit) }
    }

    /// The tabs on `surfaces` are not closed after all (their close was rejected).
    mutating func forgetClosed(_ surfaces: Set<SurfaceID>) {
        closedTabs.removeAll { surfaces.contains($0.surface) }
    }

    /// The created tabs still to report to the app, oldest first: the stand-in's tab id, whether it is a page tab
    /// (the store has one report for each kind) and the daemon's tab. The daemon's tab of a creation arrives while
    /// the pending intents are lifted, so the app hears of it when that apply ends (``OverlayReports``).
    private var createdToReport: [(id: String, page: Bool, tab: TabModel)] = []

    mutating func noteCreatedToReport(_ id: String, page: Bool, tab: TabModel) { createdToReport.append((id, page, tab)) }

    /// The created tabs to report now; none is left to report after this call.
    mutating func takeCreatedToReport() -> [(id: String, page: Bool, tab: TabModel)] {
        defer { createdToReport = [] }
        return createdToReport
    }

    /// Whether daemon surface `surface` took a recently created stand-in's place.
    func replacedAStandIn(_ surface: SurfaceID) -> Bool { replacedStandIns.contains { $0.surface == surface } }

    /// The terminal host id each recently settled stand-in tab minted (bounded), by the stand-in's tab id: a dock's fresh
    /// tab, which no reply names, is still known as its stand-in's after the dock left the log in the step before a strip
    /// shows it (review F1 on #38108).
    private var settledTerminals: [(standIn: String, terminal: TerminalID)] = []

    func settled(standIn id: String, minted terminal: TerminalID) -> Bool { settledTerminals.contains { $0.standIn == id && $0.terminal == terminal } }

    /// The public pane id each recently settled split's (column's, row's, moved tab's) stand-in pane was made under
    /// (bounded), by the stand-in's handle: a window can show the stand-in's record for a step after the split left the
    /// log, and a create pressed on it then still names the daemon's pane (``DaemonStore/daemonTarget(_:)``).
    private var settledPanes: [(standIn: PaneID, paneID: String)] = []

    func settledPane(ofStandIn handle: PaneID) -> String? { settledPanes.last { $0.standIn == handle }?.paneID }

    /// `entry` left the log unrefused: a stand-in pane the person kept is remembered by its public id, and a terminal
    /// stand-in by the host id it minted.
    mutating func noteStandInSettled(_ entry: PendingIntent) {
        if !entry.closeWhenCreated, !entry.standInClosed, let provisional = entry.kind.provisionalPane {
            settledPanes.append((provisional.handle, provisional.paneID))
            if settledPanes.count > Self.replacedStandInLimit { settledPanes.removeFirst(settledPanes.count - Self.replacedStandInLimit) }
        }
        guard !entry.closeWhenCreated, !entry.standInClosed, let tab = entry.kind.standInTab,
              let id = tab.tabResourceID?.rawValue, let terminal = tab.terminalID else { return }
        settledTerminals.append((id, terminal))
        if settledTerminals.count > Self.replacedStandInLimit { settledTerminals.removeFirst(settledTerminals.count - Self.replacedStandInLimit) }
    }

    /// False when `transaction` is not pending.
    mutating func markCloseWhenCreated(_ transaction: ClientTransactionID) -> Bool {
        guard entries.modifyFirst(where: { $0.transaction == transaction }, { $0.closeWhenCreated = true }) else { return false }
        cancelled.append(transaction)
        if cancelled.count > settledLimit { cancelled.removeFirst(cancelled.count - settledLimit) }
        return true
    }

    /// False when `transaction` is not pending or its stand-in was closed already.
    mutating func markStandInClosed(_ transaction: ClientTransactionID) -> Bool {
        entries.modifyFirst(where: { $0.transaction == transaction && !$0.standInClosed }, { $0.standInClosed = true })
    }

    mutating func noteCloseRequested(_ transaction: ClientTransactionID) {
        entries.modifyFirst(where: { $0.transaction == transaction }) {
            $0.closeRequested = true
            $0.closeAttempts += 1
        }
    }

    /// The close of a cancelled creation's surface timed out: it may be sent again (at most
    /// `limit` sends in all). False when it is not pending or is out of attempts.
    mutating func allowCloseRetry(_ transaction: ClientTransactionID, limit: Int) -> Bool {
        entries.modifyFirst(where: { $0.transaction == transaction && $0.closeAttempts < limit }) { $0.closeRequested = false }
    }

    /// The daemon reported the pane under public id `paneID`: the split that mints it saw its pane.
    mutating func noteDaemonPane(_ paneID: String) {
        entries.modifyFirst(where: { entry in
            entry.kind.provisionalPane?.paneID == paneID
        }) { $0.daemonPaneSeen = true }
    }

    mutating func noteReplySurface(_ transaction: ClientTransactionID, surface: SurfaceID) {
        entries.modifyFirst(where: { $0.transaction == transaction }) { $0.replySurface = surface }
    }

    /// `confirmed`: the daemon named `transaction` with `surface`; a guess elsewhere that named
    /// the same surface is dropped (that create's own echo or reply will name its tab).
    mutating func noteCreated(_ transaction: ClientTransactionID, surface: SurfaceID, confirmed: Bool = true) {
        entries.modifyFirst(where: { $0.transaction == transaction }) {
            $0.createdSurface = surface
            if confirmed { $0.createdConfirmed = true }
        }
        guard confirmed else { return }
        // A closed stand-in became nothing the person sees: its daemon tab is hidden and closed (``CancelledCreation``).
        if let entry = entries.first(where: { $0.transaction == transaction }), !entry.closeWhenCreated, !entry.standInClosed,
           let standInTab = entry.kind.standInTab, let standIn = standInTab.tabResourceID?.rawValue {
            replacedStandIns.removeAll { $0.standIn == standIn }
            replacedStandIns.append((standIn, surface))
            if replacedStandIns.count > Self.replacedStandInLimit { replacedStandIns.removeFirst(replacedStandIns.count - Self.replacedStandInLimit) }
            replacedStandInSurfaces.removeAll { $0.standIn == standInTab.surface }
            replacedStandInSurfaces.append((standInTab.surface, surface))
            if replacedStandInSurfaces.count > Self.replacedStandInLimit { replacedStandInSurfaces.removeFirst(replacedStandInSurfaces.count - Self.replacedStandInLimit) }
        }
        entries = entries.map { entry in
            guard entry.transaction != transaction, entry.createdSurface == surface, !entry.createdConfirmed else { return entry }
            var entry = entry
            entry.createdSurface = nil
            return entry
        }
    }

    /// False (nothing set) when `index` is not in the log.
    @discardableResult
    mutating func setUndo(_ undo: IntentUndo?, at index: Int) -> Bool {
        entries.modify(checked: index) { $0.undo = undo }
    }

    /// What an apply of entry `index` left (``IntentOverlay/show(_:in:)``): its inverse, and a tab move's place.
    mutating func setShown(_ shown: (undo: IntentUndo?, place: TabMovePlace?), at index: Int) -> Bool {
        entries.modify(checked: index) { entry in
            entry.undo = shown.undo
            entry.movePlace = shown.place
        }
    }

    private mutating func noteSettled(_ transaction: ClientTransactionID) {
        settled.append(transaction)
        if settled.count > settledLimit { settled.removeFirst(settled.count - settledLimit) }
    }
}
