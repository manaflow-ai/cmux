import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation
public import Observation
import os

public enum DaemonConnectionState: Sendable, Equatable {
    case connecting
    case connected(DaemonIdentity)
    case disconnected(String)
    case failed(String)
}

/// The app's read-only mirror of the daemon tree (plans/cmux-next/architecture.md
/// sections 1-2). Records are fine-grained @Observable classes with stable
/// identity, patched in place from deltas; views observe the smallest record
/// they render. Events arrive decoded off the main actor and are applied in
/// batches at most once per frame (`run(connection:scheduler:)`).
@Observable @MainActor
public final class DaemonStore: StateResourceQueries {
    /// The workspaces in daemon order. While the intent overlay is lifted, writes are held and the lift publishes
    /// only the net change, once (`DaemonStore+OverlayPublication.swift`).
    public internal(set) var workspaces: [WorkspaceModel] {
        get {
            workspaceListReads &+= 1
            access(keyPath: \.workspaces)
            return workspaceList
        }
        set {
            snapshotMemo.dropStaleList(comparing: newValue)
            guard listBeforeLift == nil else { workspaceList = newValue; return }
            let old = workspaceList
            withMutation(keyPath: \.workspaces) { workspaceList = newValue }
            adoptUnread(from: old)
        }
    }
    @ObservationIgnored var workspaceList: [WorkspaceModel] = []
    @ObservationIgnored public internal(set) var workspaceListReads = 0 // tests: one read per daemon a pass (68046daecf)
    /// The list when the overlay lifted (writes held until it is back); nil otherwise.
    @ObservationIgnored var listBeforeLift: [WorkspaceModel]?
    public internal(set) var groups: [WorkspaceGroupModel] = []
    /// Tabs the unread count read, one by one (tests: an observer of the badge reads no tab).
    @ObservationIgnored public internal(set) var unreadTabReads = 0
    /// Workspaces whose unread contribution the store added or took out of ``unreadTotals``: what changed in the list,
    /// never the whole list (tests: a Cmd-N among 5,000 workspaces visits one).
    @ObservationIgnored public internal(set) var unreadWorkspaceVisits = 0
    /// The unread counts of all workspaces (``UnreadTotals``), summed from each workspace's own
    /// count when one changes and assigned only when the sum changes: an observer of the badge
    /// observes this one value, never the tabs.
    public internal(set) var unreadTotals = UnreadTotals()
    /// Rooms in order (`profiles-v1`, home session only; the wire calls
    /// them profiles). Empty on a daemon without personal state.
    public internal(set) var profiles: [ProfileModel] = []
    /// The rest of the home session's personal state (`PersonalStore`).
    public internal(set) var personal = PersonalStore()
    public internal(set) var savedTabGroups: [SavedTabGroupModel] = []
    /// The open groups of `savedTabGroups` (`TabGroupModel.isSaved`).
    @ObservationIgnored var savedOpenGroups: Set<TabGroupID> = []
    /// Sidebar flattening, recomputed only when order, membership, or groups change.
    public internal(set) var sidebarSections: [SidebarSection] = []
    public internal(set) var connectionState: DaemonConnectionState = .connecting { didSet { dropGrace.note(oldValue, connectionState); noteConnected() } }
    public let dropGrace = DaemonDropGrace()
    /// Counts connection changes (connected, disconnected, shut down), so a
    /// reader can tell facts seen on an earlier connection from this one
    /// even when it missed the states in between.
    @ObservationIgnored public internal(set) var connectionEpoch = 0
    /// The identity of the last daemon that completed a handshake. Kept
    /// through a disconnect; replaced on every (re)connect, whose daemon may
    /// be a different generation or build with different capabilities.
    public internal(set) var identity: DaemonIdentity? { didSet { sequenceFacts &+= 1 } }
    /// Whether ``connectionState`` is `.connected`, as one flag: a per-machine liveness read
    /// (``DaemonService/isLive``) copies no ``DaemonIdentity`` (Settings' runner watch copied one per machine per pass).
    public private(set) var isConnected = false
    public internal(set) var generation: DaemonGeneration?
    public internal(set) var registryID: String?
    public internal(set) var workspaceRevision: UInt64 = 0
    /// Bumped once per apply (batch, snapshot, intent) that changed which
    /// tabs the tree lists, their panes or their order: one read for an
    /// observer that follows every tab list, instead of a walk of every pane.
    public private(set) var tabListRevision: UInt64 = 0
    /// Bumped once per apply (batch, snapshot, intent) that changed which panes the tree lists, or the screen or
    /// the workspace of one. A tab that comes, goes or moves does not move it, and neither does a snapshot that
    /// applies a workspace again as it was (``tabListRevision`` moves for both). Not observed: its reader compares
    /// two values.
    @ObservationIgnored public private(set) var paneListRevision: UInt64 = 0
    /// Lookups of one tab whose readers the store woke since creation (tests: an apply wakes what it changed).
    @ObservationIgnored public private(set) var tabLookupsWoken = 0
    /// Tabs a pending close only hides while the daemon's read decides (``holdTabs(_:)``); the live tree still lists them.
    @ObservationIgnored var heldTabIDs: Set<String> = []
    public let session = SessionStateStore()
    /// Recent notifications, newest last (bounded).
    public internal(set) var notifications: [DaemonNotification] = []
    /// What the sidebar shows of a tab's unread notification
    /// (`notificationText(for:)`): each live notification's text by id, and
    /// the ledger's newest unread text by surface, seeded at connect.
    /// Each observed one key at a time (`ObservedMap`): a sidebar row reads its own tab's text, so a notification
    /// posted to another workspace maps no other row again (TYPING UNDER LOAD F6: every row with an unread tab
    /// re-mapped on every `notify`).
    @ObservationIgnored let notificationTexts = ObservedMap<NotificationID, String>()
    @ObservationIgnored let ledgerNotificationTexts = ObservedMap<SurfaceID, String>()
    /// True once the first snapshot is applied.
    public internal(set) var isLoaded = false { didSet { sequenceFacts &+= 1 } }
    /// True while the tree is the daemon's launch snapshot (drawn before
    /// connecting) and no live snapshot has replaced it yet.
    public internal(set) var isProvisional = false
    /// The highest event sequence the tree reflects: advanced after a batch
    /// applies without needing a resync. A snapshot can cover consumed tree events,
    /// but cannot acknowledge session events still waiting in the inbox or pump. Readers compare it with
    /// `DaemonConnection.eventSequence()` taken after a write (read-your-writes
    /// without refetching the tree).
    public internal(set) var appliedSequence: UInt64 = 0 { didSet { sequenceFacts &+= 1 } }
    /// Counts writes of ``appliedSequence``, ``isLoaded`` and ``identity``: a reader that must hear any of the three
    /// move on every machine (the control publisher's sequences) observes this one value per store, not three
    /// (176 machines in Leo's NIGHTLY, 2026-11-29: the re-arm copied every store's identity on the main thread).
    public private(set) var sequenceFacts: UInt64 = 0
    /// Client transaction ids the daemon echoed, newest last (bounded).
    public internal(set) var confirmedTransactions: [ClientTransactionID] = []
    /// Called once per echoed transaction id, on the main actor.
    @ObservationIgnored public var onTransactionConfirmed: ((ClientTransactionID) -> Void)?
    /// `whenApplied` callbacks waiting for their transaction's echo.
    @ObservationIgnored var appliedWaiters: [AppliedWaiter] = []
    /// ``whenLoaded(_:)`` work waiting for the first live snapshot.
    @ObservationIgnored var loadedWaiters: [@MainActor () -> Void] = []
    /// A disconnect was applied: every waiter runs at the next flush.
    @ObservationIgnored var drainAppliedWaiters = false
    struct AppliedWaiter {
        var transaction: ClientTransactionID
        var sequence: UInt64?
        var body: @MainActor () -> Void
    }
    /// Called on the main actor, synchronously, once the set of loaded
    /// workspaces changed (one joined or left, or a provisional one was
    /// confirmed): right after the event batch, snapshot, or intent that
    /// changed it, before any observer or frame runs. The App keeps window
    /// membership in step here, so a window never shows after its last
    /// workspace is gone. A move, a group change or a change to one
    /// workspace keeps the set and never calls it: the App's membership pass
    /// visits every workspace, and the sidebar churn ran it per change.
    @ObservationIgnored public var onWorkspaceListChanged: (() -> Void)?
    /// Runs when the connection drops or the daemon shuts down (before any reconnect).
    @ObservationIgnored public var onDisconnected: (@MainActor () -> Void)?
    /// Runs after each handshake of a new connection: the first, and every reconnect.
    @ObservationIgnored public var onConnected: (@MainActor () -> Void)?
    /// Bookmark and conversation events (not in the tree snapshot), on the main actor.
    @ObservationIgnored public let sideEvents = DaemonSideEvents()
    /// The workspace set (`listID`s) last reported to `onWorkspaceListChanged`.
    @ObservationIgnored var notifiedWorkspaceList: Set<String>?
    /// Bumped by every sidebar flattening (`recomputeSidebar`, which every
    /// structural change runs): while it stays, the workspace set is the one
    /// last checked, so `workspaceListMayHaveChanged` skips its O(n) set
    /// build (status ticks apply batches several hundred times a second).
    @ObservationIgnored var listGeneration: UInt64 = 0
    @ObservationIgnored var checkedListGeneration: UInt64?
    /// Workspaces `recomputeSidebar` walked (tests: its work per flattening is one walk of the list, not one per group).
    @ObservationIgnored public internal(set) var sidebarWorkspaceVisits = 0
    /// Nesting of batch applies; the hook runs when the outermost ends.
    @ObservationIgnored var applyDepth = 0
    @ObservationIgnored let updateCycles = UpdateCycleDetector(owner: "DaemonStore.apply")
    @ObservationIgnored public var transactionLimit = 64
    @ObservationIgnored public var notificationLimit = 200

    /// O(1) lookups kept in step with the records (StoreIndex.swift).
    @ObservationIgnored var index = StoreIndex()
    var tabsBySurface: [SurfaceID: TabModel] { index.tabsBySurface }
    var panesByHandle: [PaneID: PaneModel] { index.panesByHandle }
    var screensByHandle: [ScreenID: ScreenModel] { index.screensByHandle }
    var workspacesByKey: [WorkspaceKey: WorkspaceModel] { index.workspacesByKey }
    var tabGroupsByID: [TabGroupID: TabGroupModel] { index.tabGroupsByID }
    @ObservationIgnored public internal(set) var agents = AgentRoster()
    /// Presence that arrived before its tab was indexed (an agent hook right after its terminal is
    /// created, a restored session, a hook replayed on reconnect). No snapshot carries presence, so
    /// the tab takes it from here when it is indexed (`prime`). Live-only like the tabs': a clear
    /// drops it (`clearPresence`), and it holds at most ``heldPresenceLimit`` surfaces.
    @ObservationIgnored var heldPresence: [SurfaceID: AgentPresence] = [:]
    /// The most surfaces whose presence is held for a tab not indexed yet.
    static let heldPresenceLimit = 256
    var heldPresenceCount: Int { heldPresence.count }
    @ObservationIgnored var directories = TerminalDirectories()
    /// Pending typed intents shown on top of the confirmed mirror
    /// (DaemonStore+Intents.swift).
    @ObservationIgnored var intentLog = IntentLog()
    /// The open script-batch stage, if any (DaemonStore+Stage.swift).
    @ObservationIgnored var stage: StoreStage?
    /// Read-your-writes waits by sequence, counted (``beginAppliedWait(_:)``): a stage holds no event
    /// one of them needs.
    @ObservationIgnored var sequenceWaits: [UInt64: Int] = [:]
    /// The one model of each pending split's provisional pane, by public pane id: every overlay
    /// restore shows it, and the daemon's pane takes it over in place (`confirmedPane`).
    @ObservationIgnored var provisionalPanes: [String: PaneModel] = [:]
    /// Stand-in pane handles a pending create names as its target (a New Column or split pressed on
    /// a create still in flight, a Ctrl-` on Cmd-N's pane), by handle: what made the stand-in, by
    /// which the daemon's pane that takes it over is found (``daemonHandle(showing:)``).
    @ObservationIgnored var standInTargets: [PaneID: StandInOrigin] = [:]
    /// Creates waiting for the daemon's pane of a stand-in whose own create is in flight
    /// (``daemonTarget(_:)``), resumed by the reconcile that resolves them.
    @ObservationIgnored var standInWaits: [StandInWait] = []
    /// True while daemon state applies to the confirmed records (the
    /// intent overlay is undone).
    @ObservationIgnored var overlayLifted = false
    /// The overlay moved a workspace or changed its group since the last
    /// sidebar flattening.
    @ObservationIgnored var sidebarNeedsRecompute = false
    /// Called once per intent when it leaves the log (main actor), after the visible state is complete again.
    @ObservationIgnored public var onIntentSettled: ((ClientTransactionID, IntentSettlement) -> Void)?
    /// Settlements of the current lift, reported when it ends.
    @ObservationIgnored var intentSettlements: [(ClientTransactionID, IntentSettlement)] = []
    /// Mirror single-writer violations found by the debug-build check (DaemonStore+MirrorCheck.swift), newest last (bounded).
    @ObservationIgnored public internal(set) var mirrorViolations: [String] = []
    /// Called on the main actor for each new mirror violation.
    @ObservationIgnored public var onMirrorViolation: ((String) -> Void)?
    /// A create intent's tab arrived with its transaction echo: (provisional tab id, created tab).
    @ObservationIgnored public var onTabCreated: ((String, TabModel) -> Void)?
    /// Same, for a page tab's create intent (`page-tabs-v1`); agent tabs own `onTabCreated`.
    @ObservationIgnored public var onPageTabCreated: ((String, TabModel) -> Void)?
    /// The layout as the last allowed writer left it (debug builds).
    @ObservationIgnored var mirrorFingerprint: Int?
    @ObservationIgnored var mirrorFingerprintTakenAt: ContinuousClock.Instant?
    #if DEBUG
    /// Open ``withMirrorCheckSuspended(_:)`` scopes (tests that time applies; debug builds only).
    @ObservationIgnored var mirrorCheckSuspensions = 0
    #endif
    /// Events at or below this sequence are superseded by the last snapshot.
    @ObservationIgnored var snapshotBarrier: UInt64 = 0
    /// The last live snapshot per workspace and what changed since (``SnapshotMemo``): the next
    /// snapshot applies only the workspaces that differ.
    @ObservationIgnored var snapshotMemo = SnapshotMemo()
    /// Workspace snapshots the main actor compared or keyed for ``snapshotMemo`` since creation
    /// (tests: a live resync with its off-main ``SnapshotDiff`` walks none).
    @ObservationIgnored var snapshotWorkspacesWalkedOnMain = 0
    /// Confirmed workspace records an incremental apply walked to rebuild the list (none when no workspace moved).
    @ObservationIgnored var workspaceListWalkedOnMain = 0
    /// Set while `run(connection:scheduler:)` drives the store.
    @ObservationIgnored var driver: StoreDriver?
    /// Test seam (nil in the app): while it returns true for the buffered events, `drain` leaves them
    /// buffered and asks for no frame, as a daemon whose events arrive late; ``releaseHeldEvents()``
    /// applies them. A test holds one report this way to order it after an app step deterministically.
    @ObservationIgnored public var eventHold: (@MainActor ([DaemonEventEnvelope]) -> Bool)?
    @ObservationIgnored var isResyncing = false
    /// The `list-personal` refetch a `personal-changed` asks for (`refetchPersonal`).
    @ObservationIgnored var personalRefetch = PersonalRefetch()
    /// `refresh()` callers waiting for a snapshot requested after their call.
    @ObservationIgnored var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    /// Spacing and budget of failed-snapshot retries; reset by the next applied one.
    @ObservationIgnored var resyncPacer = RetryPacer(.resync)
    /// The pending retry of a failed snapshot (cancelled when the driver ends).
    @ObservationIgnored var resyncRetry: DemandTimer?
    /// The retry budget ran out: the next daemon event resyncs. Observed: a read-your-writes wait
    /// (``appliedThrough(_:since:)``) ends on it rather than wait for an event that may never come.
    var needsResync = false
    /// Clock of the retry spacing (tests inject one that does not wait).
    @ObservationIgnored public var resyncClock: any Clock<Duration> = ContinuousClock()
    @ObservationIgnored let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "daemon.store")
    /// Where each rolled-back intent is recorded (``SlowRequestLog``); nil: nowhere. The local service sets it.
    @ObservationIgnored public var slowRequestLog: SlowRequestLog?

    /// Tab ids of the first snapshot of the current connection: tabs the
    /// connection found already there (page history skips their reload).
    @ObservationIgnored public private(set) var restoredTabIDs: Set<String> = []
    @ObservationIgnored var restoredEpoch: Int?
    /// The connection epoch of the last live snapshot applied: it changes once
    /// per connection, when that connection's first tree lands. Observers that
    /// must look at every workspace once per connection key off it.
    public internal(set) var liveTreeEpoch: Int?
    /// Bumped each time the set of loaded workspaces changes (one joined or
    /// left, or a provisional one was confirmed), never for a move or a
    /// change to one workspace: observers that track membership read it
    /// instead of `workspaces`, whose order every move changes.
    public internal(set) var workspaceSetRevision: UInt64 = 0
    /// This Mac's former `install:<id>` hosts (its other Cloud backends' ids, #35284) -> its current one,
    /// set on this Mac's own daemon's store only: a tab this tree saved under one reads as this Mac's
    /// (``TabModel/agentSession``) at every check, where a host is compared exactly (#36015's `listedHere`
    /// rule). Every other store has none, so another machine's listing keeps the host it saved.
    @ObservationIgnored public var formerLocalHosts: [String: String] = [:] {
        didSet {
            guard formerLocalHosts != oldValue else { return }
            for tab in index.tabsBySurface.values where tab.formerLocalHosts != formerLocalHosts { tab.formerLocalHosts = formerLocalHosts }
        }
    }

    public init() {}

    // MARK: Lookup (O(1))

    public func workspace(key: WorkspaceKey) -> WorkspaceModel? { index.workspacesByKey[key] }
    public func workspace(handle: WorkspaceHandle) -> WorkspaceModel? { index.workspacesByHandle[handle] }
    public func screen(_ handle: ScreenID) -> ScreenModel? { index.screensByHandle[handle] }
    public func pane(_ handle: PaneID) -> PaneModel? { index.panesByHandle[handle] }
    public func tab(surface: SurfaceID) -> TabModel? { index.tabsBySurface[surface] }
    /// The tabs that show acpmux session `session` (agent chat tabs), from the index in O(those tabs):
    /// a turn end reads them, never every tab. Reads no observed state (a hot path, like `tab(surface:)`).
    public func tabs(agentSession session: String) -> [TabModel] { index.tabs(agentSession: session) }
    /// The current tab records, invalidated only when the tab/pane topology
    /// changes. Callers that need to inspect every tab without observing row
    /// status should use this instead of walking ``workspaces``.
    public var liveTabs: [TabModel] {
        _ = tabListRevision
        return Array(index.tabsByID.values)
    }
    /// The shell's reported folder (OSC 7); a remote terminal's is never a local cwd.
    public func noteTerminalDirectory(_ directory: String?, surface: SurfaceID) {
        guard let tab = index.tabsBySurface[surface], tab.kind != .remoteTerminal else { return }
        tab.setObservedCwd(directories.note(directory, surface: surface))
    }
    // The lookups below read their own tab's cell first (StoreIndex+TabWaits.swift), so a tracked caller (a wait
    // for a tab to appear or move) hears that tab come, go or change pane, and no other tab's change;
    // `tab(surface:)` (hot paths) reads nothing (a wait by surface reads `tabListRevision` itself, as
    // AppServices.locateTab does).
    public func tab(terminal: TerminalID) -> TabModel? {
        index.tabWaits.read(.terminal(terminal))
        return index.tabsByTerminal[terminal]
    }
    /// The tab of a public terminal id (`term_…`, `CMUX_TUI_TERMINAL_ID`).
    public func tab(terminalResource id: ResourceID) -> TabModel? {
        index.tabWaits.read(.terminalResource(id))
        return index.tabsByTerminalResource[id]
    }
    /// The tab with durable id `id` (`TabModel.id`).
    public func tab(id: String) -> TabModel? {
        index.tabWaits.read(.id(id))
        return index.tabsByID[id]
    }
    /// The tab with durable id or tab resource id `id` (a tab first seen
    /// without a `tab_` resource id keeps its first id; links name it by
    /// the resource id).
    public func tab(idOrResource id: String) -> TabModel? {
        index.tabWaits.read(.id(id))
        index.tabWaits.read(.resource(ResourceID(rawValue: id)))
        return index.tabsByID[id] ?? index.tabsByResource[ResourceID(rawValue: id)]
    }
    /// The pane with public id or pane resource id `id`, in O(1) from the index. A miss reads
    /// `tabListRevision`, so a tracked caller hears a pane come.
    public func pane(idOrResource id: String) -> PaneModel? {
        if let pane = index.panesByResource[ResourceID(rawValue: id)] ?? index.pane(id: id) { return pane }
        _ = tabListRevision
        return nil
    }
    /// The screen with `ScreenModel.id` `id`, in O(1) from the index. It reads `workspaces` first,
    /// as ``workspace(id:)`` does.
    public func screen(id: String) -> ScreenModel? {
        _ = workspaces
        return index.screensByID[id]
    }
    /// The screen with `ScreenModel.id` or screen resource id `id`.
    public func screen(idOrResource id: String) -> ScreenModel? {
        screen(id: id) ?? index.screensByResource[ResourceID(rawValue: id)]
    }
    /// The workspace whose tree holds this very `screen` (by identity), from the index's parents.
    public func workspace(holding screen: ScreenModel) -> WorkspaceModel? {
        _ = workspaces
        return index.workspace(holding: screen)
    }
    /// The workspace and screen whose tree holds this very `pane` (by identity), from the index's
    /// parents; nil when this store does not hold it.
    public func location(of pane: PaneModel) -> (workspace: WorkspaceModel, screen: ScreenModel)? {
        _ = workspaces
        guard let screen = index.screen(holding: pane), let workspace = index.workspace(holding: screen) else { return nil }
        return (workspace, screen)
    }
    public func tabGroup(_ id: TabGroupID) -> TabGroupModel? { index.tabGroupsByID[id] }
    public func group(_ id: WorkspaceGroupID) -> WorkspaceGroupModel? { groups.first { $0.id == id } }
    public func profile(_ id: ProfileID) -> ProfileModel? { profiles.first { $0.id == id } }

    /// The workspace whose screens hold pane `handle`. It reads
    /// `workspaces` first, so a tracked caller still hears a workspace come or go.
    public func workspace(containing handle: PaneID) -> WorkspaceModel? {
        _ = workspaces
        return index.panesByHandle[handle].flatMap(index.screen(holding:)).flatMap(index.workspace(holding:))
    }

    /// The screen holding pane `handle`.
    public func screen(containing handle: PaneID) -> ScreenModel? {
        index.panesByHandle[handle].flatMap(index.screen(holding:))
    }

    /// The pane currently holding `surface`.
    public func pane(containing surface: SurfaceID) -> PaneModel? {
        index.tabWaits.read(.surface(surface))
        return index.tabsBySurface[surface].flatMap(index.pane(holding:))
    }

    /// The pane holding `tab` (by identity).
    public func pane(holding tab: TabModel) -> PaneModel? {
        index.tabWaits.read(.surface(tab.surface))
        return index.pane(holding: tab)
    }

    /// The workspace that shows tab `id`: the workspace of the pane holding its surface.
    public func workspace(holdingTab id: String) -> WorkspaceModel? {
        tab(id: id).flatMap { pane(containing: $0.surface) }.flatMap { workspace(containing: $0.handle) }
    }

    /// Every tab of the workspace that holds tab `id`, in screen and pane order; nil when no workspace lists it.
    public func tabs(inWorkspaceHolding id: String) -> [TabModel]? {
        workspace(holdingTab: id)?.allTabs
    }

    // MARK: Snapshot

    /// Replaces the confirmed tree, reusing records by durable identity,
    /// then shows the pending intents on it again.
    public func apply(snapshot tree: DaemonTree) {
        apply(snapshot: tree, diff: nil)
    }

    /// ``apply(snapshot:)`` with the workspaces that differ from the last applied snapshot already
    /// found (``SnapshotDiff``, computed off the main thread by the resync); nil or a diff of an
    /// older memo compares here. Only the changed, new and removed workspaces, and those an event
    /// touched since, are applied, indexed and laid; a snapshot the memo cannot vouch for
    /// (``incrementalDiff(_:diff:)``) applies in full.
    func apply(snapshot tree: DaemonTree, diff: SnapshotDiff?) {
        // A snapshot holds everything the daemon did: a staged batch shows first (every joined batch's
        // part), then the snapshot.
        stage?.commitAll()
        withOverlayLifted(snapshot: true) {
            if let diff = incrementalDiff(tree, diff: diff) {
                applyTreeIncrementally(tree, touching: touchedWorkspaces(diff), diff: diff)
                advanceSnapshotMemo(tree, applying: diff)
            } else {
                applyTree(tree)
                rebuildIndex()
                recordSnapshotMemo(tree)
            }
            if isProvisional { isProvisional = false }
            if !isLoaded {
                isLoaded = true
                DaemonLaunchTimings.shared.mark("daemon.first_tree_applied")
            }
            if liveTreeEpoch != connectionEpoch { liveTreeEpoch = connectionEpoch }
            if restoredEpoch != connectionEpoch {
                restoredEpoch = connectionEpoch
                restoredTabIDs = currentTabIDs
            }
            SnapshotCreations.note(in: self)
        }
        workspaceListMayHaveChanged()
        runAppliedWaiters(nil, snapshot: true)
        if !loadedWaiters.isEmpty { let waiting = loadedWaiters; loadedWaiters.removeAll(); for body in waiting { body() } }
    }

    /// Runs `body` in the main-actor turn that applies the first live snapshot (``isLoaded``), after the
    /// snapshot's own waiters; at once when one already applied. An `ObservationStream` on `isLoaded`
    /// resumes in a later main-queue job instead, behind every job the launch queued before it: on a warm
    /// NIGHTLY launch the window restore that shows the terminal started 50.4 ms after the tree applied
    /// (hq step 2510611e50d84481264d625c: `daemon.first_tree_applied` 670.7, `window.restore_wait_end` 721.1).
    public func whenLoaded(_ body: @escaping @MainActor () -> Void) {
        if isLoaded { body() } else { loadedWaiters.append(body) }
    }

    /// The tree a snapshot applied up to `barrier` holds every personal change at or below it; a
    /// later one is fetched now.
    func snapshotCoveredPersonal(through barrier: UInt64) {
        personalRefetch.covered(through: barrier)
        if personalRefetch.pending != nil { refetchPersonal() }
    }

    /// Shows the daemon's launch snapshot (`LaunchSnapshot`) before the
    /// first connection: the same models as a live snapshot, reused by
    /// durable identity when the live one arrives (so nothing is rebuilt
    /// when the layout did not change), but `isLoaded` stays false, so
    /// nothing that waits for the live tree (window restore, membership,
    /// workspace-list hooks) runs from it. Ignored once a live snapshot
    /// applied.
    public func applyProvisional(snapshot tree: DaemonTree) {
        guard !isLoaded else { return }
        withOverlayLifted {
            applyTree(tree)
            // A launch snapshot is not the live tree: the first live one applies in full.
            snapshotMemo.reset()
            isProvisional = true
            // Launch snapshot tabs are restored tabs (pages made from them reload).
            restoredTabIDs = currentTabIDs
            rebuildIndex()
        }
    }

    private var currentTabIDs: Set<String> {
        Set(workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.id))
    }

    private func applyTree(_ tree: DaemonTree) {
        directories.follow(tree.generation)
        if let value = tree.generation, generation != value { generation = value }
        if let value = tree.registryID, registryID != value { registryID = value }
        if workspaceRevision != tree.workspaceRevision { workspaceRevision = tree.workspaceRevision }
        if let reordered = reconcile(groups, with: tree.groups, id: \.id, make: WorkspaceGroupModel.init, update: { $0.update($1) }) {
            groups = reordered
        }
        applyPersonal(tree.personal)
        if let reordered = reconcile(savedTabGroups, with: tree.savedTabGroups, id: \.id, make: SavedTabGroupModel.init,
                                     update: { $0.update($1) }) {
            savedTabGroups = reordered
        }
        savedOpenGroups = Set(savedTabGroups.compactMap(\.openGroup))
        if let reordered = reconcile(workspaces, with: tree.workspaces, id: WorkspaceModel.identity, make: confirmedWorkspace,
                                     update: { $0.update($1) }) {
            workspaces = reordered
        }
    }

    /// Seeds agent state (`list-agents`), e.g. after connect.
    public func apply(agents: [AgentStatus]) {
        self.agents.seed(agents)
        for tab in tabsBySurface.values { tab.setAgent(self.agents.status(for: tab)) }
    }

    private func noteConnected() {
        let connected = if case .connected = connectionState { true } else { false }
        if isConnected != connected { isConnected = connected }
    }

    /// Records a completed handshake before its `.connected` event drains, so capability checks right after connect see this daemon.
    public func noteHandshake(_ identity: DaemonIdentity) {
        if self.identity != identity { self.identity = identity }
    }

    /// Marks the connection failed: no retry can fix it, or it outlived the startup deadline (`DaemonStartupState.showsFailure`).
    public func markFailed(_ message: String) {
        if connectionState != .failed(message) { connectionState = .failed(message) } // a retry's same failure notifies nobody
    }

    /// A remote machine's reconnect spent its timed retries and waits for an event only
    /// (`DaemonConnection.observeRetriesSpent`): its header reads offline, not connecting (HQ
    /// #4877 G4). Cleared by the next connect and by a new attempt.
    public private(set) var retriesSpent = false
    /// The reconnect parked while the store still read connected: its disconnect drains on a later
    /// frame, which then applies the mark (``DaemonConnectionChange``). Cleared by the next connect.
    private(set) var parkedBeforeDisconnect = false
    /// Connections the store applied (``DaemonConnectionChange/connected(_:_:)``).
    public private(set) var connects = 0
    /// The last connection the store applied: its connection and serial (``DaemonEventEnvelope``).
    private(set) var connectedSerial: (source: UUID, serial: UInt64)?

    /// `source` and `serial`: the connection and attempt that parked. A park from an attempt older
    /// than the last connection applied is stale (the link recovered before the delivery landed)
    /// and changes nothing, so it never marks the next disconnect offline.
    public func noteRetriesSpent(_ spent: Bool, source: UUID? = nil, serial: UInt64? = nil) {
        if spent, let source, let serial, let last = connectedSerial, last.source == source, last.serial > serial { return }
        if spent, case .connected = connectionState {
            parkedBeforeDisconnect = true
            return
        }
        if !spent { parkedBeforeDisconnect = false }
        if retriesSpent != spent { retriesSpent = spent }
    }

    /// The disconnect drained: a park noted before it applies now.
    func applyParkedBeforeDisconnect() {
        guard parkedBeforeDisconnect else { return }
        parkedBeforeDisconnect = false
        noteRetriesSpent(true)
    }

    func noteConnected(_ envelope: DaemonEventEnvelope? = nil) {
        connects += 1
        connectedSerial = envelope.flatMap { envelope in envelope.sourceID.map { ($0, envelope.connectionSerial) } }
        noteRetriesSpent(false)
    }

    // MARK: Derived state

    /// Indexes the whole tree again, primes every record and flattens the
    /// sidebar: a snapshot only. Events change the index per record
    /// (`indexed(_:)`), and the sidebar once per batch (`sidebarNeedsRecompute`).
    func rebuildIndex() {
        index.rebuild(workspaces)
        for workspace in workspaces {
            for screen in workspace.screens {
                for pane in screen.panes { prime(pane) }
            }
        }
        recomputeSidebar()
        session.overlay(workspaces)
    }

    /// (Re)indexes `workspace` and its subtree and lays the state over it.
    func indexed(_ workspace: WorkspaceModel) {
        index.insert(workspace)
        for screen in workspace.screens {
            for pane in screen.panes { prime(pane) }
        }
        session.overlay([workspace])
    }

    /// (Re)indexes `screen` in `workspace` and lays the state over it and
    /// over the workspace (its screen groups follow the screen order).
    func indexed(_ screen: ScreenModel, in workspace: WorkspaceModel) {
        index.insert(screen, in: workspace)
        for pane in screen.panes { prime(pane) }
        session.lay(screen: screen)
        session.lay(workspaceOnly: workspace)
    }

    /// (Re)indexes `pane` in `screen` and lays the state over its tabs.
    func indexed(_ pane: PaneModel, in screen: ScreenModel) {
        index.insert(pane, in: screen)
        prime(pane)
        for tab in pane.tabs { SessionStateStore.lay(session.mirror, over: tab) }
    }

    /// (Re)indexes `tab` in `pane` and lays the state over it.
    func indexed(_ tab: TabModel, in pane: PaneModel) {
        index.insert(tab, in: pane)
        prime(tab)
        SessionStateStore.lay(session.mirror, over: tab)
    }

    /// What a pane's records learn when they are indexed: each group whether
    /// it is a saved group's open one, each tab its agent and folder.
    private func prime(_ pane: PaneModel) {
        for group in pane.tabGroups {
            let saved = savedOpenGroups.contains(group.id)
            if group.isSaved != saved { group.isSaved = saved }
        }
        for tab in pane.tabs { prime(tab) }
    }

    /// What a tab learns when it is indexed: its agent, its observed folder and this Mac's former hosts.
    private func prime(_ tab: TabModel) {
        if tab.formerLocalHosts != formerLocalHosts { tab.formerLocalHosts = formerLocalHosts }
        // By its terminal first: a tab a restore or reopen gave a new surface finds its agent (cmux#49392).
        if let agent = agents.status(for: tab) { tab.setAgent(agent) }
        if let presence = heldPresence.removeValue(forKey: tab.surface) { tab.setPresence(presence) }
        tab.setObservedCwd(directories.directory(for: tab.surface))
    }

    /// Publishes a tab list change once the visible state is complete.
    func publishTabListChange() {
        tabLookupsWoken &+= index.publishTabWaits()
        if index.takeTabListChange() {
            tabListRevision &+= 1
            index.pruneTabWaits(liveTabs: index.tabsByID.count)
        }
        if index.takePaneListChange() { paneListRevision &+= 1 }
    }

    /// Runs `onWorkspaceListChanged` when the workspace set differs from
    /// the last one reported (outside a batch, once loaded). Order is not
    /// membership: a move or a group change leaves the set as it was.
    func workspaceListMayHaveChanged() {
        // Tracked without a hook too: a hook installed later runs for the next change, not for
        // a set its installer (`reconcileMembership`) has just read.
        guard applyDepth == 0, isLoaded else { return }
        guard checkedListGeneration != listGeneration else { return }
        checkedListGeneration = listGeneration
        if let notified = notifiedWorkspaceList, notified.count == workspaces.count,
           workspaces.allSatisfy({ notified.contains($0.listID) }) { return }
        let list = Set(workspaces.map(\.listID))
        guard list != notifiedWorkspaceList else { return }
        notifiedWorkspaceList = list
        workspaceSetRevision &+= 1
        onWorkspaceListChanged?()
    }

    /// One walk of the list (O(workspaces + groups)), not one per group with a scan of the groups per workspace.
    func recomputeSidebar() {
        listGeneration &+= 1
        let known = Set(groups.lazy.map(\.id))
        var ungrouped: [WorkspaceModel] = [], grouped: [WorkspaceGroupID: [WorkspaceModel]] = [:]
        for workspace in workspaces {
            sidebarWorkspaceVisits &+= 1
            if let id = workspace.group, known.contains(id) { grouped[id, default: []].append(workspace) } else { ungrouped.append(workspace) }
        }
        var sections = [SidebarSection(group: nil, workspaces: ungrouped)]
        for group in groups.sorted(by: { $0.index < $1.index }) {
            sections.append(SidebarSection(group: group, workspaces: grouped[group.id] ?? []))
        }
        let unchanged = sections.count == sidebarSections.count && zip(sections, sidebarSections).allSatisfy { new, old in
            new.group === old.group && new.workspaces.count == old.workspaces.count
                && zip(new.workspaces, old.workspaces).allSatisfy { $0 === $1 }
        }
        if !unchanged { sidebarSections = sections }
    }

    /// The workspace ids in sidebar order, then any the sections miss. The flattening lists each workspace once
    /// (`recomputeSidebar`), so as many as the store lists means none is missing: no set of every id per call.
    public var sidebarOrderedIDs: [String] {
        var ids: [String] = []
        ids.reserveCapacity(workspaces.count)
        for section in sidebarSections { for workspace in section.workspaces { ids.append(workspace.id) } }
        guard ids.count != workspaces.count else { return ids }
        let listed = Set(ids)
        return ids + workspaces.map(\.id).filter { !listed.contains($0) }
    }
}
