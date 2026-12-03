import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation
import OSLog
import Synchronization

private let log = Logger(subsystem: "dev.cmux.mobile", category: "daemon")

/// Keeps the connected Mac's workspaces in step with its cmux-tui daemon
/// over the link's `daemon` channel: declare capabilities, subscribe, list,
/// then apply deltas off the main actor. Reconnects, gaps and unsupported
/// events recover through a coalesced full snapshot.
@MainActor
@Observable
public final class WorkspaceSync {
    public private(set) var tree: DaemonTree? {
        didSet { tabsBySurface = nil }
    }
    public private(set) var identity: String?
    /// What the phone shows of this Mac (the tree, its activity times, its
    /// order and pins) is the last link's: unbound, or bound again and its
    /// first answer not in yet. Kept on screen meanwhile, never cleared, and
    /// replaced by the new link's values as they arrive (Leo, 2026-11-22:
    /// "shit shouldnt somehow instantly dissipate after i navigate away for
    /// like one second").
    public private(set) var isStale = false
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

    @ObservationIgnored public var onTree: (@MainActor (DaemonTree) -> Void)?
    /// Metadata-only changes; consumers can update just these workspace rows.
    @ObservationIgnored public var onRows: (@MainActor (DaemonTree, Set<String>, Bool) -> Void)?
    /// A notification was posted on the Mac (terminal agents, `cmux notify`).
    @ObservationIgnored public var onNotification: (@MainActor (NotificationPost) -> Void)?
    /// A terminal tab drew output on the Mac (`surface-output`), or (nil) any
    /// may have: the event stream started again, so output in between was not
    /// heard. Grid cards read the Mac's screen only after this.
    @ObservationIgnored public var onTerminalOutput: (@MainActor (String?) -> Void)?
    /// The tabs of each surface in `tree`, built on the first output after it changes.
    @ObservationIgnored private var tabsBySurface: [Int: [String]]?
    private var client: DaemonClient?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>?
    /// The setup's arrangement answers, still coming when its list bound (`bind`): the next
    /// refresh takes them (`loadArrangementIfStale`) instead of asking for them again.
    @ObservationIgnored private var setupArrangement: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    /// The projection the current line maps into (tests read it to see who writes to it).
    @ObservationIgnored private(set) var projection = WorkspaceProjection()
    private struct QueuedEvent {
        var event: DaemonEvent
        var sequence: UInt64?
    }
    @ObservationIgnored private var queued: [QueuedEvent] = []
    /// Events received before the latest snapshot request are covered by it.
    /// Events received during capture must replay, even before its reply:
    /// the daemon writes subscription events from a separate thread. Tests set it.
    @ObservationIgnored var snapshotSequence: UInt64 = 0
    /// Coarse changes can affect arrangement as well as the tree. Their
    /// coverage starts before the arrangement requests, not before the list.
    @ObservationIgnored private var arrangementSequence: UInt64 = 0
    @ObservationIgnored private var pendingChanged = false
    /// Live updates waiting for the next display frame (`publish`).
    private struct PendingPublication {
        var tree: DaemonTree
        var changedWorkspaceIDs: Set<String>
        var agentChanged: Bool
        var topology: Bool
    }
    @ObservationIgnored private var pendingPublication: PendingPublication?
    /// Runs a publication at the next display frame (tests run it by hand).
    @ObservationIgnored var nextFrame: @MainActor (@escaping @MainActor () -> Void) -> Void = NextDisplayFrame.schedule
    /// Live publications made (tests: at most one a frame).
    @ObservationIgnored private(set) var publications = 0
    /// Runs as the daemon line goes (`stopUpdates`): the session hands over what it gathered for
    /// its own next frame (the chats' asks, `MacSession`), for the line to hand on.
    @ObservationIgnored var onLineGoing: (@MainActor () -> Void)?
    /// The last writes of the lines that went, to the projections they left, still running: a
    /// drain's, a list's or a catch-up's projection call in flight as its line went (cancelled, but
    /// the call lands), and the mapping of the chats' asks the line handed on (`handOnAsks`). A
    /// line that takes such a projection back (`bind`, a list answered `unchanged`) waits for them
    /// first, then reads what the projection holds.
    @ObservationIgnored private var lineWork: Task<Void, Never>?
    /// Where a handed-on write is (`handOnAsks`): checked and about to go to the projection actor,
    /// or landed with its rows not yet out. Tests hold the line that went at either step, as the
    /// actor hop or a main actor busy with a queued bind would.
    enum HandOnStep { case checked, written }
    @ObservationIgnored var onHandOn: (@MainActor (HandOnStep) async -> Void)?
    /// Where a catch-up is: its line named, about to read where it starts (`catchUpStart`); its
    /// turn come after the drain before it (`applyCatchUp`); or its projection call landed, about
    /// to touch the rows. Tests bind a newer line at each step, as a redial does while the main
    /// actor or the projection actor is busy.
    enum CatchUpStep: Sendable { case named, waited, landed }
    @ObservationIgnored var onCatchUp: (@MainActor (CatchUpStep) async -> Void)?
    /// Where a list's tree is read back for `noteHeld`: a hop to the projection actor between the
    /// list and its rows, in the setup's list or a `refresh()`. Tests bind another line there, as a
    /// redial queued on the main actor would.
    enum HeldRead { case setup, refresh }
    @ObservationIgnored var onReadingHeld: (@MainActor (HeldRead) async -> Void)?
    /// Where a line's task resumes after an await a redial can cross: a drain's `subscribe`
    /// answered (the Mac's event stream overflowed), or a list that waited for the drain before it
    /// (`startRefresh`). Tests bind another line there, as a redial queued on the main actor would.
    enum Resumed { case resubscribed, listWaited }
    @ObservationIgnored var onResumed: (@MainActor (Resumed) async -> Void)?
    /// Runs as a bind's held path is about to wait for the lines that went (tests).
    @ObservationIgnored var onTakingBack: (@MainActor () -> Void)?
    /// The line is setting up: its setup batch is out and its first list not yet shown (tests).
    var isSettingUp: Bool { initializing }
    /// The chats' open asks and titles as the rows map them (`setPending`; tests).
    var chatAsks: (pending: [String: Bool], titles: [String: String]) { (agents.pending, agents.chatTitles) }
    /// Observed: `isBound` reads it, and the edit rights on `isBound` (`LiveWorkspaceCreationBackend.canCreate`)
    /// must redraw the pages that read them when a setup answers. Ignored, a page that read only
    /// the rights (panes, screens, tab groups, tab order) stayed read-only after each redial until
    /// something else it read changed (review M1 of #66704).
    private var initializing = false
    @ObservationIgnored private var dirty = false
    /// The daemon takes `known` on `list-workspaces` (`list-workspaces-known-v1` in its
    /// `identify`): a list then answers `unchanged` when the held tree is current. An older
    /// daemon (and the Mac lane in front of it, which refuses a field it does not know) never gets it.
    @ObservationIgnored private var listsKnown = false
    /// The daemon pages `list-workspaces` (`list-workspaces-page-v1`): the whole tree is then read
    /// as pages (``wholeList(params:pages:request:)``), never as one reply.
    @ObservationIgnored private var listsPages = false
    @ObservationIgnored private var agents = AgentStates()
    /// When each surface's agent last started a turn the person prompted (Jump to Last
    /// Prompt), kept across reconnects as the Mac's `AgentRoster.lastPromptBySurface` is.
    @ObservationIgnored public private(set) var lastPromptAt: [Int: Date] = [:]
    /// The Mac's sidebar order, groups and pins (`list-personal`, `sidebar_layout.get`),
    /// read again after a topology or personal change (`arrangementStale`).
    @ObservationIgnored public private(set) var arrangement: SidebarArrangement?
    @ObservationIgnored private var arrangementStale = true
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
    /// Which Macs take the first window (`ListFirstWindow`); tests use their own suite.
    @ObservationIgnored var firstWindowDefaults: UserDefaults = .standard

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

    /// Unbinds the list: its channel closes, its rows stay (marked stale), and no loss is said
    /// (`onChannelLost` is for a channel lost under the sync, not one it let go).
    public func unbind() async {
        await bind(line: nil, macID: "", cached: [])
    }

    /// A channel and the link it came on, or none (unbind).
    private func bind(line: (channel: any LinkChannel, owner: any MacLink)?, macID: String, cached: [Workspace]) async {
        stopUpdates()
        let oldClient = client
        client = nil
        let serial = connectionSerial
        // The activity times stay with the rows they date until the next
        // link's list replaces them: only the title repeats are per link.
        titles = [:]
        if tree != nil { isStale = true }
        if line == nil {
            lastError = nil
            identity = nil
        }
        if let oldClient { await oldClient.close() }
        guard let line else { return }
        let channel = line.channel
        guard connectionSerial == serial, !Task.isCancelled else {
            await channel.close(code: "eof", reason: "binding superseded")
            return
        }
        let prepared = await Self.prepare(channel, deviceID: deviceID, deviceName: deviceName,
                                          firstWindow: ListFirstWindow.honors(macID, defaults: firstWindowDefaults),
                                          macID: macID)
        guard connectionSerial == serial, !Task.isCancelled else {
            prepared.replies.cancel()
            prepared.arrangement.cancel()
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
        /// The setup's first `setupCount` answers (client info, identify, subscribe, agents, list).
        let replies: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>
        /// The arrangement's answers after them (`list-personal`, `sidebar_layout.get`, `sidebar.get`).
        let arrangement: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>
        /// The setup list carried `known` (`setupSendsKnown`).
        var sentKnown = false
        /// The setup list asked for the first window (`ListFirstWindow`).
        var sentFirstWindow = false
        /// The setup list sent the revision of the tree this process held for the Mac (`heldKnown`).
        var sentHeld: WorkspaceProjection.KnownTree?
    }

    /// The revision of the last whole tree each Mac's list gave this process, so the setup batch
    /// of the next link to that Mac (a redial: a foreground return, a network change) can send it
    /// as `known`. Written before `identify` answers, like `setupSendsKnown`.
    nonisolated static let heldKnown = Mutex<[String: WorkspaceProjection.KnownTree]>([:])

    /// Records what `projection` now holds for `macID` (nil: a list with no revision).
    nonisolated static func noteHeld(_ known: WorkspaceProjection.KnownTree?, macID: String) {
        heldKnown.withLock { $0[macID] = known }
    }

    /// Whether the last daemon this process identified takes `known` on `list-workspaces`.
    /// The setup batch is written before `identify` answers, so its list carries `known` (`{}`:
    /// the reply then has the tree's revision, and `refresh()`'s check after it costs the
    /// daemon's `unchanged` line, not the whole tree again) only on this word from the last
    /// connection. A Mac that refuses it gets its list again without it (`bind`).
    nonisolated static let setupSendsKnown = Mutex(false)

    /// Starts `channel`'s client and sends the whole setup in one write (one
    /// round trip, not eight): declare the client, identify, subscribe, list
    /// agents, list workspaces, then the Mac's order and pins (`list-personal`,
    /// `sidebar_layout.get`), so the first list drawn is already the settled one
    /// (they came three serial round trips later from `refresh()`). The daemon answers a connection's lines in
    /// order; events after the subscribe wait in the client's stream. Does not
    /// wait for the answers (a Mac that pairs holds them until `auth` passes).
    /// With `firstWindow` (the Mac advertised `list-workspaces-page-v1` last time) the list
    /// is the first window only (`ListFirstWindow`); the whole tree follows after it is drawn.
    public nonisolated static func prepare(
        _ channel: any LinkChannel, deviceID: String, deviceName: String,
        firstWindow: Bool = false,
        macID: String? = nil,
        authorizationTimeout: Duration = LinkPairing.authorizationTimeout,
        replyTimeout: Duration = DaemonClient.defaultDeadline,
        sendsKnown: Bool? = nil
    ) async -> Prepared {
        let sendsKnown = sendsKnown ?? setupSendsKnown.withLock { $0 }
        // A redial to a Mac whose tree this process holds sends that tree's revision: a Mac
        // that has not changed answers `unchanged` and the phone keeps what it shows (no whole
        // tree, no first window) (Leo, 2026-11-24: "deltas can be sipped and maintained").
        let held = sendsKnown ? macID.flatMap { id in heldKnown.withLock { $0[id] } } : nil
        let listParams = held.map { Self.listParams(known: $0, sendsKnown: true) }
            ?? Self.setupListParams(sendsKnown: sendsKnown, firstWindow: firstWindow)
        let client = DaemonClient(channel: channel, orderedEvents: true)
        await client.start()
        // The setup's five answers bind the list; the arrangement's reads after them (`list-personal`,
        // 1.9 MB on a Mac with a long history, and the two sidebar documents) come on their own, so
        // a slow link draws and binds the list without waiting for them (`arrangement`).
        let batch = Task.detached { () -> (head: [Result<DaemonClient.ReceivedLine, any Error>],
                                           rest: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>) in
            let split = await client.requestsOrdered([
                ("set-client-info", [
                    "name": deviceName, "kind": "ios", "device_kind": "iphone", "device_name": deviceName, "device_id": deviceID,
                    // `page-tabs-v1`: the Mac's page tabs read as their page (a phone tab is a simulator tab).
                    "capabilities": WorkspaceSync.clientCapabilities,
                ]),
                ("identify", [:]),
                ("subscribe", ["tree_events": "deltas"]),
                ("list-agents", [:]),
                ("list-workspaces", listParams),
                ("list-personal", [:]),
            ], resources: [("sidebar_layout.get", [:]), ("sidebar.get", [:])], deadline: authorizationTimeout + replyTimeout,
               head: WorkspaceSync.setupCount)
            // This eager batch can be held behind auth's human approval. Only
            // setup gets that grace; subsequent daemon reads keep their normal bound.
            ConnectTimeline.shared.mark("first_daemon_response")
            return split
        }
        let replies = Task { await withTaskCancellationHandler { await batch.value.head } onCancel: { batch.cancel() } }
        let arrangement = Task { () -> [Result<DaemonClient.ReceivedLine, any Error>] in
            let rest = await batch.value.rest
            return await withTaskCancellationHandler { await rest.value } onCancel: { rest.cancel() }
        }
        return Prepared(client: client, replies: replies, arrangement: arrangement, sentKnown: sendsKnown,
                        sentFirstWindow: firstWindow && held == nil, sentHeld: held)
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
        // The same Mac's projection, kept for a setup list answered `unchanged`.
        let heldProjection = macID == self.macID && tree != nil ? projection : nil
        projection = WorkspaceProjection()
        let projection = projection
        // The same Mac again (a redial): its activity times, order and pins
        // stay, marked stale (`isStale`, `arrangementStale`), for the first
        // list to keep and the next reads to replace. Another Mac's never do.
        if macID != self.macID {
            activity = [:]
            arrangement = nil
        }
        if tree != nil { isStale = true }
        titles = [:]
        agents.bySurface = [:]
        arrangementStale = true
        listsKnown = false
        listsPages = false
        self.macID = macID
        let client = prepared.client
        self.client = client
        setupTask = prepared.replies
        // This line holds the rows from here: nothing the line before handed on runs after this.
        connectionSerial += 1
        let events = client.orderedEvents
        eventTask = Task.detached { [weak self] in
            for await line in events {
                guard !Task.isCancelled else { break }
                let event = DaemonEvent.parse(line.data)
                await self?.receive(event, sequence: line.sequence, from: client)
            }
            // The stream ends with its channel. An unbind of this sync's own cancels this task first.
            guard !Task.isCancelled else { return }
            await self?.channelClosed(client, owner: owner)
        }
        // Publish the new owner before closing the old one; close can suspend
        // while another bind arrives. Stale cleanup must never replace that owner.
        if let oldClient, oldClient !== client { await oldClient.close() }
        let head = await withTaskCancellationHandler {
            await prepared.replies.value
        } onCancel: {
            prepared.replies.cancel()
            prepared.arrangement.cancel()
        }
        // Bound again meanwhile (another link or Mac): this answer is stale.
        guard self.client === client, !Task.isCancelled else {
            prepared.arrangement.cancel()
            await closeFailedClient(client)
            return
        }
        setupTask = nil
        // The arrangement right behind the list on a fast link: the first list drawn is the
        // settled one. On a slow one the list binds and draws now (in the order the phone held,
        // or the Mac's), and the refresh after it takes the arrangement when it lands
        // (`setupArrangement`), never asking for it again.
        let promptArrangement = await Self.value(of: prepared.arrangement, within: Self.arrangementGrace)
        if promptArrangement == nil { setupArrangement = prepared.arrangement }
        let replies = head + (promptArrangement ?? [])
        guard self.client === client, !Task.isCancelled else {
            prepared.arrangement.cancel()
            await closeFailedClient(client)
            return
        }
        // A missing transport reply invalidates the subscription. A server's
        // explicit rejection is different: keep its live channel so a later
        // workspace event can recover the baseline without another bind.
        // The arrangement's two reads (after the setup's five) are best effort, as in `refresh()`.
        let transportError = replies.prefix(Self.setupCount).compactMap { result -> (any Error)? in
            if case .failure(let error) = result { return error }
            return nil
        }.first
        if let error = transportError {
            lastError = LinkController.reason(error)
            identity = nil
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
            listsKnown = setup.listsKnown
            listsPages = setup.pages
            Self.setupSendsKnown.withLock { $0 = setup.listsKnown }
            ListFirstWindow.note(macID, honors: setup.pages, defaults: firstWindowDefaults)
            // A reconnect's list counts a prompt only by its own time (a turn already running
            // when the link came back is not a new prompt at the moment it is seen).
            for (surface, state) in setup.agents.bySurface where state.updatedAt != nil {
                notePrompt(surface, from: agents.bySurface[surface], to: state)
            }
            agents.bySurface = setup.agents.bySurface
            if replies.count >= Self.setupCount + 2, case .success(let personal) = replies[Self.setupCount],
               case .success(let layout) = replies[Self.setupCount + 1] {
                // Read on this connection after the subscribe: events before the first of the
                // replies are already in it. The document (third) is best effort: an older Mac refuses it.
                let document: Data? = replies.count > Self.setupCount + 2 ? (try? replies[Self.setupCount + 2].get())?.data : nil
                let next = await Task.detached { Self.arrangement(personal: personal.data, layout: layout.data, document: document) }.value
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                arrangement = next
                arrangementStale = false
                arrangementSequence = personal.sequence
            }
            var snapshot = try replies[4].get()
            if prepared.sentKnown || prepared.sentFirstWindow, (try? Self.check(snapshot.data)) == nil {
                // Sent `known` or `limit` on the last Mac's word and this one refused it: list
                // again with only what this connection's `identify` advertised.
                snapshot = try await client.requestReceiving("list-workspaces", params: Self.setupListParams(
                    sendsKnown: setup.listsKnown, firstWindow: setup.pages))
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
            }
            var next: DaemonTree
            var adopted: DaemonTree?
            if let sent = prepared.sentHeld, Self.isUnchanged(snapshot.data), let heldProjection, tree != nil {
                // The Mac's tree is the one this phone holds: take the projection back, as it holds
                // the rows, with this link's agents and arrangement, instead of reading it again.
                onTakingBack?()
                // The lines that went land their last writes to it first (`lineWork`).
                await lineWork?.value
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                adopted = try await heldProjection.adopt(known: sent, agents: agents, activity: activity,
                                                         arrangement: arrangement)
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                if adopted != nil { self.projection = heldProjection }
            }
            if let adopted {
                next = adopted
            } else {
                if prepared.sentHeld != nil, Self.isUnchanged(snapshot.data) {
                    // `unchanged`, but this sync no longer holds that tree: read it again, the first
                    // window when the Mac pages (the whole tree follows from `refresh()`, in pages).
                    snapshot = try await client.requestReceiving("list-workspaces", params: Self.setupListParams(
                        sendsKnown: setup.listsKnown, firstWindow: setup.pages))
                    guard self.client === client, !Task.isCancelled else {
                        await closeFailedClient(client)
                        return
                    }
                }
                let known = (tree?.workspaces ?? []).filter { $0.macID == macID }
                let kept = known.isEmpty ? cached : known
                next = try await projection.reset(snapshot: snapshot.data, macID: macID,
                                                  previous: kept,
                                                  agents: agents, activity: activity, arrangement: arrangement)
                // Read before the check: nothing may suspend between it and the publication below.
                await onReadingHeld?(.setup)
                let listed = await projection.known
                guard self.client === client, !Task.isCancelled else {
                    await closeFailedClient(client)
                    return
                }
                Self.noteHeld(listed, macID: macID)
                // A first window: draw it over the rows already held; the whole tree follows
                // from `refresh()` below, in the background.
                if ListFirstWindow.isPartial(snapshot.data) { next = ListFirstWindow.drawn(next, keeping: kept) }
            }
            // Setup subscribed before its list. Replay every setup event;
            // reply arrival is not a watermark for the captured snapshot.
            discardBeforeSnapshot()
            dropPendingPublication()
            tree = next
            isStale = false
            lastError = nil
            initializing = false
            onTree?(next)
            onTerminalOutput?(nil)
            drain()
            // The Mac's order and pins came with the setup; a Mac that failed either read
            // gets them here (`arrangementStale`), and the list is checked once more. The check is
            // registered before bind returns, so a `listNow()` right after joins it instead of
            // racing a detached start (which made a second list or not by scheduling: run
            // 46250789336, six unchanged answers for five lists).
            startRefresh()
        } catch {
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            initializing = false
            lastError = LinkController.reason(error)
            log.error("daemon bind failed: \(String(describing: error), privacy: .public)")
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

    /// ``setPending(_:waitingFor:chatTitles:)`` for the chats in `rows` only (nil: the chat went):
    /// every other chat's entry stands. A row whose pending and title did not change, with the
    /// same open asks, costs a lookup, not a pass over every chat.
    public func setPending(rows: [String: AcpmuxSession?], waitingFor: [String: WorkspaceTab.WaitingFor]) {
        var changed = agents.waitingFor != waitingFor
        if changed { agents.waitingFor = waitingFor }
        for (id, row) in rows {
            let pending = row.map { $0.pendingPermissions > 0 }
            let title = row?.title
            if agents.pending[id] != pending {
                agents.pending[id] = pending
                changed = true
            }
            if agents.chatTitles[id] != title {
                agents.chatTitles[id] = title
                changed = true
            }
        }
        guard changed else { return }
        pendingChanged = true
        drain()
    }

    /// The line goes (a redial, a link that closes, a setup that failed): the one place that hands
    /// on what the line had not delivered, under one rule. What goes to this line's consumers goes
    /// only while no other line holds the Mac's rows (`owns`); nothing of this line writes to a
    /// projection once another line holds it; and a line that takes the projection back reads it
    /// only after this line's last writes landed (`lineWork`).
    /// - The frame's rows, already mapped, go out now, on this line, before its serial moves.
    /// - The chats' asks the session hands over (`onLineGoing`) that no drain mapped go out next
    ///   (`handOnAsks`), unless another line binds first: that line's list maps them from the same
    ///   roster.
    /// - A drain, a list or a catch-up still in its projection call is cancelled; the call lands.
    ///   A line that takes this projection back waits for it and reads what the projection holds
    ///   (`WorkspaceProjection.adopt`), not the tree last published from it.
    /// - Events still queued are dropped: the next line's list and agent read carry their state.
    private func stopUpdates() {
        onLineGoing?()
        // The chats' asks no drain mapped (`setPending`).
        let asksWaiting = pendingChanged
        addLineWork([updateTask, refreshTask].compactMap { $0 })
        setupTask?.cancel()
        setupTask = nil
        setupArrangement?.cancel()
        setupArrangement = nil
        eventTask?.cancel()
        refreshTask?.cancel()
        updateTask?.cancel()
        eventTask = nil
        refreshTask = nil
        updateTask = nil
        queued = []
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
                onRows(pending.tree, pending.changedWorkspaceIDs, pending.agentChanged)
            }
        }
        // The line is gone: its frames, and anything that names it, no longer own the rows.
        connectionSerial += 1
        if asksWaiting { handOnAsks() }
        initializing = false
        dirty = false
    }

    /// The bound channel closed under this sync while it was bound (2026-11-28: the Mac's daemon
    /// dropped the phone's connection when a 505 KB list could not drain over a stalled link).
    /// Before, the dead client stayed bound: the list stopped updating, `daemon` stayed set, so
    /// the Mac still read as connected, and every folder tap failed at once on the closed channel
    /// ("Couldn't expand …") until the link itself dropped. Now the sync unbinds (edits wait for
    /// a channel instead of failing on this one) and asks for a new channel (`onChannelLost`).
    private func channelClosed(_ closed: DaemonClient, owner: any MacLink) async {
        guard client === closed else { return }
        log.error("daemon channel closed under the workspaces list")
        if tree != nil { isStale = true }
        await closeFailedClient(closed)
        onChannelLost?(owner)
    }

    /// The chats' asks the line handed on as it went: mapped on the projection it left and their rows
    /// published to its consumers, only while no other line has bound since (`owns`): checked as
    /// the write is sent, and again before the rows go out. A line that binds first maps the asks
    /// in its own list, from the same roster; one that binds while the write is on its way takes
    /// the projection back only after it lands (`lineWork`), and reads the asks from what the
    /// projection holds (`WorkspaceProjection.adopt`).
    private func handOnAsks() {
        guard tree != nil else { return }
        let line = connectionSerial
        let projection = projection
        addLineWork([Task { [weak self] in
            // Checked as the write is sent, with the roster the line has then: a line that binds
            // before the write lands on the projection actor takes it back only after (`lineWork`).
            guard let self, owns(line) else { return }
            let roster = agents
            let seen = activity
            await onHandOn?(.checked)
            let update = try? await projection.updateAgents(agents: roster, activity: seen)
            await onHandOn?(.written)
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

    private func receive(_ event: DaemonEvent, sequence: UInt64, from client: DaemonClient) {
        guard self.client === client else { return }
        enqueue(event, sequence: sequence)
    }

    func handle(_ event: DaemonEvent) { enqueue(event, sequence: nil) }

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
        if case .surfaceOutput(let surface) = event {
            terminalOutput(surface)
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
        if event == .treeChanged, let index = queued.firstIndex(where: { $0.event == .treeChanged }) {
            // One pending invalidation covers the burst. Keep its newest
            // position so a change during capture still requests a follow-up.
            queued[index] = entry
        } else {
            queued.append(entry)
        }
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
        default: return sequence <= snapshotSequence
        }
    }

    private func discardBeforeSnapshot() {
        queued.removeAll(where: isBeforeSnapshot)
    }

    private func drain() {
        guard !initializing, refreshTask == nil, updateTask == nil, let client else { return }
        let projection = projection
        updateTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.client === client { updateTask = nil } }
            do {
                while self.client === client, refreshTask == nil, !Task.isCancelled {
                    if pendingChanged {
                        pendingChanged = false
                        let update = try await projection.updateAgents(agents: agents, activity: activity)
                        guard self.client === client, !Task.isCancelled else { return }
                        if let update { publish(update, agentChanged: true) }
                    } else if !queued.isEmpty {
                        // Refresh-only markers carry no payload. Drain the
                        // real updates first so an invalidation burst cannot
                        // starve title/agent publication behind network trips.
                        let index = queued.firstIndex(where: { $0.event != .treeChanged }) ?? queued.startIndex
                        let event = queued.remove(at: index).event
                        var agentChanged = false
                        switch event {
                        case .titleChanged:
                            // Stamped as activity when it arrived (`enqueue`).
                            break
                        case .agentChanged(let surface, let state, let agent, let updatedAt, let harnessSession):
                            if updatedAt == nil, agents.bySurface[surface]?.state != state { activity[surface] = Date() }
                            let next = AgentState(state: state, agent: agent, updatedAt: updatedAt, harnessSession: harnessSession)
                            notePrompt(surface, from: agents.bySurface[surface], to: next)
                            agents.bySurface[surface] = next
                            agentChanged = true
                        case .notification(let post):
                            onNotification?(post)
                        case .treeChanged:
                            arrangementStale = true
                        case .resubscribe:
                            arrangementStale = true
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
            pendingPublication = pending
            return
        }
        pendingPublication = PendingPublication(tree: update.tree, changedWorkspaceIDs: update.changedWorkspaceIDs,
                                                agentChanged: agentChanged, topology: update.topology)
        let serial = connectionSerial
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
        tree = pending.tree
        if !pending.topology, let onRows {
            onRows(pending.tree, pending.changedWorkspaceIDs, pending.agentChanged)
        } else {
            onTree?(pending.tree)
        }
    }

    /// A whole tree (a list or a bind) replaces what the frame gathered: it holds every row.
    private func dropPendingPublication() {
        pendingPublication = nil
    }

    private nonisolated static func decodeSetup(_ replies: [Result<Data, any Error>]) throws -> (identity: String?, agents: AgentStates, listsKnown: Bool, pages: Bool) {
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
        let capabilities = identify?["capabilities"] as? [String] ?? []
        return (identity, agents, capabilities.contains(Self.knownCapability), capabilities.contains(ListFirstWindow.capability))
    }

    public func refresh() async {
        if let refreshTask {
            dirty = true
            await refreshTask.value
            return
        }
        await startRefresh()?.value
    }

    /// Starts a list now, or asks the one under way to list again; it returns the task a caller
    /// waits on. Synchronous, so the list is registered before the caller's next suspension.
    @discardableResult
    private func startRefresh() -> Task<Void, Never>? {
        if let refreshTask {
            dirty = true
            return refreshTask
        }
        guard let client, !initializing else { return nil }
        let projection = projection
        let task = Task { [weak self] in
            guard let self else { return }
            // Let a delta already being mapped commit before replacing its snapshot.
            await updateTask?.value
            await onResumed?(.listWaited)
            defer {
                if self.client === client {
                    refreshTask = nil
                    drain()
                }
            }
            repeat {
                // A list whose line went while it waited clears nothing: `dirty` is then the
                // next line's "list again". Cancelled too: a bind of the same client is a new line.
                guard self.client === client, !Task.isCancelled else { return }
                dirty = false
                do {
                    let reloadArrangement = arrangementStale
                    let arrangementCoveredThrough = await client.receivedPosition
                    guard self.client === client, !Task.isCancelled else { return }
                    // Locally injected invalidations have no wire position;
                    // only those already queued before capture are covered.
                    if reloadArrangement {
                        queued.removeAll { $0.event == .treeChanged && $0.sequence == nil }
                    }
                    let setupCoverage = await loadArrangementIfStale(client)
                    let coveredThrough = await client.receivedPosition
                    // What the phone holds goes back as `known` ({} before a whole list gave
                    // a revision), so a current tree costs the daemon's ~300-byte `unchanged`
                    // answer instead of the whole tree (1.7 MB at 1,000 workspaces).
                    let held = listsKnown ? await projection.known : nil
                    let sendsKnown = listsKnown
                    // A big Mac's whole tree comes as pages (`WholeListPages`), each counting its
                    // deadline from the last bytes received: one 1.3 MB line took 18-60 s over a
                    // relay and held every other request on the link behind it.
                    let params = try JSONSerialization.data(withJSONObject: Self.listParams(known: held, sendsKnown: sendsKnown))
                    let reply = try await Self.wholeList(params: params, pages: listsPages) { json in
                        let fields = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                        return try await client.requestReceiving("list-workspaces", params: fields).data
                    }
                    guard self.client === client, !Task.isCancelled else { return }
                    if sendsKnown, Self.isUnchanged(reply) {
                        let next = await projection.rearrange(arrangement)
                        guard self.client === client, !Task.isCancelled else { return }
                        snapshotSequence = coveredThrough
                        if reloadArrangement { arrangementSequence = setupCoverage ?? arrangementCoveredThrough }
                        discardBeforeSnapshot()
                        lastError = nil
                        if let next {
                            dropPendingPublication()
                            tree = next
                            onTree?(next)
                        } else {
                            // The phone's projection is current: publish what the frame
                            // gathered now, so a caller of `listNow` reads it in `tree`.
                            flushPublication()
                        }
                        continue
                    }
                    let next = try await projection.reset(snapshot: reply, macID: macID,
                                                          previous: pendingPublication?.tree.workspaces ?? tree?.workspaces ?? [], agents: agents,
                                                          activity: activity, arrangement: arrangement)
                    // Read before the check: nothing may suspend between it and the publication below.
                    await onReadingHeld?(.refresh)
                    let listed = await projection.known
                    guard self.client === client, !Task.isCancelled else { return }
                    if !macID.isEmpty { Self.noteHeld(listed, macID: macID) }
                    snapshotSequence = coveredThrough
                    if reloadArrangement { arrangementSequence = setupCoverage ?? arrangementCoveredThrough }
                    discardBeforeSnapshot()
                    dropPendingPublication()
                    tree = next
                    lastError = nil
                    onTree?(next)
                } catch {
                    guard self.client === client, !Task.isCancelled else { return }
                    lastError = LinkController.reason(error)
                    log.error("list-workspaces failed: \(String(describing: error), privacy: .public)")
                    return
                }
            } while dirty && !Task.isCancelled
        }
        refreshTask = task
        return task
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
    public func invalidateArrangement() { arrangementStale = true }

    /// Reads the Mac's personal order and pinned tiles when a change may have
    /// moved them. A Mac without either keeps the daemon's order and pin flags.
    /// The setup's arrangement answers come from that setup (`setupArrangement`) when it left
    /// them behind: they are taken, not asked again, and the `list-personal` line's position
    /// is returned as what they cover.
    @discardableResult
    private func loadArrangementIfStale(_ client: DaemonClient) async -> UInt64? {
        guard arrangementStale else { return nil }
        arrangementStale = false
        if let pending = setupArrangement {
            setupArrangement = nil
            let replies = await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
            guard self.client === client else { return nil }
            if replies.count >= 2, case .success(let personal) = replies[0], case .success(let layout) = replies[1] {
                let document: Data? = replies.count > 2 ? (try? replies[2].get())?.data : nil
                let next = await Task.detached {
                    Self.arrangement(personal: personal.data, layout: layout.data, document: document)
                }.value
                guard self.client === client else { return nil }
                arrangement = next
                return personal.sequence
            }
            // The setup's reads failed: read them now.
        }
        // As large as the setup's (1.9 MB): counted from the last bytes received.
        let personal = try? await client.requestReceiving("list-personal").data
        let layout = try? await client.resourceRequest("sidebar_layout.get", deadline: .seconds(10))
        let document = try? await client.resourceRequest("sidebar.get", deadline: .seconds(10))
        let next = await Task.detached { Self.arrangement(personal: personal, layout: layout, document: document) }.value
        // Bound to another Mac meanwhile: not this one's.
        guard self.client === client else { return nil }
        arrangement = next
        return nil
    }

    /// How long a bind waits for the arrangement after the list before drawing without it.
    nonisolated static let arrangementGrace: Duration = .milliseconds(750)

    /// `task`'s value if it comes within `limit`, else nil (the task keeps running).
    nonisolated static func value<T: Sendable>(of task: Task<T, Never>, within limit: Duration) async -> T? {
        let (stream, continuation) = AsyncStream<T?>.makeStream()
        let waiter = Task {
            continuation.yield(await task.value)
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            continuation.yield(nil)
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next() ?? nil
        waiter.cancel()
        timer.cancel()
        return first
    }

    /// The setup batch's requests before the arrangement's two (`prepare`).
    nonisolated static let setupCount = 5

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

    /// The daemon's capability for `known` on `list-workspaces`.
    nonisolated static let knownCapability = "list-workspaces-known-v1"

    /// `list-workspaces`' params: the held tree as `known` (`{}` before a revision) when the
    /// daemon takes it, else none. Built off the main actor so the dictionary starts in its own
    /// region and can be sent to the client.
    nonisolated static func listParams(known held: WorkspaceProjection.KnownTree?, sendsKnown: Bool) -> [String: Any] {
        guard sendsKnown else { return [:] }
        var known: [String: Any] = [:]
        if let held { known = held.params }
        return ["known": known]
    }

    /// The setup batch's `list-workspaces` params: `known` (`{}`) when the daemon takes it, and
    /// the first window's `limit` when it takes that (`ListFirstWindow`). A first window carries
    /// no `tree_revision`, so the `refresh()` after it sends `known: {}` and gets the whole tree.
    nonisolated static func setupListParams(sendsKnown: Bool, firstWindow: Bool) -> [String: Any] {
        listParams(known: nil, sendsKnown: sendsKnown).merging(ListFirstWindow.params(honors: firstWindow)) { $1 }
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

// MARK: - One-request catch-up (`catch-up` link service)

extension WorkspaceSync {
    /// What the phone's `daemon` line lists in `set-client-info`; a `catch-up` lists the same
    /// for its own read, so its tree reads as this line's does.
    nonisolated static let clientCapabilities = ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1"]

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
        await onCatchUp?(.named)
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
            await onCatchUp?(.waited)
            defer {
                if owns(line) {
                    refreshTask = nil
                    // A refresh() asked while this applied lists after it, as its own loop would.
                    if dirty {
                        dirty = false
                        Task { await self.refresh() }
                    } else {
                        drain()
                    }
                }
            }
            guard owns(line), !Task.isCancelled else { return false }
            // As in `refresh()`: the tree this applies replaces what the frame gathered, which
            // the next frame would otherwise publish over it.
            if unchanged {
                let next = await projection.rearrange(arrangement)
                await onCatchUp?(.landed)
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
                await onCatchUp?(.landed)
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
        refreshTask = Task { _ = await task.value }
        return await task.value
    }
}
