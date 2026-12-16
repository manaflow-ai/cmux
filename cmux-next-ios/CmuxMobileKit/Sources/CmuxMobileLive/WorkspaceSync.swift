import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "daemon")

/// Keeps the connected Mac's workspaces in step with its cmux-tui daemon
/// over the link's `daemon` channel: declare capabilities, subscribe, list,
/// then apply deltas off the main actor. Reconnects, gaps and unsupported
/// events recover through a coalesced full snapshot.
@MainActor
@Observable
public final class WorkspaceSync {
    public private(set) var tree: DaemonTree? {
        didSet {
            tabsBySurface = nil
            // A program ended lately: the list without its tab may be its close (`noteExitCloses`).
            if !exitedSurfaces.isEmpty, let oldValue, let tree { noteExitCloses(from: oldValue, to: tree) }
        }
    }
    public private(set) var identity: String?
    /// What the Mac's daemon itself serves (its `identify` `capabilities` on this line, empty for a
    /// daemon whose answer lists none), nil until the line's setup answered and was read. The daemon's own features (`agent-session-start-app-tab-v1`)
    /// are listed here, never in the Mac host's `version` list (`AppStore.macCapabilities`).
    @ObservationIgnored public private(set) var daemonCapabilities: Set<String>?
    public private(set) var lastError: String? {
        didSet { if lastError != oldValue { onErrorChanged?() } }
    }
    /// Updates explicit diagnostics when a later refresh fails or recovers.
    @ObservationIgnored var onErrorChanged: (@MainActor () -> Void)?
    /// The bound `daemon` channel was lost under this sync, not unbound by it: it closed (the
    /// Mac's daemon dropped a connection its link could not drain in time) or its setup got no
    /// answer. The sync is unbound by then (`daemon` nil); only a new channel brings the list
    /// back, so the coordinator binds one on the same link. `owner` is what the lost line was bound
    /// with (`bind(_:macID:cached:owner:)`: the coordinator's link), so a loss is credited to the
    /// link its channel was on, not to whichever link serves the Mac when it is said.
    @ObservationIgnored var onChannelLost: (@MainActor (_ owner: any MacLink) -> Void)?
    /// Why the Mac closed the channel last lost (``DaemonClient/closedBy``), read with `onChannelLost`: a real link
    /// opens the channel and the Mac's host then refuses it with a code (`unpaired`, `unavailable`), so a refusal
    /// comes as a loss, not as a failed open. Nil when the Mac said nothing, and from the next bind on.
    @ObservationIgnored public private(set) var lostTo: LinkError?

    @ObservationIgnored public var onTree: (@MainActor (DaemonTree) -> Void)?
    /// The first rows of a line's first list, while its later pages are read (`WholeListPages`): a
    /// part of the Mac's tree, in its order from the top, each call holding the rows of the one
    /// before and more. Only for a line that holds no tree yet; the whole tree follows in `onTree`.
    /// A consumer may draw them where it draws nothing for this Mac, so a long list shows its
    /// first screen after one page instead of after every page.
    @ObservationIgnored public var onFirstRows: (@MainActor (DaemonTree) -> Void)?
    /// Metadata-only changes; consumers can update just these workspace rows.
    @ObservationIgnored public var onRows: (@MainActor (DaemonTree, Set<String>, Bool) -> Void)?
    /// A notification was posted on the Mac (terminal agents, `cmux notify`).
    @ObservationIgnored public var onNotification: (@MainActor (NotificationPost) -> Void)?
    /// What the Mac closed, as each close event comes, before the list without it: a screen on it
    /// lands at once instead of holding it as a reconnect's partial list (`AppStore.noteClosed`).
    /// The second set: the closed tabs whose program ended just before (`surface-exited`).
    @ObservationIgnored public var onClosed: (@MainActor (DaemonCloses, Set<String>) -> Void)?
    /// Surfaces whose program ended lately (`surface-exited`), so the close that follows says why.
    @ObservationIgnored private var exitedSurfaces: [Int: Date] = [:]
    /// Tabs a close event named lately, by surface: a `surface-exited` after it says why
    /// (`noteExited`).
    @ObservationIgnored private var closedByEvent: [Int: (tab: String, workspace: String, at: Date)] = [:]
    /// How long a program's end and a close event wait for each other.
    private static let exitPairing: TimeInterval = 30
    /// A terminal tab drew output on the Mac (`surface-output`), or (nil) any
    /// may have: the event stream started again, so output in between was not
    /// heard. Grid cards read the Mac's screen only after this.
    @ObservationIgnored public var onTerminalOutput: (@MainActor (String?) -> Void)?
    /// cmux on the Mac is still starting: its host holds this line's setup until the daemon answers, and says
    /// each step (`mac-starting`). The coordinator keeps the list waiting and says so.
    @ObservationIgnored var onMacStarting: (@MainActor (MacStarting) -> Void)?
    /// The tabs of each surface in `tree`, built on the first output after it changes.
    @ObservationIgnored private var tabsBySurface: [Int: [String]]?
    private var client: DaemonClient?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The lists `refreshTask` runs and who waits for which (``refresh(joining:)``).
    @ObservationIgnored private var refreshRuns: ListRuns?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    /// The projection the current line maps into (tests read it to see who writes to it).
    @ObservationIgnored private(set) var projection = WorkspaceProjection()
    private struct QueuedEvent {
        var event: DaemonEvent
        var sequence: UInt64?
    }

    /// The events that wait for the drain, oldest first.
    ///
    /// Bounded by what they say, not by how many came: a title waiting while a newer one for the
    /// same terminal arrives is dropped, and the newer one waits at the end (after every delta
    /// that came between them, so the row's last word is still its newest title). A busy Mac
    /// sends a spinner title per agent several times a second; a drain that fell behind (a
    /// 10,000-row list being read, a slow phone) then held every one of them, each older than
    /// the last, and never caught up: the list ran minutes behind the Mac and the queue grew by
    /// megabytes a minute (a worst-case bench on a simulator, 2026-12-05). At most one
    /// `treeChanged` waits, after everything else.
    ///
    /// Taking the oldest is O(1) amortized: the array keeps the taken and dropped places until
    /// half of it is spent (`remove(at: 0)` moved every waiting event, once an event).
    private struct EventQueue {
        private var entries: [QueuedEvent?] = []
        private var head = 0
        /// Places compacted away: a title's place is its index plus this.
        private var spent = 0
        /// Where each terminal's waiting title is.
        private var titlePlace: [Int: Int] = [:]
        private var live = 0
        private(set) var treeChanged: QueuedEvent?
        /// Titles dropped for a newer one of the same terminal.
        private(set) var superseded = 0

        var isEmpty: Bool { live == 0 && treeChanged == nil }
        var count: Int { live + (treeChanged == nil ? 0 : 1) }

        mutating func append(_ entry: QueuedEvent) {
            switch entry.event {
            case .treeChanged:
                // One pending invalidation covers the burst, at its newest position, so a change
                // during capture still requests a follow-up.
                treeChanged = entry
                return
            case .titleChanged(let surface, _):
                if let place = titlePlace[surface] {
                    entries[place - spent] = nil
                    live -= 1
                    superseded += 1
                }
                titlePlace[surface] = entries.count + spent
            default:
                break
            }
            entries.append(entry)
            live += 1
        }

        /// The oldest event; the pending `treeChanged` after every other (refresh-only markers
        /// carry no payload: the real updates go first, so an invalidation burst cannot starve
        /// title and agent publication behind network trips).
        mutating func popFirst() -> QueuedEvent? {
            while head < entries.count {
                let entry = entries[head]
                head += 1
                guard let entry else { continue }
                live -= 1
                if case .titleChanged(let surface, _) = entry.event { titlePlace[surface] = nil }
                compact()
                return entry
            }
            compact()
            defer { treeChanged = nil }
            return treeChanged
        }

        /// The oldest event when `take` says so, else nothing (it stays the oldest). Never the
        /// pending `treeChanged`: it goes by itself (`popFirst`).
        mutating func popFirst(if take: (DaemonEvent) -> Bool) -> QueuedEvent? {
            while head < entries.count, entries[head] == nil { head += 1 }
            guard head < entries.count, let entry = entries[head], take(entry.event) else {
                compact()
                return nil
            }
            return popFirst()
        }

        /// Puts `first` back ahead of the events waiting, oldest first: events taken for a run
        /// that stopped before them. A title among them that a newer waiting one covers is dropped.
        mutating func putBack(_ first: [QueuedEvent]) {
            guard !first.isEmpty else { return }
            let waiting = entries[head...].compactMap { $0 }
            entries = []
            head = 0
            spent = 0
            titlePlace = [:]
            live = 0
            for entry in first + waiting { append(entry) }
        }

        private mutating func compact() {
            if head == entries.count {
                spent += head
                entries.removeAll(keepingCapacity: entries.count < 4096)
                head = 0
            } else if head >= 1024, head * 2 >= entries.count {
                spent += head
                entries.removeFirst(head)
                head = 0
            }
        }

        mutating func removeAll(where drop: (QueuedEvent) -> Bool) {
            let kept = entries[head...].compactMap { $0 }.filter { !drop($0) }
            if let pending = treeChanged, drop(pending) { treeChanged = nil }
            entries = []
            head = 0
            spent = 0
            titlePlace = [:]
            live = 0
            for entry in kept { append(entry) }
        }

        mutating func removeAll() {
            self = EventQueue()
        }
    }
    @ObservationIgnored private var queued = EventQueue()
    /// Events waiting for the drain, and titles dropped for a newer one (tests, the bench).
    public var backlog: Int { queued.count }
    public var supersededTitles: Int { queued.superseded }
    /// Events received before the latest snapshot request are covered by it.
    /// Events received during capture must replay, even before its reply:
    /// the daemon writes subscription events from a separate thread. Tests set it.
    @ObservationIgnored var snapshotSequence: UInt64 = 0
    /// Coarse changes can affect arrangement as well as the tree. Their
    /// coverage starts before the arrangement requests, not before the list.
    @ObservationIgnored private var arrangementSequence: UInt64 = 0
    @ObservationIgnored private var pendingChanged = false
    /// Where a line's task resumes after an await a redial can cross: a drain's `subscribe`
    /// answered (the Mac's event stream overflowed), or a list that waited for the drain before it
    /// (`startRefresh`), or a bind that told its client how to ask whether the link is alive
    /// (`livenessSet`). Tests bind another line there, as a redial queued on the main actor would.
    enum Resumed { case resubscribed, listWaited, livenessSet }
    @ObservationIgnored var onResumed: (@MainActor (Resumed) async -> Void)?
    /// Live updates waiting for the next display frame (`publish`).
    private struct PendingPublication {
        var tree: DaemonTree
        var changedWorkspaceIDs: Set<String>
        var agentChanged: Bool
        var topology: Bool
        /// The changed rows, while one update is all the frame holds (`WorkspaceProjection.ChangedRows`).
        var changedRows: WorkspaceProjection.ChangedRows?
    }
    @ObservationIgnored private var pendingPublication: PendingPublication?
    /// The changed rows of the publication `onRows` is being called with, when the projection
    /// read them out (`changedRows(in:ids:)`). Nil outside that call, and for a frame that
    /// gathered more than one update.
    @ObservationIgnored public private(set) var publishedRows: WorkspaceProjection.ChangedRows?

    /// The rows of `tree.workspaces` a publication changed: the ones the projection read out for
    /// it, else found in `tree` (a pass over every row).
    public func changedRows(in tree: DaemonTree, ids: Set<String>) -> [Workspace] {
        publishedRows?.listed ?? tree.workspaces.filter { ids.contains($0.id) }
    }
    /// Runs a publication at the next display frame (tests run it by hand).
    @ObservationIgnored var nextFrame: @MainActor (@escaping @MainActor () -> Void) -> Void = NextDisplayFrame.schedule
    /// Live publications made (tests: at most one a frame).
    @ObservationIgnored private(set) var publications = 0
    /// A whole tree waits for its interval (`flushPublication`); when the last one went out; and
    /// how many waited (tests, the bench).
    @ObservationIgnored private var topologyHeld = false
    /// True while `onRows` hands on rows of a tree whose order the store does not hold yet (the
    /// whole tree waits, or the line is going): the rows keep the places the store has for them
    /// (`AppStore.updateWorkspaces(macID:rows:keepingPlaces:)`).
    @ObservationIgnored public private(set) var rowsAheadOfTree = false
    @ObservationIgnored private var lastTopologyAt: TimeInterval = -.infinity
    @ObservationIgnored private(set) var heldTopologies = 0
    /// Whether the person moves the Workspaces list too fast to read it (`ListMotion`; the sync's
    /// owner says): a whole tree then waits for the list to slow, at most `ListMotion.longestHold`,
    /// as it waits for a long list's interval. The rows change in place meanwhile.
    @ObservationIgnored public var movesFast: @MainActor () -> Bool = { false }
    /// Since when a tree has waited for the list to slow, and whether a check for it is on its way.
    @ObservationIgnored private var heldForMotionSince: TimeInterval?
    @ObservationIgnored private var motionCheckArmed = false
    /// Trees that waited for a fast list (tests, the bench).
    @ObservationIgnored private(set) var motionHolds = 0
    /// How often a tree that waits for the list to slow looks again.
    nonisolated static let motionCheck: TimeInterval = 0.1
    /// The clock and the timer a held tree waits by (tests hold both).
    @ObservationIgnored var clock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = HeldTreeTimer.schedule
    /// Runs as the daemon line goes (`stopUpdates`): the session hands over what it gathered for
    /// its own next frame (the chats' asks, `MacSession`), for the line to hand on.
    @ObservationIgnored var onLineGoing: (@MainActor () -> Void)?
    /// The last writes of the lines that went, to the projections they left, still running: a
    /// drain's or a list's projection call in flight as its line went (cancelled, but the call
    /// lands), and the mapping of the chats' asks the line handed on (`handOnAsks`). Tests wait
    /// for them (`waitForUpdates`).
    @ObservationIgnored private var lineWork: Task<Void, Never>?
    /// The line is setting up: its setup batch is out and its first list not yet shown (tests).
    var isSettingUp: Bool { initializing }
    /// The chats' open asks and titles as the rows map them (`setPending`; tests).
    var chatAsks: (pending: [String: Bool], titles: [String: String]) { (agents.pending, agents.chatTitles) }
    /// Observed: `isBound` reads it, and the edit rights on `isBound` (`LiveWorkspaceCreationBackend.canCreate`)
    /// must redraw the pages that read them when a setup answers. Ignored, a page that read only
    /// the rights (panes, screens, tab groups, tab order) stayed read-only after each redial until
    /// something else it read changed (review M1 of #66704).
    private var initializing = false
    /// The daemon takes `known` on `list-workspaces` (`list-workspaces-known-v1` in its
    /// `identify`): a list then answers `unchanged` when the held tree is current. An older
    /// daemon (and the Mac lane in front of it, which refuses a field it does not know) never gets it.
    @ObservationIgnored private var listsKnown = false
    /// The daemon pages `list-workspaces` (`list-workspaces-page-v1`): the whole tree is then read
    /// as pages (``wholeList(params:pages:request:)``), never as one reply.
    @ObservationIgnored private var listsPages = false
    /// Where the last paged read of this Mac's list stopped, if it did not finish: the next line goes
    /// on from there (`WholeListResume`). Kept across lines (a rebind, a new link); a read of another
    /// Mac does not use it.
    @ObservationIgnored var listResume: WholeListResume?
    /// Where this line keeps what it learned of each Mac's paging (``WorkspacePagesRecord``): the
    /// app's own, unless its coordinator was given another (a test's).
    @ObservationIgnored var pagesRecord: WorkspacePagesRecord = .standard
    /// The rows of the last list that went live for this Mac, with their place in its changes
    /// (`WorkspaceProjection.cursor`): what a new channel's catch-up is merged into. Kept past a
    /// line that went and past a bind that failed (its own projection holds nothing), so the bind
    /// after a cut one still asks only what changed.
    @ObservationIgnored private var listedRows: WorkspaceProjection?
    /// The link the bound channel came on, and what its setup declared the phone as: the list's own
    /// channel (`WorkspaceListLane`) opens on the same link and declares the same.
    @ObservationIgnored private weak var listLink: (any MacLink)?
    @ObservationIgnored private var listDevice: (id: String, name: String) = ("", "")
    /// How many of a snapshot's pages are asked for at once (`snapshotPages`): enough that the link
    /// is never idle between two pages, few enough that a read that is cut loses little.
    nonisolated static let listWindow = 6
    /// How long a link has to answer the probe that asks whether a stalled reply's link is alive.
    nonisolated static let livenessProbe: Duration = .seconds(5)

    /// Whether `link` still answers, for a reply that brought nothing for its stall window
    /// (`DaemonClient.setLiveness`): a link that answers is carrying something else first, or is
    /// changing paths, and the reply is waited for; a silent one fails it.
    nonisolated static func liveness(of link: any MacLink) -> @Sendable () async -> Bool {
        { [weak link] in
            guard let link else { return false }
            return await answers(link, within: DaemonClient.defaultDeadline)
        }
    }

    /// Whether `link` is alive now: a frame from the Mac arrived within `window` (it is carrying
    /// something), or it answers a probe. A link that cannot say when it last received (a test's,
    /// a mock's) is not vouched for: a stalled reply on it fails as it always did.
    nonisolated static func answers(_ link: any MacLink, within window: Duration) async -> Bool {
        guard let ago = link.receivedAgo else { return false }
        if ago < window { return true }
        do {
            _ = try await link.probe(timeout: livenessProbe)
            return true
        } catch {
            return false
        }
    }

    /// Bytes of replies the list's own channels delivered on this line: with the bound channel's,
    /// what the list's deadline counts as the list arriving (`LiveCoordinator.workspacesProgress`).
    @ObservationIgnored private var listLane: WorkspaceListLane?
    @ObservationIgnored private var listLaneDone: UInt64 = 0
    var listLaneBytes: UInt64 {
        get async { listLaneDone + (await listLane?.replyBytes ?? 0) }
    }

    /// The list is being read in full now (its pages are on the list's channel): background reads
    /// on this Mac's link (the agent chat's older pages kept ahead) wait for it.
    var readsWholeList: Bool { listLane != nil }

    /// Closes a read's list channel, keeping what it delivered in the line's count.
    private func endListPages(_ lane: WorkspaceListLane) async {
        let bytes: UInt64 = await lane.replyBytes
        if listLane === lane {
            listLane = nil
            listLaneDone += bytes
        }
        await lane.close()
    }

    /// The reader of one list's pages: on the list's own channel where the link gives one
    /// (`WorkspaceListLane`), each page logged with its time and bytes.
    private func listPages(for client: DaemonClient) -> (lane: WorkspaceListLane, page: @Sendable (Data) async throws -> Data) {
        let liveness: (@Sendable () async -> Bool)? = listLink.map(Self.liveness(of:))
        let lane = WorkspaceListLane(link: listLink, bound: client, deviceID: listDevice.id, deviceName: listDevice.name,
                                     liveness: liveness)
        listLane = lane
        let loadMac: String = macID
        let page: @Sendable (Data) async throws -> Data = { json in
            let asked = ContinuousClock.now
            do {
                // Timed where it is read (the list's channel, or the bound one): pages of a window
                // overlap, each with its own sent, first byte and last byte.
                let line: DaemonClient.ReceivedLine = try await lane.received(json)
                WorkspaceListLoadRecorder.shared.request(macID: loadMac, cmd: "list-workspaces", sent: asked,
                                                         firstByte: line.firstByteAt, lastByte: line.receivedAt,
                                                         wireBytes: line.wireBytes, bytes: line.data.count)
                let reply: Data = line.data
                Self.listLog.notice("workspaces list: page ms=\(Self.milliseconds(since: asked), privacy: .public) bytes=\(reply.count, privacy: .public) asked=\(String(decoding: json.prefix(120), as: UTF8.self), privacy: .public)")
                return reply
            } catch {
                Self.listLog.notice("workspaces list: page failed ms=\(Self.milliseconds(since: asked), privacy: .public) error=\(String(describing: error), privacy: .public) asked=\(String(decoding: json.prefix(120), as: UTF8.self), privacy: .public)")
                throw error
            }
        }
        return (lane, page)
    }
    /// The last line's client, kept after it went: whether the Mac answered on it (`replyBytes`).
    @ObservationIgnored private(set) var lastLine: DaemonClient?
    /// How long a stopped read is gone on from: past it the Mac's list has likely moved on, and the
    /// read starts over (a read that finishes, or a reply that is not paged, clears it at once).
    nonisolated static let listResumeAge: TimeInterval = 10 * 60
    /// `listResume`, unless it is too old to go on from.
    var freshResume: WholeListResume? {
        guard let listResume, Date().timeIntervalSince(listResume.savedAt) < Self.listResumeAge else { return nil }
        return listResume
    }
    @ObservationIgnored private var agents = AgentStates()
    /// When each surface's agent last started a turn the person prompted (Jump to Last
    /// Prompt), kept across reconnects as the Mac's `AgentRoster.lastPromptBySurface` is.
    @ObservationIgnored public private(set) var lastPromptAt: [Int: Date] = [:]
    /// The Mac's sidebar order, groups and pins (`list-personal`, `sidebar_layout.get`),
    /// read again after a topology or personal change (`arrangementStale`).
    @ObservationIgnored public private(set) var arrangement: SidebarArrangement?
    @ObservationIgnored private var arrangementStale = true
    /// Why, counted and said with the read (`ArrangementReadReasons`).
    @ObservationIgnored let readReasons = ArrangementReadReasons()
    /// How long the Mac's stream stays quiet before a coarse event that read nothing is checked (`settleCheck`).
    @ObservationIgnored var arrangementSettleDelay: Duration = .seconds(3)
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// The arrangement replies this line holds, and the follower of its sidebar document.
    @ObservationIgnored private var reads = ArrangementReads()
    /// Document events merged into the document held on this sync (tests).
    @ObservationIgnored private(set) var documentEventsMerged = 0
    /// `personal-changed` change sets merged into the `list-personal` reply held (tests, diagnostics).
    @ObservationIgnored private(set) var personalEventsMerged = 0
    /// When an event last arrived per surface (agent state or title): the
    /// only activity time the daemon gives.
    @ObservationIgnored private(set) var activity: [Int: Date] = [:]
    /// Each surface's last title on this connection: a title set again to the
    /// same text (a shell prompt does it constantly) is not activity, and
    /// re-listing for it republished every workspace to the store.
    @ObservationIgnored private var titles: [Int: String] = [:]
    /// Title events dropped as repeats (tests).
    @ObservationIgnored private(set) var titleEventsIgnored = 0
    public private(set) var macID = ""
    /// Names who holds the Mac's rows: the current connection (a new channel, even to the same
    /// Mac, is a new one), or the time since the last one went. It moves as a line goes
    /// (`stopUpdates`) and as a line binds (`bind`), so a frame or a handed-on write that names it
    /// (`owns`) runs only while nothing has moved.
    @ObservationIgnored public private(set) var connectionSerial = 0
    @ObservationIgnored private let deviceID: String
    @ObservationIgnored private let deviceName: String

    public init(deviceID: String, deviceName: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    /// The live client (nil while unbound), for Chief and other daemon users.
    public var daemon: DaemonClient? { client }

    /// A channel is bound and its setup answered, so what the Mac is asked now reaches a list it
    /// serves. Edits wait for it (`LiveWorkspaceCreationBackend.canCreate`): a channel whose setup
    /// the Mac never answers took folder taps, which then failed under "Couldn't expand …".
    public var isBound: Bool { client != nil && !initializing }

    /// Binds a fresh `daemon` channel for `macID`. `cached` is
    /// what the list shows for the Mac before this answer (the launch
    /// snapshot): the first live list keeps those rows' known activity times,
    /// so it reconciles with them instead of resorting every row to "no
    /// activity seen yet". `owner` is the link the channel came on (see the
    /// `Prepared` overload).
    public func bind(_ channel: any LinkChannel, macID: String, cached: [Workspace] = [], owner: any MacLink) async {
        await bind(line: (channel, owner), macID: macID, cached: cached)
    }

    /// Unbinds the list: its channel closes, its rows stay, and no loss is said
    /// (`onChannelLost` is for a channel lost under the sync, not one it let go).
    public func unbind() async {
        await bind(line: nil, macID: "", cached: [])
    }

    /// A channel and the link it came on, or none (unbind).
    private func bind(line: (channel: any LinkChannel, owner: any MacLink)?, macID: String, cached: [Workspace]) async {
        stopUpdates()
        lostTo = nil
        let oldClient = client
        client = nil
        let serial = connectionSerial
        activity = [:]
        titles = [:]
        if line == nil {
            lastError = nil
            identity = nil
            daemonCapabilities = nil
        }
        if let oldClient { await oldClient.close() }
        guard let line else { return }
        let channel = line.channel
        guard connectionSerial == serial, !Task.isCancelled else {
            await channel.close(code: "eof", reason: "binding superseded")
            return
        }
        let prepared = await Self.prepare(channel, deviceID: deviceID, deviceName: deviceName, pages: Self.listsFirstPage(macID, in: pagesRecord),
                                          known: Self.pagedBefore(macID, in: pagesRecord), since: Self.heldCursor(macID),
                                          snapshot: Self.snapshotsFirstPage(macID, in: pagesRecord))
        guard connectionSerial == serial, !Task.isCancelled else {
            prepared.replies.cancel()
            await prepared.client.close()
            return
        }
        await bind(prepared, macID: macID, cached: cached, owner: line.owner)
    }

    /// A `daemon` channel whose client is reading and whose setup batch is on
    /// its way, made without the main actor right after the dial
    /// (verify/perf-latency.md).
    public struct Prepared: Sendable {
        let client: DaemonClient
        let replies: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>
        /// The setup asked for the list's first page (`prepare`'s `pages`), not the whole tree.
        var paged = false
        /// The setup asked what changed past this cursor instead (`prepare`'s `since`): the Mac's
        /// rows are already held, from the channel before.
        var since: WorkspaceProjection.ListCursor?
        /// The setup asked its first page as a snapshot's (`prepare`'s `snapshot`).
        var snapshot = false
        /// What the setup declared the phone as: the list's own channel declares the same.
        var deviceID = ""
        var deviceName = ""
        /// When the setup was written (the list load's start, `WorkspaceListLoadRecorder`), and how long
        /// its answers took once they are all in.
        var startedAt = ContinuousClock.now
        var answered: Task<Duration, Never>?
    }

    /// The bind's steps, each with its time and bytes, at `notice` (kept in the device's log): a list
    /// that never arrived over cellular left only errors there (2026-12-09), with nothing to say
    /// which step waited.
    nonisolated static let listLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-list")

    nonisolated static func milliseconds(since began: ContinuousClock.Instant) -> Int {
        milliseconds(ContinuousClock.now - began)
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    /// What a `daemon` channel of the Workspaces list declares in `set-client-info`.
    nonisolated static func clientInfo(deviceID: String, deviceName: String) -> [String: Any] {
        [
            "name": deviceName, "kind": "ios", "device_kind": DeviceInstanceName.deviceKind, "device_name": deviceName, "device_id": deviceID,
            // `page-tabs-v1`: the Mac's page tabs read as their page (a phone tab is a simulator tab).
            // `list-workspaces-omit-empty-v1`: the list's rows come without their null, false, [] and
            // {} fields (about half a tab's bytes), each read here as the value it left out
            // (`DaemonTree`); `list-workspaces-slim-v1` also leaves out the fields the phone never
            // reads (every tab stays). A daemon that knows only the first sends that shape; an older
            // one drops both names and sends the whole shape.

            // Each of the two unless its developer switch is off (`listCapabilities`).
            // Reads a long list as snapshot pages: a whole-tree reply past the frame cap comes as
            // `too_large` (`WholeListPages.isTooLarge`).
            // `sidebar-doc-deltas-v1`: the Mac's sidebar document comes as its changed rows after
            // the first read (`ArrangementReads`).
            "capabilities": ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1"] + Self.listCapabilities()
                + ArrangementReads.capabilities()
                + [Self.snapshotCapability],

        ]
    }

    /// Starts `channel`'s client and sends the whole setup in one write (one
    /// round trip, not five): declare the client, identify, subscribe, list
    /// agents, list workspaces. The daemon answers a connection's lines in
    /// order; events after the subscribe wait in the client's stream. Does not
    /// wait for the answers (a Mac that pairs holds them until `auth` passes).
    ///
    /// With `pages` (a Mac whose daemon paged its list at the last setup, `listsFirstPage`), the
    /// list asked is its first page: at most 64 KiB whatever the Mac holds, so the setup answers
    /// as fast for 1,000 workspaces as for 10, and the list draws its first rows from it while
    /// the rest are read (`firstList`). A tree that fits the page comes whole, as before.
    ///
    /// With `snapshot` (a Mac whose daemon made list snapshots at the last setup,
    /// `snapshotsFirstPage`), that first page is a snapshot's: it carries the list's place in the
    /// Mac's changes, so the lists after it ask only what changed.
    ///
    /// With `since` (the cursor of the rows this Mac's list still holds from the channel before,
    /// `heldCursor`), the list asked is what changed past it: a reconnect then costs the changed
    /// rows, not the list. A Mac that cannot answer it says so in a few bytes (`since_stale`, a new
    /// daemon run's epoch) and the list is read as pages (`bind`).
    public nonisolated static func prepare(
        _ channel: any LinkChannel, deviceID: String, deviceName: String, pages: Bool = false, known: Bool? = nil,
        since: WorkspaceProjection.ListCursor? = nil, snapshot: Bool = false, compressed: Bool? = nil,
        authorizationTimeout: Duration = LinkPairing.authorizationTimeout,
        replyTimeout: Duration = DaemonClient.defaultDeadline
    ) async -> Prepared {
        // `compressed`: the channel was opened with `DeflatedMessage.channelArgs` (`channelArgs`, LiveCoordinator+Links);
        // with `workspaces.deflate` off it was opened plain, and a line starting with 0x00 is text, not an envelope.
        // nil: the channel was opened with `channelArgs()` as it reads now.
        let client = DaemonClient(channel: channel, orderedEvents: true, compressed: compressed ?? !channelArgs().isEmpty)
        await client.start()
        let startedAt = ContinuousClock.now
        var list: [String: Any] = pages ? Self.firstPageParams(known: known ?? true) : [:]
        // The first page of a snapshot (a Mac that made them at its last setup, `snapshotsFirstPage`):
        // it says the list's place in the Mac's changes, and the pages after it are cut from it.
        let asksSnapshot: Bool = pages && snapshot && since == nil
        if asksSnapshot { list["snapshot"] = true }
        if let since { list = ["since": since.params, "limit": Self.wholeListPageLimit] }
        // Sent as bytes made here: the dictionary does not cross into the task.
        let listParams: Data = (try? JSONSerialization.data(withJSONObject: list)) ?? Data("{}".utf8)
        let replies = Task.detached { () -> [Result<DaemonClient.ReceivedLine, any Error>] in
            let list: [String: Any] = (try? JSONSerialization.jsonObject(with: listParams)) as? [String: Any] ?? [:]
            let replies = await client.requestsOrdered([
                ("set-client-info", Self.clientInfo(deviceID: deviceID, deviceName: deviceName)),
                ("identify", [:]),
                ("subscribe", ["tree_events": "deltas"]),
                ("list-agents", [:]),
                ("list-workspaces", list),
            ], deadline: authorizationTimeout + replyTimeout)
            // This eager batch can be held behind auth's human approval. Only
            // setup gets that grace; subsequent daemon reads keep their normal bound.
            ConnectTimeline.shared.mark("first_daemon_response")
            return replies
        }
        let answered = Task.detached { () -> Duration in
            _ = await replies.value
            return ContinuousClock.now - startedAt
        }
        return Prepared(client: client, replies: replies, paged: pages, since: since, snapshot: asksSnapshot, deviceID: deviceID, deviceName: deviceName,
                        startedAt: startedAt, answered: answered)
    }

    /// Binds a prepared `daemon` channel for `macID` and publishes its list
    /// when the setup answers arrive.
    /// `owner` names the line for `onChannelLost`: the link the channel came on. Never nil, so no bind
    /// can leave it out: the coordinator takes a loss only for its served link, so a line bound with
    /// none would have every loss ignored and its list left unbound (review L2 of #71359).
    public func bind(_ prepared: Prepared, macID: String, cached: [Workspace] = [], owner: any MacLink) async {
        stopUpdates()
        let oldClient = client
        initializing = true
        // The rows the line before left, when they are this Mac's: a setup that asked what changed
        // past their cursor merges its answer into them (below).
        let before: WorkspaceProjection? = self.macID == macID ? listedRows : nil
        if self.macID != macID { listedRows = nil }
        projection = WorkspaceProjection()
        let projection = projection
        activity = [:]
        titles = [:]
        agents.bySurface = [:]
        // Another Mac's order and groups are not this one's. The same Mac's stay until the
        // read below replaces them, so a reconnect's first list draws in its groups, not flat.
        if self.macID != macID { arrangement = nil }
        reads.lineEnded(sameMac: self.macID == macID)
        arrangementStale = true
        readReasons.stale("bind")
        listsKnown = false
        listsPages = false
        // This line's daemon says what it serves in its own setup answer.
        daemonCapabilities = nil
        self.macID = macID
        let loads = WorkspaceListLoadRecorder.shared
        loads.begin(macID: macID, at: prepared.startedAt)
        let client = prepared.client
        self.client = client
        listLink = owner
        listDevice = (prepared.deviceID, prepared.deviceName)
        listLane = nil
        listLaneDone = 0
        lastLine = client
        setupTask = prepared.replies
        // This line holds the rows from here: nothing the line before handed on runs after this.
        connectionSerial += 1
        let events = client.orderedEvents
        let reasons = readReasons
        eventTask = Task.detached { [weak self] in
            for await line in events {
                guard !Task.isCancelled else { break }
                let event = DaemonEvent.parse(line.data)
                reasons.line(line.data, coarse: event == .treeChanged, macID: macID)
                let exited = event == .treeChanged ? DaemonEvent.surfaceEnd(line.data) : nil
                await self?.receive(event, sequence: line.sequence, from: client, exited: exited)
            }
            // The stream ends with its channel. An unbind of this sync's own cancels this task first.
            guard !Task.isCancelled else { return }
            await self?.channelClosed(client, owner: owner)
        }
        // The line is claimed whole above, with no wait in it: its client, its setup, the serial
        // and its events. Before, the hop below came between the client and the serial. A bind
        // that started during it read the serial, waited for this client to close, then found the
        // serial moved by this bind and closed its own channel as the superseded one, while this
        // bind found its client gone: no line was bound and nothing asked for another.
        // A reply that brings nothing for its window is given up only when the link is silent too.
        await client.setLiveness(Self.liveness(of: owner))
        await onResumed?(.livenessSet)
        // Bound again meanwhile: that bind stopped this line and closed its client, and this one
        // goes on only to close the client before it and find its own setup unanswered (below).
        // Publish the new owner before closing the old one; close can suspend
        // while another bind arrives. Stale cleanup must never replace that owner.
        if let oldClient, oldClient !== client { await oldClient.close() }
        let replies = await withTaskCancellationHandler {
            await prepared.replies.value
        } onCancel: {
            prepared.replies.cancel()
        }
        // Bound again meanwhile (another link or Mac): this answer is stale.
        guard self.client === client, !Task.isCancelled else {
            await closeFailedClient(client)
            return
        }
        setupTask = nil
        // A missing transport reply invalidates the subscription. A server's
        // explicit rejection is different: keep its live channel so a later
        // workspace event can recover the baseline without another bind.
        let transportError = replies.compactMap { result -> (any Error)? in
            if case .failure(let error) = result { return error }
            return nil
        }.first
        loads.setup(macID: macID, sent: prepared.startedAt, replies: replies)
        let setupMs: Int = Self.milliseconds(await prepared.answered?.value ?? (ContinuousClock.now - prepared.startedAt))
        let setupBytes: [Int] = replies.map { (try? $0.get().data.count) ?? -1 }
        // One write, five answers in order: set-client-info, identify, subscribe, list-agents and the
        // list's first page (-1: no answer).
        let setupWire: UInt64 = await client.replyBytes
        let setupSizes: String = setupBytes.map(String.init).joined(separator: ",")
        Self.listLog.notice("workspaces bind: setup ms=\(setupMs, privacy: .public) bytes=\(setupSizes, privacy: .public) wire=\(setupWire, privacy: .public) paged=\(prepared.paged, privacy: .public)")
        if let error = transportError {
            loads.finish(macID: macID, outcome: .failed, reason: "setup")
            lastError = LinkController.reason(error)
            identity = nil
            daemonCapabilities = nil
            lostTo = client.closedBy
            await closeFailedClient(client)
            onChannelLost?(owner)
            return
        }
        do {
            let setup = try await Task.detached { try Self.decodeSetup(replies.map { $0.map(\.data) }) }.value
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            identity = setup.identity
            daemonCapabilities = setup.capabilities
            loads.capabilities(macID: macID, setup.capabilities ?? [])
            listsKnown = setup.listsKnown
            listsPages = setup.pages
            // A reconnect's list counts a prompt only by its own time (a turn already running
            // when the link came back is not a new prompt at the moment it is seen).
            for (surface, state) in setup.agents.bySurface where state.updatedAt != nil {
                notePrompt(surface, from: agents.bySurface[surface], to: state)
            }
            agents.bySurface = setup.agents.bySurface
            Self.notePages(setup.pages, macID: macID, in: pagesRecord)
            let makesSnapshots: Bool = setup.capabilities?.contains(Self.snapshotCapability) == true
            Self.noteSnapshots(makesSnapshots, macID: macID, in: pagesRecord)
            let answered: Data = try replies[4].get().data
            // A Mac asked for a snapshot's first page that no longer makes snapshots and refused
            // the field: the list is asked again as it serves it (`firstList` with no first page).
            let refused: Bool = prepared.snapshot && !makesSnapshots && Self.isRefusal(answered)
            let listed: Data? = refused ? nil : answered
            let known = (tree?.workspaces ?? []).filter { $0.macID == macID }
            let previous = known.isEmpty ? cached : known
            if arrangement == nil, previous.isEmpty {
                // Nothing to draw this Mac's order and groups from (a Mac seen for the first time,
                // no cache): its first list waits for the Mac's sidebar document, one read that
                // holds its order, groups and pins, instead of drawing the daemon's order and moving
                // into the Mac's a round trip later. The rest (personal rows, rooms; `list-personal`
                // can be megabytes) is read right after the list, as on every bind. A Mac without
                // the document answers at once, and its first list is the daemon's order.
                let asked = ContinuousClock.now
                let document = try? await client.resourceRequest("sidebar.get", deadline: .seconds(10))
                Self.listLog.notice("workspaces bind: sidebar.get ms=\(Self.milliseconds(since: asked), privacy: .public) bytes=\(document?.count ?? -1, privacy: .public)")
                loads.read(macID: macID, "sidebar.get", sent: asked, bytes: document?.count ?? 0)
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                if let document {
                    let first = await Task.detached { Self.arrangement(personal: nil, layout: nil, document: document) }.value
                    if first.documentRows != nil { arrangement = first }
                }
            }
            // A setup that asked for the first page reads the rest now, showing the rows as they come.
            // A whole tree past the frame cap came as `too_large` (a Mac that makes snapshots): read as pages.
            let tooLarge: Bool = !prepared.paged && listed.map(Self.isTooLarge) == true
            let listAsked = ContinuousClock.now
            let snapshot: Data
            // Which read made the tree this bind publishes as the whole list (`onTree`), for the log.
            var listPath = "pages"
            if let asked = prepared.since {
                // The setup asked what changed since the channel before: merged into the rows held,
                // the list is whole with no page read. A Mac that could not answer (`since_stale`:
                // it restarted, or more changed than it keeps), or rows that do not add up, read it
                // as pages from the first.
                var caught: WorkspaceProjection.CaughtUp = .stale
                if let before, let listed {
                    caught = await Self.merged(listed, from: asked, into: before, macID: macID, ms: setupMs, at: "bind", always: true)
                } else {
                    Self.noteCursor(nil, macID: macID)
                }
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                // A Mac that could not answer the place (it restarted) is told which rows are held.
                if case .stale = caught, let before { caught = await caughtUpHolding(client, before, at: "bind") }
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                switch caught {
                // `behind`: the rows held, in the Mac's order; the refresh after this bind asks the rest.
                case .whole(let merged, _), .behind(let merged, _):
                    snapshot = merged
                    listPath = "since"
                case .stale, .unchanged: snapshot = try await firstList(nil, pages: setup.pages, from: client)
                }
            } else if let merged = await caughtUpAtBind(client, before, first: listed, snapshots: makesSnapshots) {
                snapshot = merged
                listPath = "catch_up"
            } else if let listed, !(prepared.paged || tooLarge) {
                // Asked with no `limit`: the daemon answers every row, or `too_large` (read as pages).
                snapshot = listed
                listPath = "one_reply"
            } else {
                snapshot = try await firstList(listed, pages: setup.pages || tooLarge, from: client)
            }
            Self.listLog.notice("workspaces bind: whole list ms=\(Self.milliseconds(since: listAsked), privacy: .public) bytes=\(snapshot.count, privacy: .public) since_setup_ms=\(Self.milliseconds(since: prepared.startedAt), privacy: .public) path=\(listPath, privacy: .public) asked_paged=\(prepared.paged, privacy: .public) mac_pages=\(setup.pages, privacy: .public)")
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            loads.mark(macID: macID, .applyStart)
            let next = try await projection.reset(snapshot: snapshot, macID: macID,
                                                  previous: previous,
                                                  agents: agents, activity: activity, arrangement: arrangement)
            loads.mark(macID: macID, .applyEnd)
            let cursorNow = await projection.cursor
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            listedRows = projection
            Self.noteCursor(cursorNow, macID: macID)
            // Setup subscribed before its list. Replay every setup event;
            // reply arrival is not a watermark for the captured snapshot.
            discardBeforeSnapshot()
            dropPendingPublication()
            tree = next
            lastError = nil
            initializing = false
            onTree?(next)
            onTerminalOutput?(nil)
            drain()
            loads.mark(macID: macID, .live)
            let rows = next.workspaces.reduce(0) { $0 + ($1.macID == macID ? 1 : 0) }
            // The Mac's own order and pins follow in one more round trip.
            Task {
                // The load ends once those reads are in: they hold "Updating…" too.
                defer { loads.finish(macID: macID, outcome: .complete, rows: rows) }
                guard self.client === client else { return }
                await refresh()
            }
        } catch {
            loads.finish(macID: macID, outcome: .failed, reason: "list")
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            initializing = false
            lastError = LinkController.reason(error)
            let keptPages: Int = listResume?.count ?? 0
            log.error("daemon bind failed: \(String(describing: error), privacy: .public) since_setup_ms=\(Self.milliseconds(since: prepared.startedAt), privacy: .public) pages_kept=\(keptPages, privacy: .public)")
            drain()
        }
    }

    /// Marks acpmux sessions with open permissions (workspace "Needs you"), and
    /// what each open ask is when the phone has seen it (`waitingFor`), and each chat's
    /// title (`chatTitles`: an unnamed chat tab and its workspace read as it).
    public func setPending(_ pending: [String: Bool], waitingFor: [String: WorkspaceTab.WaitingFor] = [:],
                           chatTitles: [String: String] = [:]) {
        guard agents.pending != pending || agents.waitingFor != waitingFor || agents.chatTitles != chatTitles else { return }
        agents.pending = pending
        agents.waitingFor = waitingFor
        agents.chatTitles = chatTitles
        pendingChanged = true
        drain()
    }

    /// The line goes (a redial, a link that closes, a setup that failed): the one place that hands
    /// on what the line had not delivered, under one rule. What goes to this line's consumers goes
    /// only while no other line holds the Mac's rows (`owns`); a line writes only to its own
    /// projection (each bind makes a new one).
    /// - The frame's rows, already mapped, go out now, on this line, before its serial moves.
    /// - The chats' asks the session hands over (`onLineGoing`) that no drain mapped go out next
    ///   (`handOnAsks`), unless another line binds first: that line's list maps them from the same
    ///   roster.
    /// - A drain or a list still in its projection call is cancelled; the call lands on the
    ///   projection this line leaves (`lineWork`).
    /// - Events still queued are dropped: the next line's list and agent read carry their state.
    private func stopUpdates() {
        onLineGoing?()
        // The chats' asks no drain mapped (`setPending`).
        let asksWaiting = pendingChanged
        addLineWork([updateTask, refreshTask].compactMap { $0 })
        setupTask?.cancel()
        setupTask = nil
        eventTask?.cancel()
        settleTask?.cancel()
        settleTask = nil
        refreshTask?.cancel()
        updateTask?.cancel()
        eventTask = nil
        refreshTask = nil
        refreshRuns = nil
        updateTask = nil
        queued.removeAll()
        snapshotSequence = 0
        arrangementSequence = 0
        pendingChanged = false
        // The frame's gathered events are in the projection already: `tree` keeps them, so a
        // redial whose list answers `unchanged` keeps the newest tree, not the one before them. Its
        // rows reach the store now, with its agent flag, on this connection: a row that changed in
        // that frame shows its last state while the Mac is away, and an ask the person answered in
        // the terminal resolves (the next connection's first sight of the agent is no change, so
        // only this one can tell). A frame that also changed which rows exist goes as rows too: the
        // store updates the rows it holds and skips the others (`AppStore.updateWorkspaces`), and
        // the next bind's first list brings the membership. Never `onTree`: a live list arriving
        // (the store marks the Mac's data live), wrong for a line that is going.
        if let pending = pendingPublication {
            pendingPublication = nil
            tree = pending.tree
            if let onRows {
                publications += 1
                rowsAheadOfTree = pending.topology || topologyHeld
                onRows(pending.tree, pending.changedWorkspaceIDs, pending.agentChanged)
                rowsAheadOfTree = false
            }
        }
        // The line is gone: its frames, and anything that names it, no longer own the rows.
        topologyHeld = false
        heldForMotionSince = nil
        connectionSerial += 1
        forgetAllExits()
        if asksWaiting { handOnAsks() }
        initializing = false
    }

    /// The bound channel closed under this sync while it was bound (2026-11-28: the Mac's daemon
    /// dropped the phone's connection when a 505 KB list could not drain over a stalled link).
    /// Before, the dead client stayed bound: the list stopped updating, `daemon` stayed set, so
    /// the Mac still read as connected, and every folder tap failed at once on the closed channel
    /// ("Couldn't expand …") until the link itself dropped. Now the sync unbinds (edits wait for
    /// a channel instead of failing on this one) and asks for a new channel (`onChannelLost`).
    private func channelClosed(_ closed: DaemonClient, owner: any MacLink) async {
        guard client === closed else { return }
        // Who closed it and why (the Mac's daemon dropping a connection it could not write to, the
        // link's own "not read" rule, the Mac's host): the code the close came with.
        let by: LinkError? = closed.closedBy
        let code: String = by?.code ?? "none"
        let why: String = by?.message ?? ""
        log.error("daemon channel closed under the workspaces list code=\(code, privacy: .public) reason=\(why, privacy: .public)")
        lostTo = by
        await closeFailedClient(closed)
        onChannelLost?(owner)
    }

    /// The chats' asks the line handed on as it went: mapped on the projection it left and their rows
    /// published to its consumers, only while no other line has bound since (`owns`): checked as
    /// the write is sent, and again before the rows go out. A line that binds first maps the asks
    /// in its own list, from the same roster.
    private func handOnAsks() {
        guard tree != nil else { return }
        let line = connectionSerial
        let projection = projection
        addLineWork([Task { [weak self] in
            // Checked as the write is sent, with the roster the line has then.
            guard let self, owns(line) else { return }
            let roster = agents
            let seen = activity
            let update = try? await projection.updateAgents(agents: roster, activity: seen)
            guard let update, owns(line) else { return }
            tree = update.tree
            publications += 1
            // Never with the agent flag: the Feed reads that as this connection's agents, and the
            // line it came on is gone.
            onRows?(update.tree, update.changedWorkspaceIDs, false)
        }])
    }

    /// Whether the Mac's rows are still `line`'s: no line went and none bound since it was named.
    private func owns(_ line: Int) -> Bool { connectionSerial == line }

    /// Adds `tasks` to the lines' last writes (`lineWork`).
    private func addLineWork(_ tasks: [Task<Void, Never>]) {
        guard !tasks.isEmpty else { return }
        let earlier = lineWork
        lineWork = Task {
            await earlier?.value
            for task in tasks { await task.value }
        }
    }

    /// Setup can fail after the client has started its reader. Clear the
    /// current owner before awaiting close so a retry cannot inherit the
    /// failed reader or its queued events.
    private func closeFailedClient(_ candidate: DaemonClient) async {
        if self.client === candidate {
            self.client = nil
            stopUpdates()
        }
        await candidate.close()
    }

    private func receive(_ event: DaemonEvent, sequence: UInt64, from client: DaemonClient, exited: DaemonEvent.SurfaceEnd? = nil) {
        guard self.client === client else { return }
        if let exited { noteExited(exited) }
        enqueue(event, sequence: sequence)
    }

    /// A close event, read against the tree on screen before the list without it arrives.
    private func noteClose(_ delta: DaemonTreeDelta) {
        // The newest tree this phone holds: a frame's publication not handed on yet is newer.
        guard let onClosed, let current = pendingPublication?.tree ?? self.tree else { return }
        let closes = current.closes(of: delta)
        guard !closes.isEmpty else { return }
        let now = Date()
        forgetExits(before: now.addingTimeInterval(-Self.exitPairing))
        let exited = Set(closes.tabs.keys.filter { tab in current.surfaces[tab].map { exitedSurfaces[$0] != nil } ?? false })
        for (tab, workspace) in closes.tabs {
            guard let surface = current.surfaces[tab] else { continue }
            if exited.contains(tab) {
                // Said with its close: the list without it says nothing more (`noteExitCloses`).
                exitedSurfaces[surface] = nil
            } else {
                closedByEvent[surface] = (tab, workspace, now)
            }
        }
        onClosed(closes, exited)
    }

    /// A program ended on the Mac (`surface-exited`). A terminal the Mac's daemon runs itself says
    /// its tab's close first and this after: when its program ended by itself (`end.kind`
    /// `exited`), that is why it closed (close on exit). A close kills its program too (a signal):
    /// that says nothing more. One the Mac hosts says this first and then lists the tree without
    /// the tab, with no close event: the list without it says it (`noteExitCloses`).
    private func noteExited(_ end: DaemonEvent.SurfaceEnd) {
        let now = Date()
        forgetExits(before: now.addingTimeInterval(-Self.exitPairing))
        if let closed = closedByEvent.removeValue(forKey: end.surface) {
            if end.endedByItself { onClosed?(DaemonCloses(tabs: [closed.tab: closed.workspace]), [closed.tab]) }
            return
        }
        // A host the Mac lost keeps its tabs: nothing closes after it.
        guard !end.hostLost else { return }
        exitedSurfaces[end.surface] = now
    }

    /// A line going takes its programs' ends with it: the next line's first list is read on its own.
    private func forgetAllExits() {
        exitedSurfaces = [:]
        closedByEvent = [:]
    }

    private func forgetExits(before cutoff: Date) {
        if !exitedSurfaces.isEmpty { exitedSurfaces = exitedSurfaces.filter { $0.value > cutoff } }
        if !closedByEvent.isEmpty { closedByEvent = closedByEvent.filter { $0.value.at > cutoff } }
    }

    /// The tree after a program's end, in place of the one before: a tab whose program ended and
    /// that the list no longer has closed on exit (the Mac said no close event for it), with its
    /// workspace when that went too (its last tab).
    private func noteExitCloses(from old: DaemonTree, to new: DaemonTree) {
        forgetExits(before: Date().addingTimeInterval(-Self.exitPairing))
        guard let onClosed, !exitedSurfaces.isEmpty else { return }
        let closes = old.exitCloses(to: new, exited: Set(exitedSurfaces.keys))
        guard !closes.isEmpty else { return }
        for tab in closes.tabs.keys { if let surface = old.surfaces[tab] { exitedSurfaces[surface] = nil } }
        onClosed(closes, Set(closes.tabs.keys))
    }

    func handle(_ event: DaemonEvent) { enqueue(event, sequence: nil) }

    /// One line of the daemon's event stream, read as the line's task reads it (tests).
    func receiveLine(_ line: Data) {
        let event = DaemonEvent.parse(line)
        readReasons.line(line, coarse: event == .treeChanged, macID: macID)
        if event == .treeChanged, let exited = DaemonEvent.surfaceEnd(line) { noteExited(exited) }
        enqueue(event, sequence: nil)
    }

    /// Returns once every queued event has been applied to the projection (tests).
    func waitForUpdates() async {
        await lineWork?.value
        var awaited: Task<Void, Never>?
        while let task = updateTask ?? refreshTask, task != awaited {
            awaited = task
            await task.value
        }
    }

    /// An event at a wire position, as the daemon's stream delivers it (tests).
    func handle(_ event: DaemonEvent, sequence: UInt64) { enqueue(event, sequence: sequence) }

    private func enqueue(_ event: DaemonEvent, sequence: UInt64?) {
        guard event != .other else { return }
        if case .delta(let delta) = event, delta.kind.isClose { noteClose(delta) }
        if case .surfaceOutput(let surface) = event {
            terminalOutput(surface)
            return
        }
        if case .macStarting(let starting) = event {
            onMacStarting?(starting)
            return
        }
        let entry = QueuedEvent(event: event, sequence: sequence)
        // An event the latest snapshot covers is dropped before it counts for anything: a stale
        // title recorded as the surface's last one hid the next real event with the same text.
        guard !isBeforeSnapshot(entry) else { return }
        switch event {
        case .titleChanged(let surface, let title):
            // A title set again to the same text is not activity, and applying it
            // republished the workspace for nothing.
            guard titles.updateValue(title, forKey: surface) != title else {
                titleEventsIgnored += 1
                return
            }
            activity[surface] = Date()
        case .resubscribe:
            // Title events may have been lost: the next one is news whatever it says.
            titles = [:]
        default:
            break
        }
        queued.append(entry)
        drain()
    }

    private func terminalOutput(_ surface: Int) {
        guard let onTerminalOutput, let tree else { return }
        if tabsBySurface == nil {
            var map: [Int: [String]] = [:]
            for (tab, surface) in tree.surfaces { map[surface, default: []].append(tab) }
            tabsBySurface = map
        }
        for tab in tabsBySurface?[surface] ?? [] { onTerminalOutput(tab) }
    }

    private func isBeforeSnapshot(_ entry: QueuedEvent) -> Bool {
        guard let sequence = entry.sequence else { return false }
        switch entry.event {
        case .agentChanged: return false
        case .treeChanged: return sequence <= arrangementSequence
        // Memory-only notification text and subscription loss aren't in a tree.
        case .notification, .resubscribe: return false
        // Told apart by its revision, not its place: rows at or below the document held change
        // nothing, and rows dropped would leave it behind the Mac's until the next change.
        case .sidebarDocument: return false
        // As the document's rows: told apart by its revision (`PersonalRowsFollow`).
        case .personalRows: return false
        default: return sequence <= snapshotSequence
        }
    }

    private func discardBeforeSnapshot() {
        queued.removeAll(where: isBeforeSnapshot)
    }

    /// Whether an event goes to the projection in a run with the ones around it: the ones that
    /// change rows. The others take a step of their own (a notification and a coarse change ask
    /// for the list again, a resubscribe asks the Mac first).
    private nonisolated static func batches(_ event: DaemonEvent) -> Bool {
        switch event {
        case .titleChanged, .agentChanged, .delta: true
        default: false
        }
    }

    /// Events in one run at most: what a busy 10,000-row Mac sends in a few frames.
    static let batchLimit = 512
    /// Runs of events sent to the projection (tests).
    @ObservationIgnored private(set) var eventRuns = 0

    /// A long list (`pacedTopologyRows` or more) with a publication waiting for its frame: the
    /// next run of events waits for that frame too. Each run costs one copy of the whole list
    /// (the tree it changes is the one the last publication holds) and the last tree's release:
    /// a few a frame on a 10,000-row Mac kept a core busy and the list behind. The screen shows
    /// one state a frame, and events that wait meanwhile supersede each other (`EventQueue`).
    /// Only while the frame that will publish is this line's: a frame that never publishes holds
    /// nothing back.
    private var holdsForFrame: Bool {
        guard let pending = pendingPublication, pendingSerial == connectionSerial else { return false }
        return pending.tree.workspaces.count >= Self.pacedTopologyRows
    }
    /// The line whose frame publishes `pendingPublication` (`holdsForFrame`).
    @ObservationIgnored private var pendingSerial = -1

    private func drain() {
        guard !initializing, refreshTask == nil, updateTask == nil, let client else { return }
        guard !holdsForFrame else { return }
        let projection = projection
        updateTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.client === client { updateTask = nil } }
            do {
                // (A long list: one run a frame, `holdsForFrame`. The frame's publication drains again.)
                while self.client === client, refreshTask == nil, !Task.isCancelled, !holdsForFrame {
                    if pendingChanged {
                        pendingChanged = false
                        let update = try await projection.updateAgents(agents: agents, activity: activity)
                        guard self.client === client, !Task.isCancelled else { return }
                        if let update { publish(update, agentChanged: true) }
                    } else if let first = queued.popFirst() {
                        let event = first.event
                        var agentChanged = false
                        if Self.batches(event) {
                            // The events waiting go to the projection in one call (`Batch`), as far
                            // as the first that needs a step of its own.
                            var run = [first]
                            while run.count < Self.batchLimit, let next = queued.popFirst(if: Self.batches) { run.append(next) }
                            for entry in run {
                                // (A title was stamped as activity when it arrived: `enqueue`.)
                                guard case .agentChanged(let surface, let state, let agent, let updatedAt, let harnessSession) = entry.event
                                else { continue }
                                if updatedAt == nil, agents.bySurface[surface]?.state != state { activity[surface] = Date() }
                                let next = AgentState(state: state, agent: agent, updatedAt: updatedAt, harnessSession: harnessSession)
                                notePrompt(surface, from: agents.bySurface[surface], to: next)
                                agents.bySurface[surface] = next
                                agentChanged = true
                            }
                            eventRuns += 1
                            let batch = await projection.apply(run.map(\.event), agents: agents, activity: activity)
                            guard self.client === client, !Task.isCancelled else { return }
                            if let update = batch.update { publish(update, agentChanged: agentChanged) }
                            if let failure = batch.failure {
                                // The event that could not be applied asks for the list again, as it
                                // did by itself; the ones after it wait for that list.
                                queued.putBack(Array(run.dropFirst(batch.applied + 1)))
                                throw failure
                            }
                            continue
                        }
                        switch event {
                        case .titleChanged, .agentChanged, .delta:
                            // In a run, above.
                            break
                        case .notification(let post):
                            onNotification?(post)
                        case .treeChanged:
                            // A line that follows both replies is told each change of them: nothing to read.
                            if reads.coarseEventReads {
                                arrangementStale = true
                                readReasons.stale("coarse_event")
                            } else {
                                settleCheck(client)
                            }
                        case .sidebarDocument(let line):
                            if settleTask != nil { settleCheck(client) }
                            try await mergeDocument(line, from: client, into: projection)
                            guard self.client === client, !Task.isCancelled else { return }
                            continue
                        case .personalRows(let line):
                            if settleTask != nil { settleCheck(client) }
                            try await mergePersonal(line, from: client, into: projection)
                            guard self.client === client, !Task.isCancelled else { return }
                            continue
                        case .resubscribe:
                            arrangementStale = true
                            readReasons.stale("resubscribe")
                            // Rows may have been lost with the subscription.
                            reads.documentStale = true
                            _ = try await client.request("subscribe", params: ["tree_events": "deltas"])
                            await onResumed?(.resubscribed)
                            // Only the line that holds the rows asks its terminals to read again.
                            guard self.client === client, !Task.isCancelled else { return }
                            onTerminalOutput?(nil)
                        default:
                            break
                        }
                        let update = try await projection.apply(event, agents: agents, activity: activity)
                        guard self.client === client, !Task.isCancelled else { return }
                        if let update { publish(update, agentChanged: agentChanged) }
                    } else {
                        return
                    }
                }
            } catch {
                guard self.client === client, !Task.isCancelled else { return }
                // The current drain ends before the refresh waits for it.
                Task {
                    guard self.client === client else { return }
                    await refresh()
                }
            }
        }
    }

    /// The Mac's rule (`AgentRoster.startsPromptedTurn`): an agent that starts working, not one
    /// resuming from an approval, began a turn the person prompted. The report has no source,
    /// so a hook's repeated `working` with a new time counts as the Mac counts it.
    nonisolated static func startsPromptedTurn(from old: AgentState?, to new: AgentState) -> Bool {
        guard new.state == "working" else { return false }
        if old?.state == "working" { return new.updatedAt != nil && old?.updatedAt != new.updatedAt }
        return old?.state != "blocked"
    }

    private func notePrompt(_ surface: Int, from old: AgentState?, to new: AgentState) {
        guard Self.startsPromptedTurn(from: old, to: new) else { return }
        let at = new.updatedAt ?? Date()
        lastPromptAt[surface] = max(lastPromptAt[surface] ?? at, at)
    }

    /// One live event's update, gathered into the next display frame's publication: a busy Mac
    /// sends hundreds of title and agent events a second, and each one published on its own ran
    /// the store, the lists and the Feed's derived state once per event, on the main thread,
    /// while the person scrolled. The screen shows at most one state a frame, so the store gets
    /// at most one publication a frame, of every row that changed since the last.
    private func publish(_ update: WorkspaceProjection.Update, agentChanged: Bool) {
        lastError = nil
        if var pending = pendingPublication {
            pending.tree = update.tree
            pending.changedWorkspaceIDs.formUnion(update.changedWorkspaceIDs)
            pending.agentChanged = pending.agentChanged || agentChanged
            pending.topology = pending.topology || update.topology
            // Two updates' rows: the newer tree has them all, read there.
            pending.changedRows = nil
            pendingPublication = pending
            return
        }
        pendingPublication = PendingPublication(tree: update.tree, changedWorkspaceIDs: update.changedWorkspaceIDs,
                                                agentChanged: agentChanged, topology: update.topology,
                                                changedRows: update.changedRows)
        let serial = connectionSerial
        pendingSerial = serial
        nextFrame { [weak self] in
            guard let self, owns(serial) else { return }
            flushPublication()
        }
    }

    /// Publishes what the frame gathered (`publish`): its newest tree, and the rows changed since
    /// the last publication, or the whole tree when any of them changed topology.
    // perf-hot: 1/frame workspace-sync-publish
    func flushPublication() {
        guard let pending = pendingPublication else { return }
        pendingPublication = nil
        publications += 1
        // The tree before this one, kept until every reader below has the new one, then let go
        // off the main thread (`letGo`).
        var replaced = tree
        tree = pending.tree
        deliver(pending)
        Self.letGo(&replaced)
        // The events a long list held for this frame (`holdsForFrame`).
        if !queued.isEmpty || pendingChanged { drain() }
    }

    /// Lets a long list's replaced tree go off the main thread. The projection copied its rows
    /// for the tree after it, so this was the last hold on them: releasing 10,000 rows, each
    /// with its titles and tabs, took a few milliseconds of every frame a busy Mac changed.
    private nonisolated static func letGo(_ tree: inout DaemonTree?) {
        guard let held = tree, held.workspaces.count >= pacedTopologyRows else { return }
        tree = nil
        Task.detached(priority: .utility) { _ = held }
    }

    /// Hands the frame's publication to the readers: its rows, or its whole tree.
    private func deliver(_ pending: PendingPublication) {
        publishedRows = pending.changedRows
        defer { publishedRows = nil }
        if !pending.topology, !topologyHeld, let onRows {
            onRows(pending.tree, pending.changedWorkspaceIDs, pending.agentChanged)
            return
        }
        // A long list's whole tree goes out at most once an interval (`topologyInterval`). Until
        // then the rows the store holds take their changes as rows (it skips the ones it does
        // not hold, as when a line goes: `stopUpdates`), and the newest tree follows.
        let now = clock()
        let wait = lastTopologyAt + Self.topologyInterval(rows: pending.tree.workspaces.count) - now
        // Its interval is over (or it has none), and the list moves too fast to read: it waits
        // for the list to slow (`waitsForMotion`).
        let forMotion = wait <= 0 && onRows != nil && waitsForMotion(now)
        if wait > 0 || forMotion, let onRows {
            if !pending.changedWorkspaceIDs.isEmpty || pending.agentChanged {
                rowsAheadOfTree = true
                onRows(pending.tree, pending.changedWorkspaceIDs, pending.agentChanged)
                rowsAheadOfTree = false
            }
            if forMotion { armMotionCheck() }
            guard !topologyHeld else { return }
            topologyHeld = true
            heldTopologies += 1
            guard !forMotion else { return }
            let serial = connectionSerial
            after(wait) { [weak self] in
                guard let self, owns(serial) else { return }
                flushHeldTopology()
            }
            return
        }
        topologyHeld = false
        heldForMotionSince = nil
        lastTopologyAt = clock()
        onTree?(pending.tree)
    }

    /// Whether a whole tree due now waits for the list to slow: while the person moves it too
    /// fast to read (`movesFast`), for at most `ListMotion.longestHold` from the first wait.
    private func waitsForMotion(_ now: TimeInterval) -> Bool {
        guard movesFast() else { return false }
        guard let since = heldForMotionSince else {
            heldForMotionSince = now
            motionHolds += 1
            return true
        }
        return now - since < ListMotion.longestHold
    }

    /// One check at a time for the list having slowed (a tree that waits is flushed by it).
    private func armMotionCheck() {
        guard !motionCheckArmed else { return }
        motionCheckArmed = true
        let serial = connectionSerial
        after(Self.motionCheck) { [weak self] in
            guard let self else { return }
            motionCheckArmed = false
            guard owns(serial) else { return }
            flushHeldTopology()
        }
    }

    /// The whole tree a long list held back (`flushPublication`), with everything since.
    func flushHeldTopology() {
        guard topologyHeld, let tree else { return }
        if waitsForMotion(clock()) {
            armMotionCheck()
            return
        }
        topologyHeld = false
        heldForMotionSince = nil
        lastTopologyAt = clock()
        publications += 1
        // What the next frame has gathered since follows at that frame, as rows or held in turn.
        onTree?(tree)
    }

    /// A list of this many workspaces or more paces its whole-tree publications.
    nonisolated static let pacedTopologyRows = 1_000
    /// The least time between two whole-tree publications of a list of `rows` workspaces. A whole
    /// tree costs the main thread a pass over every row in the store, the lists' inbox and the
    /// Feed (a frame or more at 10,000 rows), and a busy Mac opens, closes and moves workspaces
    /// several times a second: each one published on its own dropped frames under a moving list.
    /// The wait grows with the list, so that work stays a bounded share of the main thread
    /// whatever its length: none under 1,000 rows, a second at 10,000 and beyond. The first change
    /// after a quiet interval goes out at once.
    nonisolated static func topologyInterval(rows: Int) -> TimeInterval {
        rows < pacedTopologyRows ? 0 : min(1, Double(rows) / 10_000)
    }

    /// Hands a part of the line's first list on, while the line is still the bound one and holds
    /// no whole tree.
    private func showFirstRows(_ part: DaemonTree, of client: DaemonClient) {
        guard self.client === client, tree == nil, pendingPublication == nil else { return }
        WorkspaceListLoadRecorder.shared.mark(macID: macID, .firstRows)
        onFirstRows?(part)
    }

    /// What a paged read calls with the pages read so far (`wholeList`'s `firstRows`), for a line
    /// with no tree yet: one that holds a tree keeps showing it until the whole new one is read.
    private func firstRowsHandler(for client: DaemonClient) -> (@Sendable (Data) async -> Void)? {
        guard tree == nil, pendingPublication == nil, onFirstRows != nil else { return nil }
        let (macID, agents, activity, arrangement) = (self.macID, self.agents, self.activity, self.arrangement)
        return { [weak self] rows in
            // Mapped here, off the main actor, as the projection maps the whole tree.
            guard var part = try? DaemonTree(reply: rows, macID: macID, agents: agents, activity: activity) else { return }
            part.apply(arrangement)
            await self?.showFirstRows(part, of: client)
        }
    }

    /// Where this line's paged read is, kept for the next line of the same Mac to go on from
    /// (`WholeListResume`): only while `client` is still the line, so a line that went says nothing.
    private func resumeSaver(for client: DaemonClient) -> @Sendable (WholeListResume?) async -> Void {
        { [weak self] resume in await self?.saveResume(resume, from: client) }
    }

    private func saveResume(_ resume: WholeListResume?, from client: DaemonClient) {
        guard self.client === client else { return }
        listResume = resume
    }

    /// The line's first list when its setup asked for the first page (`Prepared.paged`): the pages
    /// after `first`, each part handed on as it comes (`onFirstRows`), joined into the whole tree.
    private func firstList(_ first: Data?, pages: Bool, from client: DaemonClient) async throws -> Data {
        // The Mac does not page (an older build runs there): a whole tree it answered anyway (it
        // ignored the `limit`) is the list; a refusal of the field is read again as one reply.
        guard pages else {
            if let first, let whole = Page(first), whole.next == nil { return first }
            return try await client.requestReceiving("list-workspaces").data
        }
        // Typed one by one: the one-expression form crashed the compiler's type checker on iOS
        // ("failed to produce diagnostic for expression", kit run 48061278809).
        let takesKnown: Bool = daemonCapabilities?.contains(Self.knownCapability) == true
        var fields: [String: Any] = [:]
        if takesKnown { fields["known"] = [String: Any]() }
        let params: Data = try JSONSerialization.data(withJSONObject: fields)
        // A Mac that cuts its pages from one snapshot is read that way. The setup's first page was
        // sent before the Mac said so, without `snapshot`: `wholeList` asks for the first page again
        // when that page has more after it (it was shown already, through `firstRows`).
        let snapshots: Bool = daemonCapabilities?.contains(Self.snapshotCapability) == true
        let resume: WholeListResume? = freshResume
        let saved: @Sendable (WholeListResume?) async -> Void = resumeSaver(for: client)
        let firstRows: (@Sendable (Data) async -> Void)? = firstRowsHandler(for: client)
        // The pages are read on the list's own channel, off the stream the chat and terminals share.
        let reader = listPages(for: client)
        do {
            // The bind shows this list and then refreshes: that refresh asks what changed while the
            // pages were read (`catchUpLater`), so the rows are not held back for it.
            let whole: Data = try await Self.wholeList(params: params, pages: true, snapshots: snapshots, first: first,
                                                       resume: resume, macID: macID, window: Self.listWindow,
                                                       catchUpLater: true, saved: saved,
                                                       firstRows: firstRows, request: reader.page)
            await endListPages(reader.lane)
            return whole
        } catch {
            await endListPages(reader.lane)
            throw error
        }
    }

    /// The Macs whose daemon paged `list-workspaces` at their last setup (`list-workspaces-page-v1`
    /// in its `identify`), and those whose daemon did not, by Mac id. Kept across launches: a cold
    /// launch's first list is the one that matters.
    ///
    /// A setup is one write sent before the Mac says what it serves, so a Mac the phone has not
    /// seen yet is asked for the first page too (2026-12-07): a Mac that pages answers 64 KiB, and an
    /// older one answers its whole tree anyway or refuses the field, and `firstList` reads it whole
    /// then. Before, a first connection asked for the whole tree in one reply: 5.6 MB for a Mac of
    /// 1,280 workspaces, which over cellular never came within the setup's bound.
    nonisolated static let pagedMacsKey = "cmuxMobile.workspaces.pagedMacs"
    nonisolated static let unpagedMacsKey = "cmuxMobile.workspaces.unpagedMacs"
    nonisolated static let pagedMacsLimit = 64

    /// Forgets every Mac's paging record (sign-out: the next account's Macs are asked afresh).
    nonisolated static func forgetAllPages(in record: WorkspacePagesRecord = .standard) {
        pagesLock.withLockUnchecked {
            record.defaults.removeObject(forKey: pagedMacsKey)
            record.defaults.removeObject(forKey: unpagedMacsKey)
            record.defaults.removeObject(forKey: snapshotMacsKey)
        }
    }

    /// Whether the next setup with `macID` asks for the list's first page: unless its daemon did
    /// not page at the last setup. The developer switch `workspaces.firstList` set to `whole` keeps
    /// the one-reply list, to compare the two.
    nonisolated static func listsFirstPage(_ macID: String, in record: WorkspacePagesRecord = .standard) -> Bool {
        guard UserDefaults.standard.string(forKey: "devswitch.workspaces.firstList") != "whole" else { return false }
        return record.defaults.stringArray(forKey: unpagedMacsKey)?.contains(macID) != true
    }

    /// Whether `macID`'s daemon paged at an earlier setup, so it takes `known` too (a daemon that pages
    /// is new enough). A Mac not seen yet is asked for its first page with `limit` alone: an older
    /// daemon refuses `known` (its Mac lane does not take the field from a phone), and a setup is sent
    /// before the Mac says what it serves (`WorkspaceSyncKnownTests.anOlderDaemonNeverGetsKnown`).
    nonisolated static func pagedBefore(_ macID: String, in record: WorkspacePagesRecord = .standard) -> Bool {
        record.defaults.stringArray(forKey: pagedMacsKey)?.contains(macID) == true
    }

    /// The setup's `list-workspaces` for its first page.
    nonisolated static func firstPageParams(known: Bool) -> [String: Any] {
        known ? ["known": [String: Any](), "limit": wholeListPageLimit] : ["limit": wholeListPageLimit]
    }

    nonisolated static func notePages(_ pages: Bool, macID: String, in record: WorkspacePagesRecord = .standard) {
        note(macID, in: pagedMacsKey, pages, of: record)
        note(macID, in: unpagedMacsKey, !pages, of: record)
    }

    /// One writer at a time: the record is one array a key, read, changed and written back, and two
    /// lines (a Mac's bind and another's, or a removed Mac's forgetting) wrote over each other's
    /// entry when they did so at once.
    // lint:allow lock - a read and a write of one defaults array; nothing waits inside.
    nonisolated static let pagesLock = OSAllocatedUnfairLock()

    nonisolated static func note(_ macID: String, in key: String, _ listed: Bool, of record: WorkspacePagesRecord) {
        pagesLock.withLockUnchecked {
            let defaults = record.defaults
            var macs = defaults.stringArray(forKey: key) ?? []
            guard macs.contains(macID) != listed else { return }
            macs.removeAll { $0 == macID }
            if listed { macs.append(macID) }
            if macs.count > pagedMacsLimit { macs.removeFirst(macs.count - pagedMacsLimit) }
            defaults.set(macs, forKey: key)
        }
    }

    /// Forgets what the phone learned about `macID`'s paging (a removed Mac, tests).
    nonisolated static func forgetPages(macID: String, in record: WorkspacePagesRecord = .standard) {
        note(macID, in: pagedMacsKey, false, of: record)
        note(macID, in: unpagedMacsKey, false, of: record)
        noteSnapshots(false, macID: macID, in: record)
    }

    /// A whole tree (a list or a bind) replaces what the frame gathered: it holds every row.
    private func dropPendingPublication() {
        pendingPublication = nil
        topologyHeld = false
        heldForMotionSince = nil
    }

    private nonisolated static func decodeSetup(_ replies: [Result<Data, any Error>]) throws
        -> (identity: String?, capabilities: Set<String>?, agents: AgentStates, listsKnown: Bool, pages: Bool) {
        _ = try check(replies[0].get())
        let identify = try check(replies[1].get())["data"] as? [String: Any]
        _ = try check(replies[2].get())
        var agents = AgentStates()
        if let reply = try? check(replies[3].get()), let list = (reply["data"] as? [String: Any])?["agents"] as? [[String: Any]] {
            for agent in list {
                if let surface = agent["surface"] as? Int { agents.bySurface[surface] = AgentState(json: agent) }
            }
        }
        let identity = identify.map { "\($0["app"] as? String ?? "cmux-tui") \($0["version"] as? String ?? "") protocol \($0["protocol"] as? Int ?? 0)" }
        // A daemon whose readable answer lists none serves none of them: an empty set. An answer
        // that can't be read (no object, a list that isn't one of names) says nothing of what it
        // serves: nil, as before the setup answered (``daemonCapabilities``).
        let listed: [String]? = switch identify?["capabilities"] {
        case nil: identify == nil ? nil : []
        case let names as [String]: names
        default: nil
        }
        let capabilities = listed ?? []
        return (identity, listed.map(Set.init), agents, capabilities.contains(Self.knownCapability),
                capabilities.contains(Self.pagesCapability))
    }

    /// Asks the Mac for its whole list, every row anew: a row's tabs could not be read back from
    /// this phone's disk (`WorkspacePayloads.onLost`), and each row of a new list holds its own.
    public func listWhole() async {
        await projection.forgetKnown()
        await refresh()
    }

    /// Lists the Mac again and returns once a list that started after this call has answered (or
    /// failed, or the line went). `joining`: a list already out will do (pull to refresh: the
    /// events after that list's position keep the rows current, so a second list adds nothing).
    ///
    /// Lists coalesce (``ListRuns``): the lists asked for while one is out share one more, and a
    /// caller waits for at most the list out and that one. Before, every caller waited for the
    /// task's whole chain, which grew by one list for each list asked for while another was out
    /// (chats, creation, arrangement): a pull that joined it on a busy Mac waited tens of seconds.
    public func refresh(joining: Bool = false) async {
        if let runs = refreshRuns {
            await runs.wait(for: runs.ask(joining: joining))
            return
        }
        guard let client, !initializing else { return }
        let projection = projection
        let runs = ListRuns()
        let first = runs.ask(joining: joining)
        let task = Task { [weak self] in
            // Every caller still waiting goes on once the task ends, however it ends.
            defer { runs.end() }
            guard let self else { return }
            // Let a delta already being mapped commit before replacing its snapshot.
            await updateTask?.value
            await onResumed?(.listWaited)
            defer {
                // This task's lists, not a later one's: a bind of the same client is a new line
                // whose own task this one must not clear.
                if refreshRuns === runs {
                    refreshTask = nil
                    refreshRuns = nil
                    drain()
                }
            }
            // The catch-up before this one left the Mac's order naming a row not held yet (`behind`).
            var behind = false
            while runs.wantsAnother {
                // A list whose line went while it waited clears nothing: a list asked for then is
                // the next line's. Cancelled too: a bind of the same client is a new line.
                guard self.client === client, !Task.isCancelled else { return }
                runs.start()
                do {
                    let reloadArrangement = arrangementStale
                    let arrangementCoveredThrough = await client.receivedPosition
                    guard self.client === client, !Task.isCancelled else { return }
                    // Locally injected invalidations have no wire position;
                    // only those already queued before capture are covered.
                    if reloadArrangement {
                        queued.removeAll { $0.event == .treeChanged && $0.sequence == nil }
                    }
                    await loadArrangementIfStale(client)
                    let coveredThrough = await client.receivedPosition
                    // What the phone holds goes back as `known` ({} before a whole list gave
                    // a revision), so a current tree costs the daemon's ~300-byte `unchanged`
                    // answer instead of the whole tree (1.7 MB at 1,000 workspaces).
                    let held = listsKnown ? await projection.known : nil
                    let sendsKnown = listsKnown
                    // A big Mac's whole tree comes as pages (`WholeListPages`), each counting its
                    // deadline from the last bytes received: one 1.3 MB line took 18-60 s over a
                    // relay, past the fixed 15 s deadline, and held every other request on the
                    // link behind it.
                    let params = try JSONSerialization.data(withJSONObject: Self.listParams(known: held, sendsKnown: sendsKnown))
                    // A line with no tree yet (its setup's list failed) shows the pages as they come.
                    let firstRows = firstRowsHandler(for: client)
                    // Typed one by one, as in `firstList` (the one-expression form crashed the type checker).
                    let resume: WholeListResume? = freshResume
                    let saved: @Sendable (WholeListResume?) async -> Void = resumeSaver(for: client)
                    // The first request (with `known`) stays on this channel; pages go on the list's own.
                    let reader = listPages(for: client)
                    // Pages cut from one snapshot when the Mac says it makes them (`snapshotList`).
                    let snapshots: Bool = daemonCapabilities?.contains(Self.snapshotCapability) == true
                    // A phone that holds the Mac's rows and a place in its changes asks what changed
                    // past it (`catchUp`): a few rows, not the whole list again.
                    var caught: WorkspaceProjection.CaughtUp = snapshots ? try await catchUp(client, projection) : .stale
                    // A place the Mac cannot answer (it restarted): told which rows are held, it
                    // sends the ones that differ (`caughtUpHolding`), not the list.
                    if snapshots, case .stale = caught { caught = await caughtUpHolding(client, projection, at: "refresh") }
                    // A row the Mac's order names and the next catch-up does not bring either is
                    // not one on its way: the list is read whole.
                    if case .behind = caught, behind {
                        await projection.forgetCursor()
                        Self.noteCursor(nil, macID: macID)
                        caught = .stale
                    }
                    if case .behind = caught { behind = true } else { behind = false }
                    guard self.client === client, !Task.isCancelled else {
                        await endListPages(reader.lane)
                        return
                    }
                    let reply: Data
                    var unchanged = false
                    switch caught {
                    case .unchanged:
                        unchanged = true
                        reply = Data()
                        await endListPages(reader.lane)
                    case .whole(let merged, _):
                        reply = merged
                        await endListPages(reader.lane)
                    case .behind(let merged, _):
                        // The rows held, in the Mac's order, drawn now; the row still missing comes
                        // with one more catch-up, from the place this one gave, right after it.
                        reply = merged
                        await endListPages(reader.lane)
                        _ = runs.ask(joining: false)
                    case .stale:
                        do {
                            reply = try await Self.wholeList(params: params, pages: listsPages, snapshots: snapshots, resume: resume,
                                                             macID: macID, window: Self.listWindow, saved: saved,
                                                             firstRows: firstRows, request: reader.page)
                            await endListPages(reader.lane)
                        } catch {
                            await endListPages(reader.lane)
                            throw error
                        }
                        unchanged = sendsKnown && Self.isUnchanged(reply)
                    }
                    guard self.client === client, !Task.isCancelled else { return }
                    if unchanged {
                        let next = await projection.rearrange(arrangement)
                        let cursorNow = await projection.cursor
                        guard self.client === client, !Task.isCancelled else { return }
                        snapshotSequence = coveredThrough
                        if reloadArrangement { arrangementSequence = arrangementCoveredThrough }
                        discardBeforeSnapshot()
                        lastError = nil
                        listedRows = projection
                        Self.noteCursor(cursorNow, macID: macID)
                        if let next {
                            dropPendingPublication()
                            tree = next
                            onTree?(next)
                        } else {
                            // The phone's projection is current: publish what the frame
                            // gathered now, so a caller of `listNow` reads it in `tree`.
                            flushPublication()
                        }
                        runs.finish()
                        continue
                    }
                    let next = try await projection.reset(snapshot: reply, macID: macID,
                                                          previous: pendingPublication?.tree.workspaces ?? tree?.workspaces ?? [], agents: agents,
                                                          activity: activity, arrangement: arrangement)
                    let cursorNow = await projection.cursor
                    guard self.client === client, !Task.isCancelled else { return }
                    snapshotSequence = coveredThrough
                    if reloadArrangement { arrangementSequence = arrangementCoveredThrough }
                    discardBeforeSnapshot()
                    dropPendingPublication()
                    tree = next
                    lastError = nil
                    listedRows = projection
                    Self.noteCursor(cursorNow, macID: macID)
                    onTree?(next)
                    runs.finish()
                } catch {
                    guard self.client === client, !Task.isCancelled else { return }
                    lastError = LinkController.reason(error)
                    log.error("list-workspaces failed: \(String(describing: error), privacy: .public)")
                    return
                }
            }
        }
        refreshTask = task
        refreshRuns = runs
        await runs.wait(for: first)
    }

    /// Coalesces with an in-flight list and requires a new list after it, so a
    /// caller that just changed topology sees its own change without stale publication.
    @discardableResult
    public func listNow() async throws -> DaemonTree {
        guard let client else { throw DaemonReplyError(message: "Not connected") }
        await refresh()
        guard self.client === client else { throw DaemonReplyError(message: "Not connected") }
        // Events applied before the list may still wait for the frame; the caller reads them now.
        // After the check: a line that went publishes nothing.
        flushPublication()
        guard let tree else { throw DaemonReplyError(message: "Not connected") }
        if let lastError { throw DaemonReplyError(message: lastError) }
        return tree
    }

    /// Reads the order and pins again on the next list (after the phone's own pin or move).
    /// The document is read whole then: the phone shows its own change with the list that
    /// follows it, not when the change's rows arrive.
    public func invalidateArrangement() {
        arrangementStale = true
        readReasons.stale("own_change")
        reads.documentStale = true
    }

    /// The backstop of a coarse event that read nothing (`ArrangementReads.coarseEventReads`): once
    /// the Mac's stream has been quiet for `arrangementSettleDelay`, the list asks `list-personal`
    /// with the revision it holds. A Mac whose personal state is the one held answers `unchanged`
    /// in about a hundred bytes; any other answer is the whole reply, drawn as after any read. So a
    /// personal change the Mac sent no event for is on the phone a few seconds after the Mac goes
    /// quiet, where before it came with the coarse event's own read.
    ///
    /// After the quiet, not at the event: the Mac app's add is two personal commits around its
    /// `tree-changed`, and a read between them is a whole reply the second event does not follow.
    /// Each event of the arrangement that arrives meanwhile starts the wait again.
    private func settleCheck(_ client: DaemonClient) {
        settleTask?.cancel()
        let delay = arrangementSettleDelay
        // task-owner: one wait per line, replaced by the next event, cancelled with the line (`stopUpdates`).
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.client === client else { return }
            settleTask = nil
            arrangementStale = true
            readReasons.stale("settle_check")
            await refresh()
        }
    }

    /// The document's rows from the Mac (`sidebar-doc-changed`): merged into the document held
    /// (Rust), and the list rearranged, as after a whole read. Rows that do not follow what is
    /// held throw, and the list is asked again with the document whole.
    private func mergeDocument(_ line: Data, from client: DaemonClient, into projection: WorkspaceProjection) async throws {
        // No document followed on this line (yet): the coarse event after this one reads it.
        guard let follower = reads.follower else { return }
        let held = arrangement
        let merged = await Task.detached { () -> (step: SidebarDocumentFollower.Step, arrangement: SidebarArrangement?) in
            let step = follower.apply(line)
            guard case .applied(let document) = step, let held else { return (step, nil) }
            return (step, ArrangementReads.arrangement(held, document: document))
        }.value
        guard self.client === client, !Task.isCancelled else { return }
        switch merged.step {
        case .held:
            return
        case .applied(let document):
            if let next = merged.arrangement {
                reads.document = document
                documentEventsMerged += 1
                arrangement = next
                // As a list answered `unchanged` with a new arrangement (`refresh`).
                let tree = await projection.rearrange(next)
                guard self.client === client, !Task.isCancelled else { return }
                if let tree {
                    dropPendingPublication()
                    self.tree = tree
                    onTree?(tree)
                }
                return
            }
            // Merged, but not a document this build draws from: read it again.
            fallthrough
        case .reread:
            reads.follower = nil
            reads.documentStale = true
            arrangementStale = true
            readReasons.stale("document_rows")
            throw DaemonReplyError(message: "sidebar document rows do not follow the document held")
        }
    }

    /// The person's order changed on the Mac and the event says how (`personal-changed` with a
    /// change set): merged into the `list-personal` reply held (Rust), and the list rearranged, as
    /// after a whole read. An event that does not follow the reply held, or carries no change set
    /// (a group, profile or pin change), throws: the list is asked again and the reply read whole,
    /// as every `personal-changed` was before.
    private func mergePersonal(_ line: Data, from client: DaemonClient, into projection: WorkspaceProjection) async throws {
        guard let follower = reads.personalFollower, let held = arrangement else {
            // No reply followed on this line (yet): as the coarse event.
            arrangementStale = true
            readReasons.stale("personal_no_follower")
            throw DaemonReplyError(message: "no list-personal reply is followed on this line")
        }
        let takesKnown: Bool = daemonCapabilities?.contains(ArrangementReads.personalKnownCapability) == true
        let merged = await Task.detached { () -> (step: PersonalRowsFollow.Step, arrangement: SidebarArrangement?, known: ArrangementReads.PersonalKnown?) in
            let step = follower.apply(line)
            guard case .applied(let reply) = step else { return (step, nil, nil) }
            return (step, ArrangementReads.arrangement(held, personal: reply), takesKnown ? ArrangementReads.PersonalKnown(reply: reply) : nil)
        }.value
        guard self.client === client, !Task.isCancelled else { return }
        switch merged.step {
        case .held:
            return
        case .applied(let reply):
            if let next = merged.arrangement {
                reads.personal = reply
                reads.personalKnown = merged.known
                personalEventsMerged += 1
                arrangement = next
                // As a list answered `unchanged` with a new arrangement (`refresh`).
                let tree = await projection.rearrange(next)
                guard self.client === client, !Task.isCancelled else { return }
                if let tree {
                    dropPendingPublication()
                    self.tree = tree
                    onTree?(tree)
                }
                return
            }
            // Merged, but not a reply this build draws from: read it again.
            fallthrough
        case .reread:
            // The follower may be ahead of or behind the reply held: the whole read makes a new one.
            readReasons.stale(ArrangementReadReasons.personalReread(line, held: reads.personalKnown?.revision))
            reads.personalFollower = nil
            reads.personalKnown = nil
            arrangementStale = true
            throw DaemonReplyError(message: "personal-changed does not follow the list-personal reply held")
        }
    }

    /// Reads the Mac's personal order and pinned tiles when a change may have
    /// moved them. A Mac without either keeps the daemon's order and pin flags.
    private func loadArrangementIfStale(_ client: DaemonClient) async {
        guard arrangementStale else { return }
        arrangementStale = false
        // As large as a whole list (1.9 MB on a Mac with a long history): its deadline counts
        // from the last bytes received.
        let loads = WorkspaceListLoadRecorder.shared
        let loadMac = macID
        // A Mac that takes `known` answers `unchanged` in a few bytes when its personal state is
        // the one held (`ArrangementReads`).
        let takesKnown: Bool = daemonCapabilities?.contains(ArrangementReads.personalKnownCapability) == true
        let heldPersonal: Data? = reads.personal
        let heldKnown: ArrangementReads.PersonalKnown? = heldPersonal == nil ? nil : reads.personalKnown
        let personalSent = ContinuousClock.now
        let personalReply = try? await client.requestReceiving(
            "list-personal", params: ArrangementReads.personalParams(known: heldKnown, takesKnown: takesKnown))
        if let personalReply {
            loads.request(macID: loadMac, cmd: "list-personal", sent: personalSent, firstByte: personalReply.firstByteAt,
                          lastByte: personalReply.receivedAt, wireBytes: personalReply.wireBytes, bytes: personalReply.data.count)
        }
        let personalKept: Bool = heldKnown != nil && personalReply.map { Self.isUnchanged($0.data) } == true
        let personal: Data? = personalKept ? heldPersonal : personalReply?.data
        // The reply's follower: the one held while the Mac says the reply held is its own, a new
        // one for a reply read whole.
        let followsPersonal: Bool = daemonCapabilities?.contains(ArrangementReads.personalDeltasCapability) == true
            && ArrangementReads.capabilities().contains(ArrangementReads.personalDeltasCapability)
        let heldPersonalFollower: PersonalRowsFollow? = personalKept ? reads.personalFollower : nil
        // The document: the one its follower holds, unless it must be read (no follower, a lost
        // subscription, the phone's own change, rows that did not follow).
        let follows: Bool = daemonCapabilities?.contains(ArrangementReads.documentDeltasCapability) == true
            && !ArrangementReads.capabilities().isEmpty
        let heldFollower: SidebarDocumentFollower? = follows && !reads.documentStale ? reads.follower : nil
        var document: Data? = heldFollower == nil ? nil : reads.document
        var layout: Data?
        let readsDocument: Bool = document == nil
        if readsDocument {
            let documentSent = ContinuousClock.now
            document = try? await client.resourceRequest("sidebar.get", deadline: .seconds(10))
            loads.read(macID: loadMac, "sidebar.get", sent: documentSent, bytes: document?.count ?? 0)
            // The Mac's old layout gives the pins only when it answers no document.
            let read: Data? = document
            if await Task.detached(operation: { !ArrangementReads.isDocument(read) }).value {
                let layoutSent = ContinuousClock.now
                layout = try? await client.resourceRequest("sidebar_layout.get", deadline: .seconds(10))
                loads.read(macID: loadMac, "sidebar_layout.get", sent: layoutSent, bytes: layout?.count ?? 0)
            }
        }
        let whole: (personal: Data?, layout: Data?, document: Data?) = (personal, layout, document)
        let made = await Task.detached { () -> (arrangement: SidebarArrangement, known: ArrangementReads.PersonalKnown?, follower: SidebarDocumentFollower?,
                                                personalFollower: PersonalRowsFollow?) in
            let arrangement = Self.arrangement(personal: whole.personal, layout: whole.layout, document: whole.document)
            // What the new personal reply says of itself, and a follower of the new document.
            let known = personalKept ? heldKnown : (takesKnown ? whole.personal.flatMap { ArrangementReads.PersonalKnown(reply: $0) } : nil)
            let follower = readsDocument
                ? (follows && arrangement.documentRows != nil ? whole.document.flatMap { SidebarDocumentFollower(reply: $0) } : nil)
                : heldFollower
            let personalFollower = followsPersonal && arrangement.rows != nil
                ? heldPersonalFollower ?? whole.personal.flatMap { PersonalRowsFollow(reply: $0) } : nil
            return (arrangement, known, follower, personalFollower)
        }.value
        // Bound to another Mac meanwhile: not this one's.
        guard self.client === client else { return }
        reads.personal = personal
        reads.personalKnown = made.known
        reads.personalFollower = made.personalFollower
        reads.document = made.follower == nil ? nil : document
        reads.follower = made.follower
        reads.documentStale = false
        arrangement = made.arrangement
        readReasons.read(macID: loadMac, personalBytes: personalReply?.data.count, unchanged: personalKept, documentRead: readsDocument)
    }

    /// The Mac's order, groups, rooms and pins from `list-personal`, `sidebar.get` and
    /// `sidebar_layout.get` replies; a missing or failed one leaves its part empty. Pins come
    /// from the sidebar document when the Mac answers one (its old layout is frozen then).
    nonisolated static func arrangement(personal: Data?, layout: Data?, document: Data? = nil) -> SidebarArrangement {
        var next = SidebarArrangement()
        if let personal, let reply = try? check(personal) {
            next.rows = SidebarArrangement.rows(personal: reply)
            next.groups = SidebarArrangement.groups(personal: reply)
            next.rooms = SidebarArrangement.rooms(personal: reply)
            next.roomPins = SidebarArrangement.roomPins(personal: reply)
        }
        if let document, let reply = try? checkResource(document), let doc = SidebarArrangement.document(reply) {
            next.pins = doc.pins
            next.documentItems = doc.items
            next.documentRows = doc.rows
            next.documentGroups = doc.groups
        } else if let layout, let reply = try? checkResource(layout) {
            next.pins = SidebarArrangement.pins(layout: reply)
        }
        return next
    }

    /// Throws a `cmux.protocol/2` failure; returns the response object.
    @discardableResult
    nonisolated static func checkResource(_ line: Data) throws -> [String: Any] {
        let object = (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
        guard object["ok"] as? Bool == true else {
            let error = object["error"] as? [String: Any]
            throw DaemonReplyError(message: error?["message"] as? String ?? "request failed", code: error?["code"] as? String)
        }
        return object
    }

    /// The list capabilities this phone asks for: each unless its developer switch turns it off
    /// (`workspaces.omitEmpty`, `workspaces.slim`), to compare the same phone and Mac without it.
    nonisolated static func listCapabilities(_ defaults: UserDefaults = .standard) -> [String] {
        var words: [String] = []
        if defaults.string(forKey: "devswitch.workspaces.omitEmpty") != "off" { words.append(omitEmptyCapability) }
        let slim = defaults.string(forKey: "devswitch.workspaces.slim")
        if slim != "off" { words.append(slimRowsCapability) }
        // Both: a daemon that knows the second answers it, an older one the first.
        if slim != "off", slim != "v1" {
            words.append(slimRowsV2Capability)
            // Its rows with their digests (`WorkspaceSync+Held.swift`), unless `workspaces.have` is off.
            if defaults.string(forKey: "devswitch.workspaces.have") != "off" { words.append(rowDigestCapability) }
        }
        return words
    }

    /// The daemon channel's open args: deflate unless `workspaces.deflate` is off.
    nonisolated static func channelArgs(_ defaults: UserDefaults = .standard) -> [String: String] {
        defaults.string(forKey: "devswitch.workspaces.deflate") == "off" ? [:] : DeflatedMessage.channelArgs
    }

    /// The client capability that asks for `list-workspaces` rows without their empty fields.
    nonisolated static let omitEmptyCapability = "list-workspaces-omit-empty-v1"
    /// The client capability that asks for slim `list-workspaces` rows: every workspace, screen, pane and
    /// tab with only the fields `DaemonTree` and `WorkspaceProjection` read (cmux-tui `tree_json::slim_fields`).
    nonisolated static let slimRowsCapability = "list-workspaces-slim-v1"
    /// The second slim row (cmux-tui `tree_json::slim2_fields`): the slim row without each terminal's identity
    /// (`terminal_id`, `terminal_incarnation`, `terminal_resource_id`), `short_id` and `content_resource_id`, and with
    /// a parked tab as the tab it becomes. A terminal the Mac starts lazily changes no row of it (after a daemon
    /// restart those rows were 249 KB of catch-up for 1,002 workspaces). The phone names a tab's terminal by the
    /// tab instead (`DaemonTree.terminalTabs`, `terminalByTabCapability`).
    nonisolated static let slimRowsV2Capability = "list-workspaces-slim-v2"
    /// The daemon's capability for `resolve-terminal {tab}`: where a tab is now and the terminal it shows.
    nonisolated static let terminalByTabCapability = "terminal-by-tab-v1"

    /// The daemon's capability for `known` on `list-workspaces`.
    nonisolated static let knownCapability = "list-workspaces-known-v1"
    /// The daemon's capability for `limit` and `after` pages of `list-workspaces`.
    nonisolated static let pagesCapability = "list-workspaces-page-v1"
    /// The daemon's capability for `snapshot` pages and the `since` catch-up of `list-workspaces`
    /// (`WorkspaceSync.snapshotList`). An older daemon refuses both fields, so neither is sent to it.
    nonisolated static let snapshotCapability = "list-workspaces-snapshot-v1"

    /// `list-workspaces`' params: the held tree as `known` (`{}` before a revision) when the
    /// daemon takes it, else none. Built off the main actor so the dictionary starts in its own
    /// region and can be sent to the client.
    nonisolated static func listParams(known held: WorkspaceProjection.KnownTree?, sendsKnown: Bool) -> [String: Any] {
        guard sendsKnown else { return [:] }
        var known: [String: Any] = [:]
        if let held { known = held.params }
        return ["known": known]
    }

    /// Whether `reply` is the daemon's `{"unchanged": true}` answer to a `known` (the held
    /// tree is current). Only a short line can be one, so a whole tree is not parsed twice.
    nonisolated static func isUnchanged(_ reply: Data) -> Bool {
        guard reply.count < 4096,
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              object["ok"] as? Bool != false else { return false }
        let data = object["data"] as? [String: Any] ?? object
        return data["unchanged"] as? Bool == true
    }

    /// Throws a daemon error line; returns the parsed reply object.
    @discardableResult
    nonisolated static func check(_ reply: Data) throws -> [String: Any] {
        let object = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any]) ?? [:]
        if object["ok"] as? Bool == false {
            throw DaemonReplyError(message: object["error"] as? String ?? "request failed", code: object["error_code"] as? String)
        }
        return object
    }
}

/// The wait of a long list's held tree (`WorkspaceSync.flushPublication`).
///
/// The timer runs in the run loop's default mode: it does not fire while a finger scrolls a list
/// (the tracking mode), so the pass over every row a whole tree costs waits for the scroll to
/// rest, as UIKit's own timers do. A second timer, in every mode, bounds the wait: a list
/// scrolled without a rest still gets the Mac's new, closed and moved workspaces within
/// `scrollingFactor` waits.
@MainActor
enum HeldTreeTimer {
    static let scrollingFactor = 4.0

    @MainActor private final class Once {
        var work: (@MainActor () -> Void)?
        var timers: [Timer] = []
        func run() {
            guard let work else { return }
            self.work = nil
            for timer in timers { timer.invalidate() }
            timers = []
            work()
        }
    }

    static func schedule(_ seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        let once = Once()
        once.work = work
        let atRest = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { once.run() } }
        let bound = Timer(timeInterval: seconds * scrollingFactor, repeats: false) { _ in MainActor.assumeIsolated { once.run() } }
        once.timers = [atRest, bound]
        RunLoop.main.add(atRest, forMode: .default)
        RunLoop.main.add(bound, forMode: .common)
    }
}

extension WorkspaceSync {
    /// What the phone's `daemon` line lists in `set-client-info`; a `catch-up` lists the same
    /// for its own read, so its tree reads as this line's does.
    nonisolated static let clientCapabilities = ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1",
                                                omitEmptyCapability, slimRowsCapability]

    /// Where a `catch-up` starts: the held tree's `known`, the line position its answer will
    /// cover (taken before the channel opens, as ``refresh()`` takes it before its list), and
    /// the line it starts on (`line`), whose answer it is. Nil while the line sets up or lists,
    /// or on a daemon that does not take `known`: today's list answers then.
    func catchUpStart() async -> (known: WorkspaceProjection.KnownTree?, coveredThrough: UInt64, line: Int)? {
        guard let client, !initializing, refreshTask == nil, listsKnown else { return nil }
        let line = connectionSerial
        // The line's projection, named with it: a test that binds another line at `named` still
        // reads this line's `known`.
        let projection = projection
        let known = await projection.known
        return (known, await client.receivedPosition, line)
    }

    /// Applies a `catch-up` reply's tree (`data`, the daemon's `list-workspaces` answer) as
    /// ``refresh()`` applies its own list's: `unchanged` keeps the tree and orders it again, a
    /// whole tree replaces it. Only on the line the catch-up started on (`line`, from
    /// ``catchUpStart()``): on a newer line (a redial while it read, which the foreground return
    /// both catches up and does) its tree is older than that line's own list, and its
    /// `coveredThrough` counts the old line's wire, so on the new line's count it would drop
    /// the events below it. The line is checked as it starts and again after each await (`owns`;
    /// a line that still owns the rows still has its client).
    ///
    /// False when it was not applied: the line changed, as it starts the line is setting up or a
    /// list is running, or a whole tree failed to parse. A list that ran and ended since
    /// ``catchUpStart()`` is not seen. The foreground caller then lists, on the line that holds the
    /// rows; the relay's caller ignores it.
    @discardableResult
    func applyCatchUp(_ data: Data, unchanged: Bool, coveredThrough: UInt64, line: Int) async -> Bool {
        guard owns(line), !initializing, refreshTask == nil else { return false }
        let projection = projection
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            await updateTask?.value
            guard owns(line), !Task.isCancelled else { return false }
            // As in `refresh()`: the tree this applies replaces what the frame gathered, which
            // the next frame would otherwise publish over it.
            if unchanged {
                let next = await projection.rearrange(arrangement)
                guard owns(line), !Task.isCancelled else { return false }
                snapshotSequence = max(snapshotSequence, coveredThrough)
                discardBeforeSnapshot()
                lastError = nil
                if let next {
                    dropPendingPublication()
                    tree = next
                    onTree?(next)
                } else {
                    flushPublication()
                }
                return true
            }
            do {
                let next = try await projection.reset(snapshot: data, macID: macID,
                                                      previous: pendingPublication?.tree.workspaces ?? tree?.workspaces ?? [],
                                                      agents: agents, activity: activity, arrangement: arrangement)
                guard owns(line), !Task.isCancelled else { return false }
                snapshotSequence = max(snapshotSequence, coveredThrough)
                discardBeforeSnapshot()
                dropPendingPublication()
                tree = next
                lastError = nil
                onTree?(next)
                return true
            } catch {
                log.error("catch-up tree: \(String(describing: error), privacy: .public)")
                return false
            }
        }
        let runs = ListRuns()
        _ = runs.ask(joining: false)
        runs.start()
        refreshRuns = runs
        refreshTask = Task { [weak self] in
            _ = await task.value
            runs.finish()
            guard let self else { runs.end(); return }
            if refreshRuns === runs {
                refreshTask = nil
                refreshRuns = nil
                // Refresh callers that arrived during cache application share one following
                // list and wait for it, using the current list-coalescing implementation.
                if runs.wantsAnother, owns(line) {
                    await refresh()
                    runs.start()
                    runs.finish()
                } else {
                    drain()
                }
            }
            runs.end()
        }
        return await task.value
    }
}

/// Where the phone keeps what it learned of each Mac's list: whether its daemon pages
/// (`WorkspaceSync.pagedMacsKey`, `unpagedMacsKey`) and makes snapshots (`snapshotMacsKey`), by Mac
/// id. The app's is its standard defaults, under the same keys as before.
///
/// A coordinator is given its own in tests. Before, every coordinator in a process read and wrote
/// the standard defaults: a test's Mac `m1` that pages lost its entry to another suite's `m1` that
/// does not, bound at the same moment, and its next setup asked for the whole list in one reply
/// (`WorkspacesChannelLostTests`, 2026-12-14: one row of 60 published as the list).
public struct WorkspacePagesRecord: @unchecked Sendable {
    let defaults: UserDefaults

    public init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    public static let standard = WorkspacePagesRecord(.standard)
}
