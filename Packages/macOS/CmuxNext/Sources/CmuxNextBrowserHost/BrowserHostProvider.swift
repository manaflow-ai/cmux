public import AppKit
import CmuxNextBrowserCore
public import CmuxNextBrowserAutomation
import CmuxNextCompat
public import CmuxNextWakeups
import Foundation
public import Observation
import os

/// The app side of the browser host's provider connection
/// (plans/cmux-next/browser-host.md, "Provider connection", step c3).
///
/// The app dials the host, proves the daemon's secret in `hello` with every
/// browser tab, and then serves the host: driver `call`s on WebKit tabs go
/// to the WebKit driver, `cdp` frames for CEF tabs go through the shim's raw
/// DevTools relay, and tab changes, extension access, driver events and a
/// person's input go back. Leases arrive as frames; the app shows them.
///
/// Everything runs on the main actor in frame order: a `lease` frame marks
/// its tab agent-driven before the next frame is handled. Each frame is
/// handled as soon as it is read: an agent's CDP and driver traffic is
/// sequential request and reply, so waiting for a display frame would add up
/// to a frame (or the frame scheduler's stall timeout while the display
/// sleeps) to every command. The main actor only dispatches; frames that leave
/// the app (CDP replies, results) are id-mapped and encoded on the link's
/// write queue, off the main actor. When the link drops,
/// the provider reconnects when the credentials source reports new
/// credentials, or after a `Backoff` delay on the injected clock. It never
/// polls; with no credentials (before step c2) it stays idle.
@MainActor
@Observable
public final class BrowserHostProvider {
    public enum Status: Hashable, Sendable {
        /// No credentials, or stopped.
        case idle
        case connecting
        /// `hello` sent; the host may still refuse it.
        case connected
        case waitingToRetry
    }

    public internal(set) var status = Status.idle
    /// Leases the host announced, by tab id.
    public internal(set) var leases: [String: ProviderLease] = [:]
    /// The page agent bundle's fingerprint from the last `hello.ack`.
    public internal(set) var agentBundleSHA: String?

    /// Consumers of lease changes (`observeLeases`), in registration order.
    @ObservationIgnored var leaseObservers: [(id: UInt64, consumer: (String, ProviderLease?) -> Void)] = []
    @ObservationIgnored var nextLeaseObserverID: UInt64 = 0
    @ObservationIgnored var inputObservers: [(id: UInt64, consumer: (DriverJSON) -> Void)] = []
    @ObservationIgnored var nextInputObserverID: UInt64 = 0
    /// The host's page agent bundle (`hello.ack`): source and fingerprint.
    @ObservationIgnored public var onAgentBundle: ((String, String) -> Void)?
    /// A tab the host knew left the app (`tab.gone` was sent).
    @ObservationIgnored public var onTabGone: ((String) -> Void)?

    @ObservationIgnored let identity: ProviderIdentity
    @ObservationIgnored weak var credentials: (any ProviderCredentialsSource)?
    @ObservationIgnored weak var tabSource: (any ProviderTabSource)?
    @ObservationIgnored weak var accessSource: (any ProviderAccessSource)?
    @ObservationIgnored weak var relay: (any ProviderDevToolsRelay)?
    @ObservationIgnored weak var marking: (any ProviderAgentMarking)?
    @ObservationIgnored weak var opener: (any ProviderTabOpening)?
    @ObservationIgnored let driver: (any DriverCallHandler)?
    @ObservationIgnored let clock: any Clock<Duration>
    /// Connects to the host. `@concurrent` in the type: the dial never runs on the main actor, and the cycle
    /// (`run(_:)`) hops back to it after the await itself, whatever the closure does. A plain function type is
    /// `nonisolated(nonsending)` here, whose caller trusts the callee to come back on the caller's actor; the
    /// default dial did not (see `init`), so the cycle went on off the main actor (#76652).
    @ObservationIgnored let dial: @concurrent @Sendable (ProviderCredentials) async throws -> ProviderConnection
    /// How long `cdp.attach` may take to make a page ready (the host waits 10 s).
    @ObservationIgnored let prepareDeadline: Duration
    @ObservationIgnored let logger = Logger(subsystem: "com.cmuxterm.next", category: "browser-host-provider")

    @ObservationIgnored var backoff: Backoff
    @ObservationIgnored let retryTimer: DemandTimer
    @ObservationIgnored var generation = 0
    @ObservationIgnored var cycle: Task<Void, Never>?
    @ObservationIgnored var credentialCheck: Task<Void, Never>?
    @ObservationIgnored var eventsTask: Task<Void, Never>?
    @ObservationIgnored var connection: ProviderConnection?
    @ObservationIgnored var currentCredentials: ProviderCredentials?
    @ObservationIgnored var started = false
    /// Set by ``stop()``: the browser is disabled, so neither ``credentialsChanged()`` nor a retry
    /// reconnects it until ``resume()`` (or a new ``start()``) turns it back on.
    @ObservationIgnored var suspended = false

    // Tab and access state of the current connection (`+Tabs`), kept while the source is followed (a host linked).
    /// The listed tabs by id, as the source reported them last.
    @ObservationIgnored var latest: [String: ProviderTab] = [:]
    /// Each listed tab's place in list order: `readTabs(_:)` sends in it and hello lists in it.
    @ObservationIgnored var latestOrder: [String: Int] = [:]
    @ObservationIgnored var nextOrder = 0
    @ObservationIgnored var latestAccess: [String: ProviderTabAccess] = [:]
    /// The source reports its tab changes to this provider (`followTabs()`): from a link's start to its drop.
    @ObservationIgnored var following = false
    @ObservationIgnored var announced: [String: ProviderTab] = [:]
    @ObservationIgnored var accessSent: [String: AccessKey] = [:]
    /// Popups reported before the child's announce left, in report order (`reportTabCreated`).
    @ObservationIgnored var createdWaiting: [(child: String, opener: String)] = []
    /// Passes over the whole tab list (a new link, `refreshTabs()`): tests count them.
    @ObservationIgnored var observation = 0
    /// The armed tracking of the newest pass (`observeTabs`): a newer pass cancels the one before it, which otherwise
    /// stayed on every tab it read until one of them changed; cancelled when the provider is released.
    @ObservationIgnored var tabsTracking: CancellableTracking.Held?
    @ObservationIgnored var calledTargets: Set<String> = []
    // CDP relays of the current connection (`+Relay`).
    @ObservationIgnored var relays: [String: RelaySession] = [:]
    @ObservationIgnored var relayGeneration = 0
    /// The next raw CDP id per tab, kept across relays and links: the host
    /// restarts its ids for every relay, and a late reply of an old relay
    /// must find no mapping. Entries stay after a tab closes on purpose
    /// (one Int per tab id; store tab ids are durable and never reused), so
    /// a tab id that comes back never restarts at 2^30.
    @ObservationIgnored var rawIDCursor: [String: Int] = [:]

    public init(identity: ProviderIdentity,
                credentials: any ProviderCredentialsSource,
                tabs: any ProviderTabSource,
                access: any ProviderAccessSource,
                driver: (any DriverCallHandler)?,
                relay: any ProviderDevToolsRelay,
                marking: any ProviderAgentMarking,
                opener: (any ProviderTabOpening)? = nil,
                clock: any Clock<Duration> = ContinuousClock(),
                backoff: Backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(30)),
                prepareDeadline: Duration = .seconds(8),
                dial: (@concurrent @Sendable (ProviderCredentials) async throws -> ProviderConnection)? = nil) {
        self.identity = identity
        self.credentials = credentials
        self.tabSource = tabs
        self.accessSource = access
        self.driver = driver
        self.relay = relay
        self.marking = marking
        self.opener = opener
        self.clock = clock
        self.backoff = backoff
        retryTimer = DemandTimer(owner: "browser-host.provider-retry", clock: clock)
        self.prepareDeadline = prepareDeadline
        // The default dial is made here, never as a closure in the default argument. The compiler copies a public
        // function's default argument into each module that calls it (CmuxNextApp), and that copy of an async
        // closure loses its hop back to the caller's actor (Swift 6.3.3 and 6.4.2, Debug and Release): after
        // `await dial(...)` the app's provider went on on a cooperative thread, and cmux NIGHTLY trapped at the first
        // main-actor check there (#76652). BrowserHostProviderDialIsolationTests links through this dial.
        self.dial = dial ?? { try await ProviderConnection.dial(path: $0.socketPath) }
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    // Sendable cleanup only, so it runs on whatever thread releases the provider.
    nonisolated deinit {
        cycle?.cancel()
        credentialCheck?.cancel()
        eventsTask?.cancel()
        retryTimer.cancel()
        connection?.close()
    }

    /// Starts watching driver events and connects when credentials exist. The tabs are followed from a link's start.
    public func start() {
        guard !started else { return }
        started = true
        suspended = false
        if let driver {
            let events = driver.events
            eventsTask = Task { [weak self] in
                for await event in events { self?.send(.event(name: event.name, payload: event.payload)) }
            }
        }
        connect()
    }

    /// Disconnects and suspends: stays idle, also across daemon reconnects
    /// (`credentialsChanged()`), until ``resume()`` or a new ``start()``.
    public func stop() {
        suspended = true
        generation += 1
        cycle?.cancel()
        cycle = nil
        credentialCheck?.cancel()
        retryTimer.cancel()
        dropConnection(reason: "the provider stopped")
        status = .idle
    }

    /// Lifts the suspension ``stop()`` set and connects again (the browser turned back on), as
    /// ``start()`` would, without following driver events a second time. Idempotent; also a no-op
    /// while a connection is up.
    public func resume() {
        guard started else {
            start()
            return
        }
        suspended = false
        guard status != .connected else { return }
        backoff.reset()
        connect()
    }

    /// The daemon connection changed or the host restarted: reconnect now
    /// when not connected, or when the credentials differ from the link's.
    /// A stopped (disabled) provider stays idle until ``resume()``.
    public func credentialsChanged() {
        guard started, !suspended else { return }
        guard status == .connected else {
            backoff.reset()
            connect()
            return
        }
        let gen = generation
        credentialCheck?.cancel()
        credentialCheck = Task { [weak self] in
            let fresh = await self?.credentials?.providerCredentials()
            guard let self, gen == self.generation, fresh != self.currentCredentials else { return }
            self.backoff.reset()
            self.connect()
        }
    }

    /// Re-reads the whole tab list: for a change that names no tab. A change that names its tabs uses `refreshTabs(_:)`.
    public func refreshTabs() { readAllTabs() }

    /// Re-reads the listed tabs `targetIDs` only (their state that is not observable: shown or hidden, the page
    /// under the tab, an agent's extension grant). O(changed tabs): the push of every tab show and hide.
    public func refreshTabs(_ targetIDs: Set<String>) { readTabs(targetIDs) }

    /// A person pressed a key or clicked in tab `targetID`: when the tab is
    /// leased, the host pauses the lease. Call only from the app's own event
    /// dispatch (never from driver or agent input). False when the event
    /// does not count, the tab has no lease, or the link is down.
    @discardableResult
    public func reportUserInput(event: NSEvent, synthetic: Bool = false, targetID: String) -> Bool {
        guard ProviderUserInput.pausesLease(event, synthetic: synthetic), leases[targetID] != nil, connection != nil else { return false }
        send(.userInput(targetID: targetID))
        return true
    }

    /// A person's Take over, Hand back or Stop on tab `targetID` (the
    /// shared lease action path: badge button, palette, menu). Sends
    /// `lease.user`; the host applies it and answers with a `lease` frame.
    /// False when the tab has no lease, the action does not apply to its
    /// state, or the link is down. Never call it for agent input.
    @discardableResult
    public func requestLeaseAction(_ action: ProviderLeaseAction, targetID: String) -> Bool {
        guard let lease = leases[targetID], action.applies(toWireState: lease.state), connection != nil else { return false }
        send(.leaseUser(op: action.rawValue, targetID: targetID, actor: nil))
        return true
    }

    // MARK: Connection lifecycle

    /// Starts a new connection attempt, replacing any current link.
    func connect() {
        generation += 1
        let gen = generation
        cycle?.cancel()
        retryTimer.cancel()
        dropConnection(reason: "reconnecting")
        status = .connecting
        cycle = Task { [weak self] in await self?.run(gen) }
    }

    private func run(_ gen: Int) async {
        guard let credentials = await credentials?.providerCredentials() else {
            if gen == generation { status = .idle }
            return
        }
        guard gen == generation else { return }
        let link: ProviderConnection
        do {
            link = try await dial(credentials)
        } catch {
            guard gen == generation else { return }
            logger.notice("browser host provider: dial failed: \(String(describing: error), privacy: .public)")
            scheduleRetry(gen)
            return
        }
        guard gen == generation else {
            link.close()
            return
        }
        // The host proves itself before the secret leaves the app: a
        // same-uid process that took the socket path first gets nothing.
        guard let peer = link.peerPID, credentials.acceptsPeer(peer) else {
            logger.error("browser host provider: the socket's peer is not the browser host; hello not sent")
            link.close(reason: "the socket's peer is not the browser host")
            scheduleRetry(gen)
            return
        }
        currentCredentials = credentials
        connection = link
        link.start()
        followTabs()
        sendHello(link, secret: credentials.secret)
        status = .connected
        var frames = link.frames.makeAsyncIterator()
        guard let first = await frames.next(), gen == generation, case .helloAck(let bundle, let sha) = first else {
            guard gen == generation else { return }
            logger.notice("browser host provider: no hello.ack (\(link.closeReason ?? "unexpected frame", privacy: .public))")
            dropConnection(reason: "no hello.ack")
            scheduleRetry(gen)
            return
        }
        backoff.reset()
        agentBundleSHA = sha
        onAgentBundle?(bundle, sha)
        while let frame = await frames.next() {
            guard gen == generation else { return }
            handle(frame)
        }
        guard gen == generation else { return }
        logger.notice("browser host provider: link closed (\(link.closeReason ?? "", privacy: .public))")
        dropConnection(reason: link.closeReason ?? "closed")
        scheduleRetry(gen)
    }

    private func scheduleRetry(_ gen: Int) {
        status = .waitingToRetry
        let delay = backoff.next()
        retryTimer.schedule(after: delay) { @MainActor [weak self] in
            guard let self, gen == self.generation else { return }
            self.connect()
        }
    }

    /// Ends the current link and forgets every per-link state (leases, relays).
    func dropConnection(reason: String) {
        guard let link = connection else { return }
        connection = nil
        link.close(reason: reason)
        stopFollowingTabs()
        for targetID in Array(relays.keys) { endRelay(targetID) }
        announced = [:]
        accessSent = [:]
        createdWaiting = []
        calledTargets = []
        let ended = leases.keys
        leases = [:]
        for targetID in ended { notifyLease(targetID, nil) }
        // The host's sessions ended with its link: their own incognito stores go too.
        if let opener = opener { Task { await opener.endIncognitoSessions() } }
    }

    /// Queues a frame on the current link; dropped when there is none. Encoded on the link's
    /// write queue, off the main actor.
    func send(_ frame: ProviderFrame) {
        connection?.send(frame)
    }

    /// Queues the frames `build` makes on the link's write queue, in order with every other send
    /// (a CDP reply's id rewrite runs there, off the main actor).
    func send(building build: @escaping @Sendable () -> [ProviderFrame]) {
        connection?.send(building: build)
    }

    private func sendHello(_ link: ProviderConnection, secret: ProviderSecret) {
        let tabs = latestTabs
        var hello = ProviderFrame.hello(version: ProviderCodec.version, providerID: identity.providerID,
                                        installID: identity.installID, secret: secret, engines: identity.engines,
                                        tabs: tabs.map(\.announce))
        // The host reads hello with a 1 MiB limit: a long tab list follows as events.
        let fits = ((try? ProviderCodec.encode(hello))?.count ?? Int.max) <= ProviderCodec.maxHelloBytes
        if !fits {
            hello = .hello(version: ProviderCodec.version, providerID: identity.providerID, installID: identity.installID,
                           secret: secret, engines: identity.engines, tabs: [])
        }
        send(hello)
        announced = [:]
        if fits { for tab in tabs { announced[tab.targetID] = tab } }
        accessSent = [:]
        sendTabChanges()
    }
}
