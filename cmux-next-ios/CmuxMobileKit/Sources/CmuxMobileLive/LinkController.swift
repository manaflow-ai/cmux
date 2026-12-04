import CmuxConnectivityTelemetry
import class CmuxMobileModel.ConnectTimeline
import enum CmuxMobileModel.DeveloperOptions
import enum CmuxMobileModel.UserFacingError
import CmuxMobileTransport
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "link")

/// Runs `LinkMachine` against a real dialer: dials, watches the link's state
/// stream, schedules retries on an injected clock, and hands the live link
/// to `onLink` (nil when it goes away).
@MainActor
@Observable
public final class LinkController {
    public private(set) var phase: LinkMachine.Phase = .idle
    public private(set) var target: LinkMachine.Target?
    public private(set) var link: (any MacLink)?
    /// The last failure, kept while reconnecting (Settings shows it).
    public private(set) var lastFailure: String?
    /// The WebRTC media session beside the current WireGuard link.
    public private(set) var media: VideoMediaState = .off

    @ObservationIgnored private var machine: LinkMachine
    /// Bumped by every dial, close and wait the machine starts.
    public var dialGeneration: Int { machine.generation }
    @ObservationIgnored private let dialer: any MacLinkDialer
    /// Resolves a Mac id to a dial endpoint (nil until the phone is registered).
    @ObservationIgnored public var endpoint: @MainActor (String) -> LinkEndpoint? = { _ in nil }
    @ObservationIgnored private let accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
    /// The last dial was refused with 401: the next dial mints a fresh token.
    @ObservationIgnored private var refreshTokenNextDial = false
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let instants: ClockInstants
    /// When the current live link connected, used to distinguish short-lived
    /// post-handshake drops from drops after a stable session.
    @ObservationIgnored private var connectedAt: ContinuousClock.Instant?
    /// A link that drops within this window of connecting counts as short-lived
    /// (backs off on repeated consecutive short-lived drops).
    nonisolated static let shortDropWindow: Duration = .seconds(10)
    /// Staying connected at least this long resets the short-lived drop streak.
    nonisolated static let stableDuration: Duration = .seconds(60)
    /// Settings → Transport → Align Keepalives: the heartbeat's beats.
    @ObservationIgnored private let beat: KeepaliveBeat
    /// Every dial, phase, probe, drop and roam, for connectivity telemetry (team: verbose).
    @ObservationIgnored private let events: LinkConnectivityEvents
    @ObservationIgnored private var dialTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    /// Foreground silence is detected within 5 s: 2.5 s of quiet until a
    /// probe, 2 s for any inbound frame, and 0.5 s grace for the FFI
    /// boundary. A link that received a frame within the beat is not probed.
    nonisolated static let heartbeat: Duration = .milliseconds(2500)
    nonisolated static let probeTimeout: Duration = .seconds(2)
    nonisolated static let backgroundHeartbeat: Duration = .seconds(15)
    nonisolated static let backgroundProbeTimeout: Duration = .seconds(8)
    /// After a foreground a link that does not answer within this is redialed:
    /// a phone back from the background must not wait 8 s on a dead link.
    nonisolated static let foregroundProbeTimeout: Duration = .milliseconds(2000)
    /// A link that does not answer within this after presence changed under
    /// it (the Mac's signaling socket went or came back) is redialed: its
    /// host may have restarted (termfix-r13 D2b: the dead link was kept until
    /// the heartbeat, 26.7 s). A live link answers in milliseconds.
    nonisolated static let presenceProbeTimeout: Duration = .milliseconds(1500)
    /// Beyond a probe's own timeout, how long the bound around it waits.
    nonisolated static let probeGrace: Duration = .milliseconds(500)
    @ObservationIgnored private var quickProbe = false
    /// The link kept beside a redial after its probe failed
    /// (``LinkMachine/standby``), its state watch and its probe loop.
    @ObservationIgnored private(set) var standbyLink: (any MacLink)?
    @ObservationIgnored private var standbyWatchTask: Task<Void, Never>?
    @ObservationIgnored private var standbyTask: Task<Void, Never>?
    /// The standby link is probed one probe at a time, each bounded by
    /// ``standbyProbeTimeout``, with this gap between them: a path back from
    /// a blackout carries traffic again within both plus one round trip
    /// (1.25 s). Only while there is a standby (at most ``standbyLimit``):
    /// about 36 pings, a few KB, per blackout; nothing while idle.
    nonisolated static let standbyProbeEvery: Duration = .milliseconds(250)
    nonisolated static let standbyProbeTimeout: Duration = .seconds(1)
    /// How long a silent standby link is kept. Past the 30 s blackout of
    /// an elevator; the Rust link closes on its own keepalive before that
    /// when the Mac is gone.
    nonisolated static let standbyLimit: Duration = .seconds(45)
    /// The probes that fill ``standbyLimit``, one per probe and gap (36).
    nonisolated static let standbyProbes = Int(standbyLimit / (standbyProbeTimeout + standbyProbeEvery))
    /// What the timers did, for tests that move a test clock: how many heartbeat tasks were
    /// started and how many have begun running, how many times the heartbeat went to sleep and for
    /// how long the last time, and how many probes started and the last one's timeout. Counters
    /// only; nothing reads them to decide.
    @ObservationIgnored private(set) var heartbeatStarts = 0
    @ObservationIgnored private(set) var heartbeatsBegun = 0
    @ObservationIgnored private(set) var heartbeatSleeps = 0
    @ObservationIgnored private(set) var lastHeartbeatWait: Duration = .zero
    @ObservationIgnored private(set) var probeStarts = 0
    @ObservationIgnored private(set) var lastProbeTimeout: Duration = .zero
    /// A probe is out and its result not yet handled.
    var isProbing: Bool { probeTask != nil }
    @ObservationIgnored public var onLink: (@MainActor ((any MacLink)?) -> Void)?
    /// Fired when a standby link answers a probe first and is promoted back to
    /// the active link without closing channels, so the coordinator can restore
    /// cached UI state back to `.live`.
    @ObservationIgnored public var onStandbyPromoted: (@MainActor (any MacLink) -> Void)?
    /// Structured connectivity events for the account's personal Connection Health dashboard.
    @ObservationIgnored public var onAccountEvent: (@MainActor (AccountEvent) -> Void)?
    /// Every phase change and every drop of a live link, for the connectivity incident detector.
    @ObservationIgnored public var onSignal: (@MainActor (LinkSignal) -> Void)?

    /// Sanitized connectivity event emitted for the account's personal Connection Health timeline.
    public struct AccountEvent: Equatable, Sendable {
        public var kind: String
        public var macDeviceId: String?
        public var transport: String?
        public var path: String?
        public var setupMs: Int?
        public var rttMs: Int?
        public var durationMs: Int?
        public var reasonCode: String?
        public var detail: String?

        public init(kind: String, macDeviceId: String? = nil, transport: String? = nil, path: String? = nil,
                    setupMs: Int? = nil, rttMs: Int? = nil, durationMs: Int? = nil, reasonCode: String? = nil,
                    detail: String? = nil) {
            self.kind = kind
            self.macDeviceId = macDeviceId
            self.transport = transport
            self.path = path
            self.setupMs = setupMs
            self.rttMs = rttMs
            self.durationMs = durationMs
            self.reasonCode = reasonCode
            self.detail = detail
        }
    }

    /// What ``onSignal`` reports.
    public enum LinkSignal: Equatable, Sendable {
        case phase(LinkMachine.Phase)
        /// A live link died under the phone (its stream ended or a probe went unanswered); deliberate
        /// redials (a resume, a transport switch, a retarget) are not drops.
        case dropped(reason: String)
        /// A dial failed (not one a newer dial cancelled); the first is retried at once, without a
        /// waiting phase, so this is where its reason is seen.
        case dialFailed(reason: String)
    }
    /// Runs right after a dial, in the same detached step (no main actor):
    /// the coordinator opens the channels it needs first (`auth`, `daemon`)
    /// and sends its setup batch, so the live list needs no main-actor turn
    /// per channel. Its result is held for the link (`takePrepared(for:)`).
    @ObservationIgnored public var prepare: (@Sendable (any MacLink, _ macID: String) async -> (any Sendable)?)?
    /// What `prepare` returned for the adopted link.
    @ObservationIgnored private var prepared: (link: ObjectIdentifier, value: any Sendable)?

    /// What `prepare` made for `link`, once (nil for another link, or taken).
    public func takePrepared(for link: any MacLink) -> (any Sendable)? {
        guard let prepared, prepared.link == ObjectIdentifier(link) else { return nil }
        self.prepared = nil
        return prepared.value
    }

    public init(
        transport: TransportKind,
        relayOnly: Bool = false,
        blockUDP: Bool = false,
        dialer: any MacLinkDialer,
        clock: any Clock<Duration> = ContinuousClock(),
        telemetry: ConnectivityTelemetry = .shared,
        beat: KeepaliveBeat = .live,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String
    ) {
        machine = LinkMachine(transport: transport, relayOnly: relayOnly, blockUDP: blockUDP)
        self.dialer = dialer
        self.clock = clock
        self.instants = ClockInstants(clock)
        self.beat = beat
        self.events = LinkConnectivityEvents(telemetry: telemetry)
        self.accessToken = accessToken
    }

    /// Warms the next dial in `teamID` (signaling socket, ICE servers); logs the steps.
    public func prewarm(baseURL: URL, teamID: String, deviceID: String) {
        let dialer = dialer
        let accessToken = accessToken
        // Detached: a task that starts on the main actor waits for it first.
        Task.detached { await Self.prewarm(dialer: dialer, accessToken: accessToken, baseURL: baseURL, teamID: teamID, deviceID: deviceID) }
    }

    /// Off the main actor: at launch it is busy drawing the first frames.
    private nonisolated static func prewarm(dialer: any MacLinkDialer, accessToken: @Sendable (Bool) async throws -> String,
                                            baseURL: URL, teamID: String, deviceID: String) async {
        guard let token = try? await accessToken(false) else { return }
        await dialer.updateAuthToken(baseURL: baseURL, teamID: teamID, deviceID: deviceID, accessToken: token)
        let steps = await dialer.prewarm(baseURL: baseURL, teamID: teamID, deviceID: deviceID, accessToken: token)
        guard !steps.isEmpty else { return }
        ConnectTimeline.shared.mark("prewarmed", detail: steps.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " "))
    }

    /// The token and the dial, off the main actor (verify/perf-latency.md: at
    /// launch the main actor is busy drawing the first frames, and the dial
    /// waited for it twice, about 0.45 s). Only adopting the link needs it.
    private nonisolated static func connect(dialer: any MacLinkDialer, endpoint: LinkEndpoint, transport: TransportKind,
                                            forceRefresh: Bool, events: LinkConnectivityEvents,
                                            accessToken: @Sendable (Bool) async throws -> String) async throws -> any MacLink {
        let token = try await accessToken(forceRefresh)
        await dialer.updateAuthToken(baseURL: endpoint.baseURL, teamID: endpoint.teamID, deviceID: endpoint.deviceID, accessToken: token)
        ConnectTimeline.shared.mark("token_ready")
        let link = try await dialer.dial(endpoint, transport: transport, accessToken: token)
        if let timed = link as? any TimedMacLink {
            let steps = timed.timings.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " ")
            ConnectTimeline.shared.mark("link_connected", detail: steps)
            events.connected(timed.timings)
        } else {
            ConnectTimeline.shared.mark("link_connected")
            events.connected([])
        }
        return link
    }

    /// Path updates come in bursts (one interface goes, another comes);
    /// the roam waits this long for the burst to end.
    nonisolated static let networkSettle: Duration = .milliseconds(500)
    @ObservationIgnored private var networkTask: Task<Void, Never>?

    /// The phone's network changed or came back: the live link moves onto it
    /// without a redial (WireGuard roams in place), and a link that already
    /// failed redials now instead of at its backoff.
    public func networkChanged(baseURL: URL, teamID: String, deviceID: String, onSettled: (@MainActor () -> Void)? = nil) {
        networkTask?.cancel()
        let dialer = dialer
        let accessToken = accessToken
        let clock = clock
        let events = events
        networkTask = Task { [weak self] in
            do { try await clock.sleep(for: Self.networkSettle) } catch { return }
            ConnectTimeline.shared.mark("network_changed")
            // Detached: the roam must not wait for the main actor.
            let steps = await Task.detached { () -> [(String, Double)] in
                guard let token = try? await accessToken(false) else { return [] }
                await dialer.updateAuthToken(baseURL: baseURL, teamID: teamID, deviceID: deviceID, accessToken: token)
                return await dialer.networkChanged(baseURL: baseURL, teamID: teamID, deviceID: deviceID, accessToken: token)
            }.value
            log.info("network changed: \(steps.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " "), privacy: .public)")
            ConnectTimeline.shared.mark("network_roamed", detail: steps.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " "))
            events.roamed(steps)
            guard let self, !Task.isCancelled else { return }
            let roamMs = steps.last.map { Int($0.1.rounded()) }
            self.onAccountEvent?(AccountEvent(
                kind: "roam",
                macDeviceId: self.machine.target?.macID,
                transport: self.machine.transport.rawValue,
                durationMs: roamMs,
                detail: steps.isEmpty ? "no_steps" : "roamed"
            ))
            self.send(.networkChanged)
            onSettled?()
        }
    }

    /// Sign-out: forget warm sockets and cached servers.
    public func resetWarmState() async {
        await dialer.resetWarmState()
    }
    public var transport: TransportKind { machine.transport }
    public var relayOnly: Bool { machine.relayOnly }
    public var blockUDP: Bool { machine.blockUDP }

    public func send(_ event: LinkMachine.Event) {
        let wasBackgrounded = machine.isBackgrounded
        let wasConnected = machine.phase.isConnected
        let effects = machine.handle(event)
        switch event {
        case .linkDropped(_, let reason), .shortLinkDropped(_, let reason), .probeFailed(_, let reason):
            if wasConnected, !machine.phase.isConnected { onSignal?(.dropped(reason: reason)) }
        default:
            break
        }
        quickProbe = (event == .foreground || event == .resume) && effects.contains { if case .probe = $0 { true } else { false } }
        if target != machine.target {
            target = machine.target
        }
        if phase != machine.phase {
            log.info("link \(String(describing: self.machine.phase), privacy: .public)")
            phase = machine.phase
            events.phaseChanged(phase, macID: machine.target?.macID)
            onSignal?(.phase(phase))
        }
        if media != machine.media {
            log.info("link media \(String(describing: self.machine.media), privacy: .public)")
            ConnectTimeline.shared.mark("media", detail: String(describing: machine.media))
            media = machine.media
            events.media(media)
        }
        if case .waiting(_, _, let reason, _) = machine.phase { lastFailure = reason }
        // Connected, closed (idle) or the Mac offline: a failure from before is not this Mac's state
        // now (Connect your Mac would say "Can't reach" for a Mac that came back).
        if machine.phase.isConnected || machine.phase == .idle || machine.phase == .macOffline { lastFailure = nil }
        for effect in effects { run(effect) }
        if wasBackgrounded != machine.isBackgrounded, phase.isConnected {
            probeTask?.cancel()
            probeTask = nil
            startHeartbeat(generation: machine.generation)
        }
    }

    private func run(_ effect: LinkMachine.Effect) {
        switch effect {
        case .close:
            closeStandby()
            dialTask?.cancel()
            watchTask?.cancel()
            heartbeatTask?.cancel()
            probeTask?.cancel()
            probeTask = nil
            retryTask?.cancel()
            prepared = nil
            connectedAt = nil
            if let link {
                self.link = nil
                onLink?(nil)
                Task { await link.close() }
            }
        case .dial(let generation, let macID, let transport):
            dialTask?.cancel()
            retryTask?.cancel()
            guard var endpoint = endpoint(macID) else {
                events.dialSkipped(macID: macID)
                send(.dialFailed(generation: generation, reason: "not registered yet"))
                return
            }
            endpoint.relayOnly = machine.relayOnly
            endpoint.blockUDP = machine.blockUDP
            endpoint.proxyOnly = DeveloperOptions.proxyOnly
            endpoint.dropWireGuard = DeveloperOptions.dropWireGuard
            endpoint.browserVideoOnChannel = DeveloperOptions.browserVideoOnChannel
            endpoint.forceRelay = DeveloperOptions.forceRelay
            log.info("dial \(transport.rawValue, privacy: .public) relayOnly=\(endpoint.relayOnly, privacy: .public) blockUDP=\(endpoint.blockUDP, privacy: .public) forceRelay=\(endpoint.forceRelay, privacy: .public) proxyOnly=\(endpoint.proxyOnly, privacy: .public) dropWireGuard=\(endpoint.dropWireGuard, privacy: .public)")
            let dialer = dialer
            let accessToken = accessToken
            let forceRefresh = refreshTokenNextDial
            refreshTokenNextDial = false
            ConnectTimeline.shared.mark("dial_start", detail: transport.rawValue)
            events.dialStarted(transport: transport, endpoint: endpoint)
            let events = events
            // The token, the dial and the coordinator's first channels start
            // now, off the main actor; this task (main actor) only waits for
            // the link and adopts it.
            let prepare = prepare
            let macDeviceID = endpoint.macDeviceID
            let dialStartedAt = instants.now()
            let work = Task.detached { () async throws -> (link: any MacLink, prepared: (any Sendable)?) in
                let link = try await Self.connect(dialer: dialer, endpoint: endpoint, transport: transport,
                                                  forceRefresh: forceRefresh, events: events, accessToken: accessToken)
                guard let prepare, !Task.isCancelled else { return (link, nil) }
                return (link, await prepare(link, macDeviceID))
            }
            dialTask = Task { [weak self] in
                do {
                    let (link, prepared) = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    guard let self, !Task.isCancelled, generation == self.machine.generation else {
                        if forceRefresh, Task.isCancelled { self?.refreshTokenNextDial = true }
                        await link.close()
                        return
                    }
                    let setupMs = Self.milliseconds(dialStartedAt.duration(to: self.instants.now()))
                    let path = link.connectedPath?.rawValue
                    self.onAccountEvent?(AccountEvent(
                        kind: "dial_ok",
                        macDeviceId: macDeviceID,
                        transport: transport.rawValue,
                        path: path,
                        setupMs: setupMs
                    ))
                    self.prepared = prepared.map { (ObjectIdentifier(link), $0) }
                    self.adopt(link, generation: generation)
                } catch {
                    log.error("dial failed: \(String(describing: error), privacy: .public)")
                    if forceRefresh, Task.isCancelled || error is CancellationError {
                        self?.refreshTokenNextDial = true
                    }
                    guard let self, !Task.isCancelled, !(error is CancellationError), generation == self.machine.generation else {
                        return
                    }
                    events.dialFailed(error, transport: transport)
                    let reason = Self.reason(error)
                    self.onSignal?(.dialFailed(reason: reason))
                    self.onAccountEvent?(AccountEvent(
                        kind: "dial_fail",
                        macDeviceId: macDeviceID,
                        transport: transport.rawValue,
                        setupMs: Self.milliseconds(dialStartedAt.duration(to: self.instants.now())),
                        reasonCode: Self.errorCode(error),
                        detail: reason
                    ))
                    if Self.sessionRevoked(error, afterRefresh: forceRefresh) {
                        // A fresh token was refused too: the account's session is
                        // gone, and no redial can fix that (matrix cell
                        // pairing_revoked_token).
                        self.send(.signedOut(generation: generation))
                        return
                    }
                    if Self.authRefused(error) { self.refreshTokenNextDial = true }
                    if let block = Self.networkBlock(error) {
                        self.send(.networkBlocked(generation: generation, block))
                    }
                    self.send(.dialFailed(generation: generation, reason: reason))
                }
            }
        case .scheduleRetry(let generation, let delay):
            retryTask?.cancel()
            let clock = clock
            retryTask = Task { [weak self] in
                do { try await clock.sleep(for: delay) } catch { return }
                self?.send(.retryDue(generation: generation))
            }
        case .probe(let generation):
            let base = quickProbe ? Self.foregroundProbeTimeout
                : (machine.isBackgrounded ? Self.backgroundProbeTimeout : Self.probeTimeout)
            quickProbe = false
            probe(generation: generation, timeout: scaledProbeTimeout(base))
        case .quickProbe(let generation):
            probe(generation: generation, timeout: scaledProbeTimeout(Self.presenceProbeTimeout))
        case .keepStandby:
            keepStandby()
        case .promoteStandby(let generation):
            promoteStandby(generation: generation)
        case .closeStandby:
            closeStandby()
        }
    }

    /// The live link becomes the standby: its heartbeat stops, its channels
    /// and the coordinator's hold on it stay (no `onLink(nil)`), and a loop
    /// probes it until it answers, closes or ``standbyLimit`` passes.
    private func keepStandby() {
        closeStandby()
        guard let link, let generation = machine.standby else { return }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        probeTask?.cancel()
        probeTask = nil
        self.link = nil
        standbyLink = link
        // The watch keeps running (cancelling it would end the link's state
        // stream); it reports the standby's close as `standbyLost`.
        standbyWatchTask = watchTask
        watchTask = nil
        ConnectTimeline.shared.mark("link_standby")
        let clock = clock
        standbyTask = Task { [weak self] in
            for _ in 0..<Self.standbyProbes where !Task.isCancelled {
                let result = await Self.race(timeout: Self.standbyProbeTimeout + Self.probeGrace, clock: clock) {
                    try await link.probe(timeout: Self.standbyProbeTimeout)
                }
                guard let self, !Task.isCancelled, self.machine.standby == generation else { return }
                if case .success(let rtt) = result {
                    ConnectTimeline.shared.mark("link_standby_alive", detail: rtt.map { "\($0) ms" } ?? "traffic")
                    self.send(.standbyAlive(generation: generation, path: link.connectedPath ?? .noPath, rttMillis: rtt))
                    return
                }
                do { try await clock.sleep(for: Self.standbyProbeEvery) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.send(.standbyLost(generation: generation))
        }
    }

    /// The standby answered first: it is the link again under `generation`,
    /// with its channels as they were. The redial is dropped.
    private func promoteStandby(generation: Int) {
        guard let standby = standbyLink else { return }
        dialTask?.cancel()
        dialTask = nil
        retryTask?.cancel()
        standbyTask?.cancel()
        standbyTask = nil
        standbyLink = nil
        watchTask?.cancel()
        watchTask = standbyWatchTask
        standbyWatchTask = nil
        prepared = nil
        // A redial adopted but not yet connected (`onLink` not called for it):
        // never handed to the coordinator, so it only closes.
        if let fresh = link, ObjectIdentifier(fresh) != ObjectIdentifier(standby) {
            Task { await fresh.close() }
        }
        link = standby
        ConnectTimeline.shared.mark("link_standby_promoted")
        onAccountEvent?(AccountEvent(
            kind: "standby_promote",
            macDeviceId: machine.target?.macID,
            transport: machine.transport.rawValue,
            path: standby.connectedPath?.rawValue
        ))
        onStandbyPromoted?(standby)
        startHeartbeat(generation: generation)
    }

    private func closeStandby() {
        standbyTask?.cancel()
        standbyTask = nil
        standbyWatchTask?.cancel()
        standbyWatchTask = nil
        if let standby = standbyLink {
            standbyLink = nil
            Task { await standby.close() }
        }
    }

    /// A channel on this link died or went silent while the link looked up
    /// (a terminal's liveness check): prove the link now with the quick
    /// probe, so a link that is really dead is redialed at once instead of
    /// after its heartbeat (Leo, 2026-11-21: "intermittent 30s lag/disconnects").
    /// A no-op while a probe runs or the link is not connected.
    public func suspect() {
        guard phase.isConnected else { return }
        run(.quickProbe(generation: machine.generation))
    }

    private func probe(generation: Int, timeout: Duration) {
        guard let link, phase.isConnected, generation == machine.generation, probeTask == nil else { return }
        let clock = clock
        probeStarts += 1
        lastProbeTimeout = timeout
        probeTask = Task { [weak self] in
            // The link's probe: the pong, or any frame from the Mac within the
            // timeout (a pong behind a busy queue on a slow relay is not a dead
            // link; closing such links was the "peer closed the link" 22 to
            // 24 s after link up of link-reliability-20261023.md). The race
            // stays as a bound: the FFI call ignores cancellation.
            let result = await Self.race(timeout: timeout + Self.probeGrace, clock: clock) {
                try await link.probe(timeout: timeout)
            }
            guard let self, !Task.isCancelled, generation == self.machine.generation else { return }
            self.probeTask = nil
            self.events.probed(result)
            switch result {
            case .success(let rtt):
                ConnectTimeline.shared.mark("link_alive", detail: rtt.map { "\($0) ms" } ?? "traffic")
                guard case .connected(_, let path, _) = self.phase else { return }
                // Alive without a pong: no new round trip to show (nil keeps the last one).
                self.send(.linkUpdated(generation: generation, path: path, rttMillis: rtt))
            case .failure(let error):
                let reason = Self.reason(error)
                self.onAccountEvent?(AccountEvent(
                    kind: "probe_timeout",
                    macDeviceId: self.machine.target?.macID,
                    transport: self.machine.transport.rawValue,
                    path: link.connectedPath?.rawValue,
                    reasonCode: Self.errorCode(error),
                    detail: reason
                ))
                self.send(.probeFailed(generation: generation, reason: reason))
            }
        }
    }

    private func adopt(_ link: any MacLink, generation: Int) {
        ConnectTimeline.shared.mark("link_adopted")
        self.link = link
        watchTask?.cancel()
        let states = link.states
        let id = ObjectIdentifier(link)
        watchTask = Task { [weak self] in
            for await state in states {
                guard let self, !Task.isCancelled else { return }
                // Kept beside a redial: only its close matters.
                if let standby = self.standbyLink, ObjectIdentifier(standby) == id {
                    if case .disconnected = state, let kept = self.machine.standby {
                        self.send(.standbyLost(generation: kept))
                    }
                    continue
                }
                // The live link, under whatever generation it has now (a
                // standby promoted back takes a new one).
                guard let live = self.link, ObjectIdentifier(live) == id else { return }
                let generation = self.machine.generation
                switch state {
                case .connected(_, let path, let rtt):
                    if case .connecting = self.machine.phase {
                        self.connected(link, generation: generation, path: path)
                    }
                    self.send(.linkUpdated(generation: generation, path: path, rttMillis: rtt))
                case .media(let state):
                    self.send(.mediaUpdated(generation: generation, state))
                case .disconnected(let reason):
                    log.info("link dropped: \(reason, privacy: .public)")
                    self.events.dropped(reason: reason)
                    let lifetime = self.connectedAt.map { $0.duration(to: self.instants.now()) }
                    self.connectedAt = nil
                    let durationMs = lifetime.map(Self.milliseconds)
                    let isShort = lifetime.map { $0 < Self.shortDropWindow } ?? false
                    self.onAccountEvent?(AccountEvent(
                        kind: isShort ? "short_lived_drop" : "link_drop",
                        macDeviceId: self.machine.target?.macID,
                        transport: self.machine.transport.rawValue,
                        path: link.connectedPath?.rawValue,
                        durationMs: durationMs,
                        detail: reason
                    ))
                    if let lifetime, lifetime >= Self.stableDuration {
                        self.send(.linkStabilized(generation: generation))
                    }
                    if isShort {
                        self.send(.shortLinkDropped(generation: generation, reason: reason))
                    } else {
                        self.send(.linkDropped(generation: generation, reason: reason))
                    }
                case .idle, .connecting:
                    break
                }
            }
        }
        // A link that knows it is up is connected now: the state stream's first
        // element would only say so a main-actor turn later.
        if let path = link.connectedPath, case .connecting = machine.phase {
            connected(link, generation: generation, path: path)
        }
    }

    /// Both adoption paths start liveness only after the machine is connected.
    private func connected(_ link: any MacLink, generation: Int, path: LinkPathKind) {
        connectedAt = instants.now()
        send(.dialSucceeded(generation: generation, path: path))
        onLink?(link)
        guard generation == machine.generation, phase.isConnected else { return }
        let initialTimeout = machine.isBackgrounded
            ? Self.backgroundProbeTimeout
            : scaledProbeTimeout(Self.foregroundProbeTimeout)
        probe(generation: generation, timeout: initialTimeout)
        startHeartbeat(generation: generation)
    }

    /// Scales foreground probe timeouts on high-RTT cellular/TURN links (>333 ms)
    /// to 6× measured RTT (capped at 8 s), while preserving the exact 5 s detection
    /// budget on LAN and normal-RTT paths.
    private func scaledProbeTimeout(_ base: Duration) -> Duration {
        guard !machine.isBackgrounded, case .connected(_, _, let rtt?) = machine.phase, rtt > 333 else {
            return base
        }
        return min(.seconds(8), max(base, .milliseconds(Int(rtt) * 6)))
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Int {
        Int(clamping: duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private nonisolated static func errorCode(_ error: any Error) -> String {
        if let error = error as? LinkError { return error.code }
        if let failure = error as? LiveAPI.Failure { return failure.code }
        return "other"
    }

    /// Replaced on scene activity changes; cancelled on close, and stops if
    /// the controller disappears or a newer link generation takes over.
    private func startHeartbeat(generation: Int) {
        heartbeatTask?.cancel()
        let clock = clock
        let beat = beat
        // Align Keepalives keeps the 2.5 s foreground beat and moves the
        // background one to the 10 s keepalive beat (never longer than 15 s).
        let interval = machine.isBackgrounded
            ? (beat.isOn ? KeepaliveBeat.period : Self.backgroundHeartbeat)
            : Self.heartbeat
        heartbeatStarts += 1
        heartbeatTask = Task { [weak self] in
            self?.heartbeatsBegun += 1
            var wait = beat.delay(toNextBeatOf: interval) ?? interval
            while !Task.isCancelled {
                self?.heartbeatSleeps += 1
                self?.lastHeartbeatWait = wait
                do { try await clock.sleep(for: wait) } catch { return }
                guard !Task.isCancelled, let self, generation == self.machine.generation, self.phase.isConnected else { return }
                if let toBeat = beat.delay(toNextBeatOf: interval) {
                    wait = self.alignedHeartbeat(generation: generation, interval: interval, toBeat: toBeat)
                    continue
                }
                // A frame from the Mac within the beat proves the link alive as
                // a pong would: probe only a link quiet for a whole beat, and
                // look again one beat after its last frame. Silence is then
                // probed as soon as it lasts a beat, so the 5 s bound holds
                // from the last frame, while a busy link (a streaming turn,
                // terminal output) sends no probes at all.
                if let quiet = self.link?.receivedAgo, quiet < interval {
                    wait = interval - quiet
                    continue
                }
                wait = interval
                self.run(.probe(generation: generation))
            }
        }
    }

    /// How far past a beat a wake still counts as on it (timer lateness).
    nonisolated static let beatTolerance: Duration = .milliseconds(50)

    /// One heartbeat wake with Align Keepalives on; returns the next wait.
    /// The rule above still holds (a link quiet for a whole beat is probed,
    /// so the 5 s bound holds from the last frame, and a link with traffic
    /// is not probed), and an idle link, whose only frames are keepalives,
    /// is probed on the beat, with the link ping and the sockets' pings.
    private func alignedHeartbeat(generation: Int, interval: Duration, toBeat: Duration) -> Duration {
        let quiet = link?.receivedAgo
        let onBeat = toBeat >= interval - Self.beatTolerance
        let idle = link?.trafficAgo.map { $0 >= interval } ?? false
        if quiet.map({ $0 >= interval }) ?? true || (onBeat && idle) {
            run(.probe(generation: generation))
            return toBeat
        }
        // The next beat, or one beat after the last frame, whichever is first.
        return min(toBeat, interval - (quiet ?? .zero))
    }

    /// `operation`'s result, or a timeout failure after `timeout`, whichever
    /// comes first. Not a task group: a group waits for every child before it
    /// returns, and the FFI ping ignores cancellation, so a ping on a link the
    /// Mac had already dropped (the app was suspended) held the probe until
    /// the link's own keepalive gave up 20 s later; input typed meanwhile was
    /// lost.
    nonisolated static func race<T: Sendable>(
        timeout: Duration, clock: any Clock<Duration>, _ operation: @escaping @Sendable () async throws -> T
    ) async -> Result<T, any Error> {
        let state = RaceState<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !state.attach(continuation) { return }
                let work = Task {
                    let result: Result<T, any Error>
                    do { result = .success(try await operation()) } catch { result = .failure(error) }
                    state.finish(result)
                }
                let timer = Task {
                    do { try await clock.sleep(for: timeout) } catch { return }
                    state.finish(.failure(LinkError(code: "timeout", message: "")))
                }
                state.setTasks(work: work, timer: timer)
            }
        } onCancel: {
            state.cancel()
        }
    }

    /// Whether `error` says the account's session was revoked: the cmux
    /// service answered 401 to a token minted fresh for this dial (an expired
    /// token is refused once, then refreshed; only a refused refresh is final).
    nonisolated static func sessionRevoked(_ error: any Error, afterRefresh: Bool) -> Bool {
        afterRefresh && authRefused(error)
    }

    /// Whether the cmux service refused the access token (a 401): minting it
    /// (`LiveAPI.Failure`), or the dial's signaling upgrade, which the Rust
    /// link reports as code `unauthorized`.
    nonisolated static func authRefused(_ error: any Error) -> Bool {
        if let failure = error as? LiveAPI.Failure { return failure.status == 401 }
        if let error = error as? LinkError { return error.code == LinkError.unauthorized }
        return false
    }

    /// The record of a dial that found no way to the Mac (`network_blocked`).
    nonisolated static func networkBlock(_ error: any Error) -> NetworkBlock? {
        guard let error = error as? LinkError, error.code == LinkError.networkBlocked else { return nil }
        return NetworkBlock(json: error.message)
    }

    /// What blocks the link on this network, while the quiet retries go on.
    public var networkBlock: NetworkBlock? { machine.networkBlock }

    /// A short, display-safe reason for a dial or link error.
    /// The mapping lives with ``LinkError`` (`displayReason`); never a code or a type name.
    nonisolated static func reason(_ error: any Error) -> String {
        if let error = error as? LinkError { return error.displayReason }
        if error is LiveAPI.Failure { return "the cmux service refused the request" }
        return String(UserFacingError.message(error, fallback: "the connection to the Mac failed").prefix(80))
    }
}

/// One winner for ``LinkController/race(timeout:clock:_:)`` and ``DaemonTerminalSession``.
final class RaceOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

/// Lock-protected state for ``LinkController/race(timeout:clock:_:)`` ensuring
/// the continuation is resumed exactly once and both child tasks cancel on win or cancellation.
private final class RaceState<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<T, any Error>, Never>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var completed: Result<T, any Error>?

    func attach(_ continuation: CheckedContinuation<Result<T, any Error>, Never>) -> Bool {
        let early: Result<T, any Error>? = lock.withLock {
            if let completed { return completed }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(returning: early)
            return false
        }
        return true
    }

    func setTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let shouldCancel: Bool = lock.withLock {
            if completed != nil { return true }
            self.work = work
            self.timer = timer
            return false
        }
        if shouldCancel {
            work.cancel()
            timer.cancel()
        }
    }

    func finish(_ result: Result<T, any Error>) {
        let toResolve: (CheckedContinuation<Result<T, any Error>, Never>?, Task<Void, Never>?, Task<Void, Never>?)? = lock.withLock {
            guard completed == nil else { return nil }
            completed = result
            let cont = continuation
            continuation = nil
            let w = work
            let t = timer
            work = nil
            timer = nil
            return (cont, w, t)
        }
        guard let (cont, w, t) = toResolve else { return }
        w?.cancel()
        t?.cancel()
        cont?.resume(returning: result)
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }
}
