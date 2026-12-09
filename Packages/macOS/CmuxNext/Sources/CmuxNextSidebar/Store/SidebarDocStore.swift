import CmuxNextActions
public import Foundation
public import Observation
import os

/// The home session's sidebar document as this app shows it
/// (`sidebar-doc-v1`). The daemon owns the document; this store keeps the
/// client mirror (`SidebarMirror`: confirmed document plus pending intents,
/// ordered and judged by the Rust reducer) and the records the rows draw.
/// Every move is one intent: applied to the mirror at once, sent as one
/// `sidebar.move` (or pin, unpin, apply) with an idempotency key, settled
/// by the daemon's echoed batch, and undone with the inverse the daemon
/// returns (one undo entry per move). A batch whose revision skips one
/// refetches the document.
@Observable @MainActor
public final class SidebarDocStore {
    /// The records of the confirmed document.
    public private(set) var records = SidebarDocRecords()
    /// Changes whenever what the sidebar draws may have changed (a load, a
    /// batch, an intent): the bridge rebuilds its rows on it.
    public private(set) var version: UInt64 = 0
    /// Moves when a batch folded or opened groups and changed nothing else
    /// (`lastFolds`): no row is rebuilt for a fold, each window applies it to
    /// its own rows (plans/cmux-next/state-ownership-DESIGN.md).
    public private(set) var foldRevision: UInt64 = 0
    /// The groups the last fold-only batch folded (id to `collapsed`).
    @ObservationIgnored public private(set) var lastFolds: [String: Bool] = [:]
    /// Each group's confirmed fold, read without observation: the sidebar maps a group's
    /// `collapsed` from it, so a fold's echo rebuilds nothing (`SidebarDocProjection` keeps the
    /// fold it was built with).
    @ObservationIgnored public private(set) var groupFolds: [String: Bool] = [:]
    /// Sidebar document phase paired with its projection (`!isActive && shown != nil` and `isProvisional && !isActive` are unrepresentable).
    public nonisolated enum DocPhase: Equatable, Sendable, CustomStringConvertible {
        case inactive, provisional(SidebarDocProjection?), live(SidebarDocProjection?)
        public var isActive: Bool { if case .inactive = self { false } else { true } }
        public var isProvisional: Bool { if case .provisional = self { true } else { false } }
        public var shown: SidebarDocProjection? { switch self { case .inactive: nil; case .provisional(let p), .live(let p): p } }
        public var phaseLabel: String {
            switch self {
            case .inactive: "inactive"; case .provisional(nil): "provisional.pending"; case .provisional(.some): "provisional"
            case .live(nil): "live.pending"; case .live(.some): "live"
            }
        }
        public var description: String { phaseLabel }
    }
    /// Document fetch lifecycle (`refetchQueued && !isLoading` is unrepresentable).
    public nonisolated enum LoadPhase: Equatable, Sendable, CustomStringConvertible {
        case idle, loading(refetchQueued: Bool)
        public var isLoading: Bool { self != .idle }
        public var refetchQueued: Bool { self == .loading(refetchQueued: true) }
        public var phaseLabel: String { switch self { case .idle: "idle"; case .loading(refetchQueued: false): "loading"; case .loading(refetchQueued: true): "loading.refetch_queued" } }
        public var description: String { phaseLabel }
    }
    @ObservationIgnored private var storedDocPhase: DocPhase = .inactive
    public var docPhase: DocPhase { access(keyPath: \.docPhase); return storedDocPhase }
    public var isActive: Bool { access(keyPath: \.isActive); return storedDocPhase.isActive }
    public var isProvisional: Bool { access(keyPath: \.isProvisional); return storedDocPhase.isProvisional }
    /// What the sidebar draws from the document (`show(live:)`); nil while inactive.
    public internal(set) var shown: SidebarDocProjection? {
        get { access(keyPath: \.shown); return storedDocPhase.shown }
        set {
            switch (storedDocPhase, newValue) {
            case (.inactive, nil): break
            case (.inactive, let p?): transitionDoc(.live(p))
            case (.provisional, let p): transitionDoc(.provisional(p))
            case (.live, let p): transitionDoc(.live(p))
            }
        }
    }
    private func transitionDoc(_ next: DocPhase) {
        let prev = storedDocPhase
        let (activeDiff, provDiff, shownDiff) = (prev.isActive != next.isActive, prev.isProvisional != next.isProvisional, prev.shown != next.shown)
        guard activeDiff || provDiff || shownDiff else { return }
        storedDocPhase = next
        if shownDiff { shownChanges &+= 1 }
        withMutation(keyPath: \.docPhase) {}
        if activeDiff { withMutation(keyPath: \.isActive) {}; placements.reset(drawnRefs) } // the document came or went
        if provDiff { withMutation(keyPath: \.isProvisional) {} }
        if shownDiff { withMutation(keyPath: \.shown) {} }
    }
    /// Counts the changes of `shown`. A window records the count its rows were built at: its rows pass runs a hop
    /// after `show`, so a caught-up document says nothing about one window's rows.
    @ObservationIgnored public private(set) var shownChanges: UInt64 = 0
    /// The `version` `shown` was built at: behind `version` while an applied change (a Cmd-N move) waits for the next
    /// `show`, a hop later.
    @ObservationIgnored public internal(set) var shownVersion: UInt64 = 0

    @ObservationIgnored let mirror: SidebarMirror
    @ObservationIgnored private let remote: (any SidebarDocRemote)?
    /// Why the person's own change was refused or failed (the refusal HUD); a change nobody here made is only logged.
    @ObservationIgnored public var onRefused: @MainActor (String) -> Void = { _ in }
    /// Above zero inside ``automatically(_:)``.
    @ObservationIgnored private var automaticDepth = 0
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.doc")
    /// The space a band edit is made in (the acting window's): a link, tab or app pinned to Pinned stores it
    /// (`extra.room`) and draws only in that space (spaces.md). Nil stores none.
    @ObservationIgnored public var newItemRoom: @MainActor () -> String? = { nil }
    /// Posted when a change was refused (by the mirror or the daemon), with its `key` in userInfo:
    /// a list holding that drop's look lets it go.
    nonisolated public static let refusedNotification = Notification.Name("cmux.sidebar.docRefused")
    /// Posted when a change changed nothing (a no-op move echoes no batch), with its `key`: a list holding its look lets it go.
    nonisolated public static let settledNotification = Notification.Name("cmux.sidebar.docSettled")
    /// The idempotency key of the last change sent (a list matches a drop's notifications by it).
    public private(set) var lastIntentKey: String?

    /// Tells every list that the change `key` was refused, logs its code, and shows why (`onRefused`) only when the
    /// person made it: a change nobody here asked for (auto-archive, an agent's or script's run, a replay) is no
    /// move of theirs to explain (Leo, 2026-11-14, on a toast for such a change: "what am i seeing here").
    private func refuse(_ code: String, origin: SidebarDocChangeOrigin, key: String, detail: String = "", ops: Data? = nil) {
        NotificationCenter.default.post(name: Self.refusedNotification, object: self, userInfo: ["key": key])
        tell(code, origin: origin, key: key, detail: detail, ops: ops)
    }

    /// Logs why the change `key` did not apply: its code, who made it, its title and error, and its ops (private: a
    /// group's name may be in them). Error level, so the line is kept on disk and can be read after the fact (a notice
    /// for Leo's toast of 2026-11-14 was nowhere in the unified log). Shows it only when the person made the change.
    private func tell(_ code: String, origin: SidebarDocChangeOrigin, key: String, detail: String = "", ops: Data? = nil) {
        Self.logger.error("""
            sidebar change \(key, privacy: .public) not applied: \(code, privacy: .public) \
            (\(origin.rawValue, privacy: .public)) \(detail, privacy: .public) \
            ops \(ops.map { String(decoding: $0.prefix(2048), as: UTF8.self) } ?? "", privacy: .private)
            """)
        guard origin == .person else { return }
        onRefused(SidebarDocStrings.refused(code))
    }

    /// Who makes the change being sent now: an action run's origin (`user` is the person), else the person (a click
    /// or drag runs outside action runs) unless ``automatically(_:)`` is on.
    var changeOrigin: SidebarDocChangeOrigin {
        if automaticDepth > 0 { return .automatic }
        guard let run = ActionRunScope.current else { return .person }
        return run.origin == .user ? .person : .automatic
    }

    /// Runs `body`, whose changes nobody here asked for (auto-archive's background pass): a refusal is logged, never shown.
    public func automatically<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        automaticDepth += 1
        defer { automaticDepth -= 1 }
        return try body()
    }
    /// A user's move that can be undone: the title and the undo. The App
    /// puts it on its undo surface (the toast and Cmd-Z).
    /// `origin`: `undoOrigin` when the change was sent (the undo step an undo
    /// or redo put for this inverse), so the App fills that step.
    @ObservationIgnored public var onUndoable: @MainActor (String, AnyObject?, @escaping @MainActor () -> Void) -> Void = { _, _, _ in }
    /// A user's undoable change was sent: the App puts its undo step (and toast) now and returns it; the reply fills it
    /// through `onUndoable` (its `origin`), or `onUndoRefused` takes it away. Nil: the step comes with the reply.
    @ObservationIgnored public var onUndoPending: @MainActor (String) -> AnyObject? = { _ in nil }
    /// The change sent for `origin` gave no undoable inverse (refused, or a no-op): its step stays empty.
    @ObservationIgnored public var onUndoRefused: @MainActor (AnyObject) -> Void = { _ in }
    /// Set by the App around running an undo step's inverse; each change sent meanwhile carries it to `onUndoable`.
    @ObservationIgnored public var undoOrigin: AnyObject?
    @ObservationIgnored public private(set) var loadPhase: LoadPhase = .idle
    var loading: Bool { loadPhase.isLoading }
    /// Changes and adopts sent and not answered yet, and who waits for none (``settled()``).
    @ObservationIgnored var inFlight = 0
    @ObservationIgnored var settledWaiters: [CheckedContinuation<Void, Never>] = []
    /// Runs when someone starts to wait in ``settled()`` (a test seam; the app sets none).
    @ObservationIgnored var onSettledWait: (@MainActor () -> Void)?
    private func queueRefetchIfLoading() { if case .loading = loadPhase { loadPhase = .loading(refetchQueued: true) } }
    private func finishLoad() -> Bool { let retry = loadPhase.refetchQueued; loadPhase = .idle; return retry }
    @ObservationIgnored private var earlyBatches: [Data] = [] // batches arrived during a load; replayed after its reply
    @ObservationIgnored var lastLive: Set<SidebarDocWorkspaceRef> = [] // live workspaces at last `show`
    @ObservationIgnored var lastConnectedRemotes: Set<String> = []
    @ObservationIgnored var lastLiveProjection: SidebarDocProjection? // paired with `lastLive` for presentation-only `reshow`
    @ObservationIgnored var requestedIconURLs: [String: String] = [:] // page icon URL last sent per url item
    @ObservationIgnored var projectionCache: SidebarDocProjectionCache?
    @ObservationIgnored private var unanswered: Set<String> = [] // pending changes settled by next document load (cx-ml98q)
    var unansweredCount: Int { unanswered.count }
    @ObservationIgnored private var failedLoads = 0 // consecutive failed loads while unanswered changes wait
    @ObservationIgnored private var adopting: Set<SidebarDocWorkspaceRef> = [] // refs already sent to `sidebar.adopt`
    @ObservationIgnored let folds = SidebarDocFolds() // the folds sent: one no ask answered is kept and sent again at a load
    @ObservationIgnored let keptChanges = SidebarDocKept() // the person's moves, pins, unpins no ask answered: asked again at a load
    @ObservationIgnored private var pendingRecords = SidebarDocPendingRecords() // optimistic record writes (#26382)
    public var shownRecords: SidebarDocRecords { pendingRecords.isEmpty ? records : pendingRecords.applied(to: records) }
    @ObservationIgnored let placements = SidebarDocPlacements() // `placesItem(with:)`: keyed, asked only when a change may move it
    @ObservationIgnored var pendingChief: [(key: String, add: SidebarPendingChief)] = []
    @ObservationIgnored var answeredChief: [String: UInt64] = [:] // revision holding each answered Chief add
    @ObservationIgnored var answeredKeys: [String: UInt64] = [:] // revision holding each answered intent awaiting echo
    /// The records of the document while the sidebar draws it; nil on the older path.
    public var activeRecords: SidebarDocRecords? { shown != nil ? records : nil }

    public init(remote: (any SidebarDocRemote)?, mirror: SidebarMirror = SidebarMirror()) { self.remote = remote; self.mirror = mirror }

    /// Whether the daemon can use the document at all.
    public var isSupported: Bool { remote?.isAvailable ?? false }

    /// Shows the launch snapshot's document (`sidebar_doc`) before the daemon answers (only before first load).
    @discardableResult
    public func loadProvisional(_ data: Data) -> Bool {
        guard !isActive, !loading, let records = try? SidebarDocRecords(document: data), mirror.load(data) != nil else { return false }
        self.records = records
        groupFolds = records.items.compactMapValues(\.body.groupCollapsed)
        transitionDoc(.provisional(nil)); bump(); return true
    }

    /// The daemon does not serve `sidebar-doc-v1`: drop the launch snapshot's document.
    public func dropProvisional() {
        guard case .provisional = storedDocPhase else { return }
        transitionDoc(.inactive); bump()
    }

    // MARK: Following the daemon

    /// Fetches the whole document (first load, reconnect, stream snapshot, revision gap).
    public func refresh() {
        if loading { queueRefetchIfLoading(); return }
        guard isSupported, let remote else {
            // Keep launch snapshot until daemon connects (`dropProvisional` if unsupported).
            if case .live = storedDocPhase { transitionDoc(.inactive); bump() }
            return
        }
        loadPhase = .loading(refetchQueued: false)
        // The load answers changes unanswered before it was asked for, and holds those answered before it.
        let answering = unanswered, held = pendingRecords.replied
        // task-owner: one sidebar.get; settles the load
        Task { [weak self] in
            defer {
                if self?.finishLoad() == true { self?.refresh() }
                self?.resumeIfSettled()
            }
            guard let data = try? await remote.get(), let records = try? SidebarDocRecords(document: data), let self,
                  let dropped = mirror.load(data) else {
                // Retry bounded times for unanswered changes or a timed-out first load under launch load (Lawrence 2026-10-29).
                let firstLoad = self.map { if case .live = $0.storedDocPhase { false } else { true } } ?? false
                if let self, !answering.isEmpty || firstLoad, self.failedLoads < (firstLoad ? Self.firstLoadAsks : Self.unsettledAsks) {
                    self.failedLoads += 1; self.queueRefetchIfLoading()
                }
                return
            }
            self.failedLoads = 0
            // Settle unanswered changes and answered changes at or before the load's revision so replays stop.
            let caughtUp = Set(self.answeredKeys.filter { $0.value <= records.revision }.keys)
            self.answeredKeys = self.answeredKeys.filter { $0.value > records.revision }
            let settled = answering.union(caughtUp).union(self.answeredChief.filter { $0.value <= records.revision }.keys)
            let rejected = settled.flatMap { mirror.reject($0) }
            let done = settled.union(dropped).union(rejected)
            self.settlePendingChief(done)
            for key in done.union(held) { self.pendingRecords.remove(key) }
            self.unanswered.subtract(answering)
            self.records = records
            self.groupFolds = records.items.compactMapValues(\.body.groupCollapsed)
            if case .live = self.storedDocPhase {} else { self.transitionDoc(.live(self.storedDocPhase.shown)) }
            self.bump(); self.placements.settle(done.union(held), touched: true, ask: self.drawnRefs)
            let early = self.earlyBatches; self.earlyBatches = []
            for batch in early { self.placingReceived(batch: batch) }
            // A fold clicked while the daemon was away goes out again: this document does not hold it (`SidebarDocFolds`).
            self.folds.loaded(shown: { self.groupFolds[Self.item(group: GroupID($0), in: records)] }) { self.setGroupCollapsed($0.group, $0.collapsed, refused: $0.refused) }
            self.keptChanges.loaded() // the moves, pins and unpins made while the daemon was away, in the order made (`SidebarDocKept`)
        }
    }

    /// One `session.events` batch of document changes (JSON, with its revision and idempotency key).
    public func receive(batch data: Data) {
        if loading {
            if earlyBatches.count < 512 { earlyBatches.append(data) }
            else { queueRefetchIfLoading() } // A fresh snapshot recovers the tail we could not retain.
        }
        placingReceived(batch: data)
    }

    func applyReceived(batch data: Data) {
        // The launch snapshot's document is not the chain a batch extends: batches wait for the first load.
        guard case .live = storedDocPhase else { return }
        // The mirror drops the pending intent with the batch's key in every case: so do its record writes.
        let key = SidebarDocWire.Batch.key(of: data)
        if let key { answeredKeys[key] = nil }
        let settled = !pendingRecords.isEmpty && key.map { pendingRecords.remove($0) } == true
        // The reducer judges the revision chain: a skipped one refetches. While a Chief change waits, the mirror also
        // names the intents the batch settled or dropped.
        let outcome: SidebarMirror.BatchOutcome
        if pendingChief.isEmpty {
            outcome = mirror.apply(batch: data)
        } else {
            let (applied, dropped) = mirror.applyDropping(batch: data)
            outcome = applied
            let wrote = dropped.reduce(false) { pendingRecords.remove($1) || $0 }
            if settlePendingChief(Set(dropped)) || wrote { bump() }
        }
        switch outcome {
        case .stale:
            if settled { bump() }
        case .refetch: return refresh()
        case .applied(let revision):
            let folds = records.apply(batch: data)
            if let revision { records.revision = revision }
            guard let folds, !settled else {
                groupFolds = records.items.compactMapValues(\.body.groupCollapsed)
                return bump()
            }
            // Folds only: the windows fold their own rows (`foldRevision`); nothing is rebuilt.
            groupFolds.merge(folds) { _, new in new }
            lastFolds = folds
            foldRevision &+= 1
        }
    }

    /// Asks the daemon to place live workspaces the document lacks (each once).
    public func adopt(_ refs: [SidebarDocWorkspaceRef]) {
        let fresh = refs.filter { !adopting.contains($0) }
        guard case .live = storedDocPhase, !fresh.isEmpty, let remote else { return } // adopts wait for the daemon's document
        adopting.formUnion(fresh)
        inFlight += 1
        // task-owner: one sidebar.adopt; its batch places the rows. A failed adopt is
        // tried again on the next structural change.
        Task { [weak self] in
            defer { self?.answered() }
            if (try? await remote.adopt(fresh, key: Self.newKey())) == nil { self?.adopting.subtract(fresh) }
        }
    }

    // MARK: Reading

    /// The rows to draw, in order (one FFI call; only on a structural rebuild).
    public func rows(_ request: SidebarViewRequest) -> [SidebarDocRow]? {
        isActive ? mirror.rows(request) : nil
    }

    /// The sections the rows of `request` draw, regrouped by the reducer (one FFI call; only on a structural rebuild).
    func projected(_ request: SidebarViewRequest) -> SidebarDocWire.Projection? {
        if isActive { mirror.count("project") }; return isActive ? mirror.projection(request) : nil
    }

    /// The ops the reducer plans for `request` on the document as shown (`SidebarMirror.plan`); a refusal while the
    /// document is not shown.
    func plan(_ request: [String: Any]) -> Result<[[String: Any]], SidebarMirror.Refusal> {
        isActive ? mirror.plan(request) : .failure(SidebarMirror.Refusal(code: "unavailable"))
    }

    /// Group item `item` sits in Pinned as the sidebar draws it, pending changes included, so a second
    /// Pin/Unpin before the daemon answers undoes the first; nil while the document is not shown. It reads
    /// the projection over the live set `show` used, so the mirror's rows (a drag reads them) stay as shown.
    public func showsPinned(group item: String) -> Bool? {
        guard isActive, shown != nil else { return nil }
        let projection = projection(live: projectionCache?.live ?? Array(lastLive))
        return projection.map { $0.bandGroups.contains { $0.id == item && $0.pinned } } ?? records.isPinned(group: item)
    }

    /// What a drop of `items` may do beside each row (one FFI call per drag).
    /// Pinned takes a drop like any section: a drag into it pins, a drag out unpins, as the palette and
    /// the API do (the reducer remembers where an item came from when it enters Pinned).
    public func acceptance(dragging items: [String]) -> [String: SidebarDocAcceptance] {
        isActive ? mirror.acceptance(dragging: items) : [:]
    }

    nonisolated public static let pinnedSection = "sec_pinned"
    /// A machine section's id is this prefix and the machine's session (the reducer's `machine_section_id`).
    nonisolated public static let machineSectionPrefix = "sec_m_"

    // MARK: Intents

    /// Moves `items` to `target` as one change and one undo step titled `title`.
    public func move(_ items: [String], to target: SidebarDocTarget, title: String) {
        guard !items.isEmpty else { return } // nothing placed yet to move (an adopt is on the way)
        if let ops = spaceKeepingMove(items, to: target) { return send(ops: ops, title: title) }
        send(.move(items, to: target, key: Self.newKey()), title: title) { remote, key, _ in try await remote.move(items, to: target, key: key) }
    }

    /// The `sidebar.apply` ops of a move that also stores the acting window's space on a link, tab or app it takes
    /// into Pinned (`roomOps`, spaces.md), in the same change; nil when it stores none (a plain `sidebar.move`).
    func spaceKeepingMove(_ items: [String], to target: SidebarDocTarget) -> [[String: Any]]? {
        let stamps = Self.roomOps(moving: items, into: target.section, room: newItemRoom(), records: settledRecords)
        guard !stamps.isEmpty else { return nil }
        return [["op": "move", "items": items, "to": target.jsonObject]] + stamps
    }

    /// Pin: the items move to the end of Pinned.
    public func pin(_ items: [String], title: String) {
        guard !items.isEmpty else { return } // nothing placed yet to move (an adopt is on the way)
        // Pin keeps a group member in its group. Only a top-level item entering Pinned takes the acting
        // window’s Space. An already pinned item still belongs to the window that pinned it.
        if let room = newItemRoom() {
            let records = settledRecords
            let entering = items.filter { id in
                guard let record = records.items[id] else { return false }
                return record.parent == nil && record.section != Self.pinnedSection
            }
            let stamps = Self.roomOps(moving: entering, into: Self.pinnedSection, room: room, records: records)
            if !stamps.isEmpty { return send(ops: [["op": "pin", "items": items]] + stamps, title: title) }
        }
        send(.pin(items, key: Self.newKey()), title: title) { remote, key, _ in try await remote.pin(items, key: key) }
    }

    /// Unpin: workspaces move to the top of their own machine section; groups return to their previous place.
    public func unpin(_ items: [String], title: String) {
        guard !items.isEmpty else { return } // nothing placed yet to move (an adopt is on the way)
        send(.unpin(items, key: Self.newKey()), title: title) { remote, key, _ in try await remote.unpin(items, key: key) }
    }

    /// Archive (`archived` true): each item moves to the end of its own list (its group, or its
    /// section's top level) and draws dimmed. Unarchive puts it back where it was archived from
    /// (plans/cmux-next/archiving-DESIGN.md). One undo step titled `title`. Throws the reducer's
    /// refusal (a provider-owned section, an unknown item), so the CLI and MCP get it too.
    public func setArchived(_ items: [String], archived: Bool, title: String) throws(SidebarDocSendRefusal) {
        guard !items.isEmpty else { return } // nothing placed yet (an adopt is on the way)
        try sendChecked(ops: [["op": archived ? "archive" : "unarchive", "items": items]], title: title)
    }

    /// Folds or opens `group` in the document (the owner of record; other clients follow it). The
    /// sidebar already shows the fold (it is view state the window applies at once): this sends one
    /// `group.update` with the value, not a toggle, so fast clicks each send what they show, and it
    /// rebuilds no row, now or at the echo. `refused` runs when the daemon or the mirror refuses it, never for silence.
    public func setGroupCollapsed(_ group: String, _ collapsed: Bool, refused: @escaping @MainActor () -> Void) {
        let ops: [[String: Any]] = [["op": "group.update", "id": Self.item(group: GroupID(group), in: records), "patch": ["collapsed": collapsed]]]
        guard let data = try? JSONSerialization.data(withJSONObject: ops) else { return refused() }
        let intent = SidebarMirrorIntent.apply(data, key: Self.newKey())
        folds.sent(intent.idempotencyKey, group: group, collapsed: collapsed, refused: refused)
        do {
            try submit(intent, title: Self.moveTitle, undoable: false, redraws: false) { remote, key, stamped in
                try await remote.apply(ops: stamped ?? data, key: key)
            }
        } catch {
            // Refused at once (the document is not active, or the mirror refuses it): say why, as a later refusal does (#26382).
            folds.refused(intent.idempotencyKey) // runs `refused`
            showIfPerson(error)
        }
    }

    /// Sends reducer ops (`[{op: ...}]`, JSON objects) as one `sidebar.apply`:
    /// group edits, adopt-then-move. `undoable` false (a collapse) puts no undo step.
    public func send(ops: [[String: Any]], title: String, undoable: Bool = true) {
        guard !ops.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ops) else { return }
        send(.apply(data, key: Self.newKey()), title: title, undoable: undoable) { remote, key, stamped in try await remote.apply(ops: stamped ?? data, key: key) }
    }

    /// Applies ops the daemon returned as an inverse (undo, then redo).
    private func apply(_ ops: Data, title: String) {
        send(.apply(ops, key: Self.newKey()), title: title) { remote, key, stamped in try await remote.apply(ops: stamped ?? ops, key: key) }
    }

    /// Like `send(ops:title:undoable:)`, but a change refused at once (the
    /// document is not active, or the mirror's reducer refuses it) throws
    /// its message instead of showing it, so an automation caller gets the
    /// error. A later daemon refusal still shows in the refusal HUD.
    public func sendChecked(ops: [[String: Any]], title: String, undoable: Bool = true) throws(SidebarDocSendRefusal) {
        guard !ops.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ops) else { return }
        try submit(.apply(data, key: Self.newKey()), title: title, undoable: undoable) { remote, key, stamped in
            try await remote.apply(ops: stamped ?? data, key: key)
        }
    }

    private func send(_ intent: SidebarMirrorIntent, title: String, undoable: Bool = true,
                      _ body: @escaping @MainActor (any SidebarDocRemote, String, Data?) async throws -> SidebarDocReply) {
        do {
            try submit(intent, title: title, undoable: undoable, body)
        } catch {
            if let origin = undoOrigin { onUndoRefused(origin) }
            showIfPerson(error)
        }
    }

    /// A change refused at once: logged, and shown when the person made it (``refuse(_:origin:key:detail:)``).
    private func showIfPerson(_ error: SidebarDocSendRefusal) {
        let origin = changeOrigin
        Self.logger.error("sidebar change refused at once: \(error.code, privacy: .public) (\(origin.rawValue, privacy: .public))")
        if origin == .person { onRefused(error.message) }
    }

    /// Applies `intent` to the mirror and sends it; throws (after telling every list) when it is refused at once.
    /// `redraws` false (a fold): the rows the mirror orders do not change, so no rebuild follows the intent.
    private func submit(_ intent: SidebarMirrorIntent, title: String, undoable: Bool, redraws: Bool = true,
                        _ body: @escaping @MainActor (any SidebarDocRemote, String, Data?) async throws -> SidebarDocReply) throws(SidebarDocSendRefusal) {
        lastIntentKey = intent.idempotencyKey
        func refused(_ code: String) -> SidebarDocSendRefusal {
            NotificationCenter.default.post(name: Self.refusedNotification, object: self, userInfo: ["key": intent.idempotencyKey])
            return SidebarDocSendRefusal(code: code)
        }
        guard isActive, let remote else { throw refused("unavailable") }
        let stamped: Data?
        do {
            stamped = try mirror.apply(intent: intent)
        } catch {
            throw refused(SidebarDocStrings.code(error))
        }
        // Who made it, read now: the reply comes in a task that no longer runs inside the action run.
        let changeOrigin = changeOrigin
        if let chief = SidebarPendingChief(ops: intent.ops) { pendingChief.append((intent.idempotencyKey, chief)) }
        let key = intent.idempotencyKey
        if pendingRecords.add(key: key, ops: stamped ?? intent.ops, records: shownRecords), redraws, var current = shown,
           current.applyGroupUpdates(pendingRecords.groupUpdates(for: key, in: shownRecords)) { shown = current }
        if redraws { bump() }; placements.intent(key, ops: stamped ?? intent.ops, records: records, ask: drawnRefs)
        // An undo's or redo's inverse fills the step the undo put; a user's change puts its own step now (cx-kpicb).
        let keeps = undoable && undoOrigin == nil && changeOrigin == .person && keptChanges.keeps(intent) // their own move, pin or unpin
        ask(intent, stamped, remote, title, undoable, redraws, changeOrigin, undoOrigin ?? (undoable ? onUndoPending(title) : nil), keeps: keeps, body)
    }

    /// Sends a submitted change under its key and settles its pending intent. `again`: a kept change, asked after a load.
    private func ask(_ intent: SidebarMirrorIntent, _ stamped: Data?, _ remote: any SidebarDocRemote, _ title: String, _ undoable: Bool, _ redraws: Bool,
                     _ changeOrigin: SidebarDocChangeOrigin, _ origin: AnyObject?, keeps: Bool, again: Bool = false, _ body: @escaping SidebarDocAsk) {
        let key = intent.idempotencyKey; inFlight += 1
        // task-owner: one sidebar mutation; settles its pending intent
        Task { [weak self] in
            defer { self?.answered() }
            // wakeup-allow: bounded retry only after an awaited remote call; this is not polling.
            // Each ask either returns or, unanswered before the last one, asks again: at most `unsettledAsks` sends.
            // A failure that is no refusal (a decode or protocol error) is asked once more, quietly, before it shows.
            var failedOnce = false
            for asked in 1...Self.unsettledAsks {
                do {
                    let reply = try await body(remote, key, stamped)
                    guard let self else { return }
                    // Answered only after an unanswered ask: the daemon replays a committed change without a new
                    // echo, and the first echo may have gone to a closed connection. The next load settles the key.
                    if asked > 1 || again { self.settleByLoad(key) }
                    self.folds.answered(key); self.keptChanges.ended(key); self.pendingRecords.noteReplied(key)
                    if reply.hasInverse, let revision = reply.revision { self.answeredKeys[key] = revision }
                    if reply.hasInverse, let revision = reply.revision, self.pendingChief.contains(where: { $0.key == key }) {
                        self.answeredChief[key] = revision
                    }
                    // A no-op change echoes no batch: its intent must not stay pending.
                    if !reply.hasInverse {
                        self.drop(key, redraws: redraws)
                        NotificationCenter.default.post(name: Self.settledNotification, object: self, userInfo: ["key": key])
                    }
                    if undoable, reply.hasInverse {
                        let inverse = reply.inverse
                        self.onUndoable(title, origin) { [weak self] in self?.apply(inverse, title: title) }
                    } else if let origin {
                        self.onUndoRefused(origin)
                    }
                    return
                } catch is SidebarDocUnsettled where asked < Self.unsettledAsks {
                    // No reply (a timeout under load, a lost connection): the daemon may have applied the change, and
                    // its echo may still come. The intent stays pending, so the rows keep the optimistic look; the
                    // same key asks again and the daemon replays a committed change (cx-ml98q: a timed-out drop flew
                    // back to its source, then the late echo moved it again).
                    continue
                } catch where !(error is SidebarMirror.Refusal) && !(error is SidebarDocUnsettled) && !failedOnce
                    && asked < Self.unsettledAsks {
                    // Same key: a change the daemon did commit is replayed, not applied twice.
                    failedOnce = true
                    Self.logger.notice("sidebar change \(key, privacy: .public) failed, asking once more: \(String(describing: error), privacy: .public)")
                    continue
                } catch {
                    guard let self else { return }
                    if let origin { self.onUndoRefused(origin) }
                    if error is SidebarDocUnsettled {
                        // Never answered: the daemon may have the change. The rows keep the optimistic look until the next load
                        // shows the document (the change stays, or the rows spring back once). A fold and the person's own move, pin
                        // or unpin keep it past that load, which sends them again, and say nothing here (`SidebarDocFolds`, `SidebarDocKept`).
                        let fold = self.folds.unanswered(key), stays = !fold && self.keptChanges.unanswered(key, keeps: keeps) { [weak self] in
                            self?.ask(intent, stamped, remote, title, undoable, redraws, changeOrigin, nil, keeps: true, again: true, body)
                        }
                        if stays { self.refresh() } else { self.settleByLoad(key) }
                        if !fold, !stays { self.tell("no_answer", origin: changeOrigin, key: key, detail: title, ops: intent.ops) }
                        return
                    }
                    // The daemon refused it (or it failed twice): no batch will echo the key. The rows spring back
                    // once, in the same redraw as the notice.
                    self.folds.refused(key); self.keptChanges.ended(key)
                    self.drop(key)
                    self.refuse(SidebarDocStrings.code(error), origin: changeOrigin, key: key, detail: "\(title): \(error)", ops: intent.ops)
                    return
                }
            }
        }
    }

    /// How many times one change is sent under its key before an unanswered change counts as refused.
    private static let unsettledAsks = 4
    /// How many times the first load is asked for before it waits for the next connection change.
    static let firstLoadAsks = 30

    /// `key`'s outcome is not known from a reply: the next document load settles it (now, or after a reconnect).
    private func settleByLoad(_ key: String) {
        unanswered.insert(key)
        refresh()
    }

    private func drop(_ key: String, redraws: Bool = true) {
        let dropped = Set(mirror.reject(key)).union([key])
        settlePendingChief(dropped)
        if dropped.reduce(false, { pendingRecords.remove($1) || $0 }) || redraws { bump() }; placements.settle(dropped, ask: drawnRefs)
    }

    private func bump() { version &+= 1 }

    static func newKey() -> String { "sidebar-" + UUID().uuidString.lowercased() }
}

/// A change refused before it was sent: the reducer's code (or `unavailable`, `failed`) and the text the refusal
/// HUD shows for it.
public nonisolated struct SidebarDocSendRefusal: Error, Hashable, Sendable {
    public var code: String

    public init(code: String) { self.code = code }

    public var message: String { SidebarDocStrings.refused(code) }
}
