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
        didSet { tabsBySurface = nil }
    }
    public private(set) var identity: String?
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
    @ObservationIgnored private var client: DaemonClient?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var setupTask: Task<[Result<DaemonClient.ReceivedLine, any Error>], Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private var projection = WorkspaceProjection()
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
    /// Where a line's task resumes after an await a redial can cross: a drain's `subscribe`
    /// answered (the Mac's event stream overflowed), or a list that waited for the drain before it
    /// (`startRefresh`). Tests bind another line there, as a redial queued on the main actor would.
    enum Resumed { case resubscribed, listWaited }
    @ObservationIgnored var onResumed: (@MainActor (Resumed) async -> Void)?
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
    @ObservationIgnored public private(set) var macID = ""
    /// Counts bound `daemon` channels: names the current connection (a new
    /// channel, even to the same Mac, is a new one).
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
        let oldClient = client
        client = nil
        connectionSerial += 1
        let serial = connectionSerial
        activity = [:]
        titles = [:]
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
        let prepared = await Self.prepare(channel, deviceID: deviceID, deviceName: deviceName)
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
    }

    /// Starts `channel`'s client and sends the whole setup in one write (one
    /// round trip, not five): declare the client, identify, subscribe, list
    /// agents, list workspaces. The daemon answers a connection's lines in
    /// order; events after the subscribe wait in the client's stream. Does not
    /// wait for the answers (a Mac that pairs holds them until `auth` passes).
    public nonisolated static func prepare(
        _ channel: any LinkChannel, deviceID: String, deviceName: String,
        authorizationTimeout: Duration = LinkPairing.authorizationTimeout,
        replyTimeout: Duration = DaemonClient.defaultDeadline
    ) async -> Prepared {
        let client = DaemonClient(channel: channel, orderedEvents: true)
        await client.start()
        let replies = Task.detached { () -> [Result<DaemonClient.ReceivedLine, any Error>] in
            let replies = await client.requestsOrdered([
                ("set-client-info", [
                    "name": deviceName, "kind": "ios", "device_kind": "iphone", "device_name": deviceName, "device_id": deviceID,
                    // `page-tabs-v1`: the Mac's page tabs read as their page (a phone tab is a simulator tab).
                    "capabilities": ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1"],
                ]),
                ("identify", [:]),
                ("subscribe", ["tree_events": "deltas"]),
                ("list-agents", [:]),
                ("list-workspaces", [:]),
            ], deadline: authorizationTimeout + replyTimeout)
            // This eager batch can be held behind auth's human approval. Only
            // setup gets that grace; subsequent daemon reads keep their normal bound.
            ConnectTimeline.shared.mark("first_daemon_response")
            return replies
        }
        return Prepared(client: client, replies: replies)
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
        projection = WorkspaceProjection()
        let projection = projection
        activity = [:]
        titles = [:]
        agents.bySurface = [:]
        arrangement = nil
        arrangementStale = true
        listsKnown = false
        self.macID = macID
        let client = prepared.client
        self.client = client
        setupTask = prepared.replies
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
            // A reconnect's list counts a prompt only by its own time (a turn already running
            // when the link came back is not a new prompt at the moment it is seen).
            for (surface, state) in setup.agents.bySurface where state.updatedAt != nil {
                notePrompt(surface, from: agents.bySurface[surface], to: state)
            }
            agents.bySurface = setup.agents.bySurface
            let snapshot = try replies[4].get()
            let known = (tree?.workspaces ?? []).filter { $0.macID == macID }
            let next = try await projection.reset(snapshot: snapshot.data, macID: macID,
                                                  previous: known.isEmpty ? cached : known,
                                                  agents: agents, activity: activity, arrangement: arrangement)
            guard self.client === client, !Task.isCancelled else {
                await closeFailedClient(client)
                return
            }
            // Setup subscribed before its list. Replay every setup event;
            // reply arrival is not a watermark for the captured snapshot.
            discardBeforeSnapshot()
            tree = next
            lastError = nil
            initializing = false
            onTree?(next)
            onTerminalOutput?(nil)
            drain()
            // The Mac's own order and pins follow in one more round trip.
            Task {
                guard self.client === client else { return }
                await refresh()
            }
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

    private func stopUpdates() {
        setupTask?.cancel()
        setupTask = nil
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
        await closeFailedClient(closed)
        onChannelLost?(owner)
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

    private func publish(_ update: WorkspaceProjection.Update, agentChanged: Bool) {
        tree = update.tree
        lastError = nil
        if !update.topology, let onRows {
            onRows(update.tree, update.changedWorkspaceIDs, agentChanged)
        } else {
            onTree?(update.tree)
        }
    }

    private nonisolated static func decodeSetup(_ replies: [Result<Data, any Error>]) throws -> (identity: String?, agents: AgentStates, listsKnown: Bool) {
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
        return (identity, agents, capabilities.contains(Self.knownCapability))
    }

    public func refresh() async {
        if let refreshTask {
            dirty = true
            await refreshTask.value
            return
        }
        guard let client, !initializing else { return }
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
                    await loadArrangementIfStale(client)
                    let coveredThrough = await client.receivedPosition
                    // What the phone holds goes back as `known` ({} before a whole list gave
                    // a revision), so a current tree costs the daemon's ~300-byte `unchanged`
                    // answer instead of the whole tree (1.7 MB at 1,000 workspaces).
                    let held = listsKnown ? await projection.known : nil
                    let sendsKnown = listsKnown
                    let params = Self.listParams(known: held, sendsKnown: sendsKnown)
                    let reply = try await client.requestOrdered("list-workspaces", params: params)
                    guard self.client === client, !Task.isCancelled else { return }
                    if sendsKnown, Self.isUnchanged(reply.data) {
                        let next = await projection.rearrange(arrangement)
                        guard self.client === client, !Task.isCancelled else { return }
                        snapshotSequence = coveredThrough
                        if reloadArrangement { arrangementSequence = arrangementCoveredThrough }
                        discardBeforeSnapshot()
                        lastError = nil
                        if let next {
                            tree = next
                            onTree?(next)
                        }
                        continue
                    }
                    let next = try await projection.reset(snapshot: reply.data, macID: macID,
                                                          previous: tree?.workspaces ?? [], agents: agents,
                                                          activity: activity, arrangement: arrangement)
                    guard self.client === client, !Task.isCancelled else { return }
                    snapshotSequence = coveredThrough
                    if reloadArrangement { arrangementSequence = arrangementCoveredThrough }
                    discardBeforeSnapshot()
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
        await task.value
    }

    /// Coalesces with an in-flight list and requires a new list after it, so a
    /// caller that just changed topology sees its own change without stale publication.
    @discardableResult
    public func listNow() async throws -> DaemonTree {
        guard let client else { throw DaemonReplyError(message: "Not connected") }
        await refresh()
        guard self.client === client, let tree else { throw DaemonReplyError(message: "Not connected") }
        if let lastError { throw DaemonReplyError(message: lastError) }
        return tree
    }

    /// Reads the order and pins again on the next list (after the phone's own pin or move).
    public func invalidateArrangement() { arrangementStale = true }

    /// Reads the Mac's personal order and pinned tiles when a change may have
    /// moved them. A Mac without either keeps the daemon's order and pin flags.
    private func loadArrangementIfStale(_ client: DaemonClient) async {
        guard arrangementStale else { return }
        arrangementStale = false
        let personal = try? await client.request("list-personal")
        let layout = try? await client.resourceRequest("sidebar_layout.get", deadline: .seconds(10))
        let document = try? await client.resourceRequest("sidebar.get", deadline: .seconds(10))
        let next = await Task.detached { Self.arrangement(personal: personal, layout: layout, document: document) }.value
        // Bound to another Mac meanwhile: not this one's.
        guard self.client === client else { return }
        arrangement = next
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
