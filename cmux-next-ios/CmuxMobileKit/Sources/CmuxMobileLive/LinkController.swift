import CmuxConnectivityTelemetry
import class CmuxMobileModel.ConnectTimeline
import class CmuxMobileModel.WorkspaceListLoadRecorder
import enum CmuxMobileModel.DeveloperOptions
import enum CmuxMobileModel.UserFacingError
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import Observation
#if canImport(OSLog)
import OSLog
#endif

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
    /// The app is in the background (``LinkMachine/isBackgrounded``): work that can wait for the foreground does.
    var isBackgrounded: Bool { machine.isBackgrounded }
    /// Bumped by every dial, close and wait the machine starts.
    public var dialGeneration: Int { machine.generation }
    @ObservationIgnored private let dialer: any MacLinkDialer
    /// Resolves a Mac id to a dial endpoint (nil until the phone is registered).
    @ObservationIgnored public var endpoint: @MainActor (String) -> LinkEndpoint? = { _ in nil }
    @ObservationIgnored private let accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
    /// The last dial was refused with 401: the next dial mints a fresh token.
    @ObservationIgnored private var refreshTokenNextDial = false
    @ObservationIgnored private let clock: any Clock<Duration>
    /// Settings → Transport → Align Keepalives: the heartbeat's beats.
    @ObservationIgnored private let beat: KeepaliveBeat
    /// Every dial, phase, probe, drop and roam, for connectivity telemetry (team: verbose).
    @ObservationIgnored private let events: LinkConnectivityEvents
    /// The dials in flight by generation: the current one and at most one earlier dial racing it
    /// (``LinkMachine/racing``).
    @ObservationIgnored private var dialTasks: [Int: Task<Void, Never>] = [:]
    /// How many dials have started, for tests.
    @ObservationIgnored private(set) var dialStarts = 0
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
    /// The most a slow link stretches ``presenceProbeTimeout`` to.
    nonisolated static let presenceProbeLimit: Duration = .seconds(6)
    /// The deadline of the probe after a presence change, for a link last measured at
    /// `rttMillis`: three round trips when that is more than ``presenceProbeTimeout``, at most
    /// ``presenceProbeLimit``. A fixed 1.5 s was less than one round trip on a slow relay
    /// (2026-12-10: 1.5 to 3.8 s measured), so every signaling reset of the Mac failed the
    /// probe of a link that was only slow, and the phone redialed it ("Reconnecting").
    nonisolated static func presenceProbeDeadline(rttMillis: UInt32?) -> Duration {
        guard let rttMillis else { return presenceProbeTimeout }
        return min(max(presenceProbeTimeout, .milliseconds(Int(rttMillis) * 3)), presenceProbeLimit)
    }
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
    /// How long a redial that lands waits for a link kept after an unanswered probe: the kept
    /// link's first standby probe and its gap (1.25 s from the moment it was kept). A redial
    /// that lands later is the link at once; one that lands sooner waits out the rest, and the
    /// kept link wins if it answers (``LinkMachine/landed``). A kept link that is really gone
    /// costs a fast redial at most this, once.
    nonisolated static let standbySettle: Duration = standbyProbeTimeout + standbyProbeEvery
    /// The timer of ``standbySettle``, and what a dial started beside the kept link reads to
    /// leave its first channels unopened until then (``StandbySettle``).
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// The kept link is still inside ``standbySettle`` (``LinkMachine/standbyUnsettled``).
    var settlePending: Bool { machine.standbyUnsettled }
    @ObservationIgnored private var settle: StandbySettle?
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
    /// Every phase change and every drop of a live link, for the connectivity incident detector.
    @ObservationIgnored public var onSignal: (@MainActor (LinkSignal) -> Void)?

    /// What ``onSignal`` reports.
    public enum LinkSignal: Equatable, Sendable {
        case phase(LinkMachine.Phase)
        /// A live link died under the phone (its stream ended or a probe went unanswered); deliberate
        /// redials (a resume, a transport switch, a retarget) are not drops.
        case dropped(reason: String)
        /// A dial failed (not one a newer dial cancelled); the first is retried at once, without a
        /// waiting phase, so this is where its reason is seen.
        /// `code` is the Rust link's error code as a safe code (`LinkError.code`), else a fixed word.
        case dialFailed(reason: String, code: String)
        /// The link kept beside a redial answered first and is the link again, with its channels
        /// as they were (make before break): nothing was handed over (`onLink` is not called).
        case kept
        /// The link kept as standby is gone and no link is up: it closed, or stayed silent past
        /// ``LinkController/standbyLimit``. No phase change says it (the phase was already
        /// offline, connecting or waiting).
        case standbyEnded
    }
    /// Whether a link is kept as standby (``LinkMachine/standby``): not connected, not yet given up.
    public var holdsStandby: Bool { machine.standby != nil }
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
        latency: LatencyRecorder = .shared,
        beat: KeepaliveBeat = .live,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String
    ) {
        machine = LinkMachine(transport: transport, relayOnly: relayOnly, blockUDP: blockUDP)
        machine.holdsLandedDial = true
        self.dialer = dialer
        self.clock = clock
        self.beat = beat
        self.events = LinkConnectivityEvents(telemetry: telemetry, latency: latency)
        self.accessToken = accessToken
    }

    /// Warms the next dial in `teamID` (signaling socket, ICE servers); logs the steps.
    public func prewarm(baseURL: URL, teamID: String, deviceID: String) {
        // A revoked session opens no signaling socket with its refused token.
        guard phase != .signedOut else { return }
        let dialer = dialer
        let accessToken = accessToken
        // Detached: a task that starts on the main actor waits for it first.
        Task.detached { await Self.prewarm(dialer: dialer, accessToken: accessToken, baseURL: baseURL, teamID: teamID, deviceID: deviceID) }
    }

    /// Off the main actor: at launch it is busy drawing the first frames.
    private nonisolated static func prewarm(dialer: any MacLinkDialer, accessToken: @Sendable (Bool) async throws -> String,
                                            baseURL: URL, teamID: String, deviceID: String) async {
        guard let token = try? await accessToken(false) else { return }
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
        ConnectTimeline.shared.mark("token_ready")
        let dialStart = events.latency.now()
        let link: any MacLink
        do {
            link = try await dialer.dial(endpoint, transport: transport, accessToken: token)
        } catch {
            // A dial a newer one cancelled is not an outcome.
            if !(error is CancellationError), !Task.isCancelled {
                events.dialTimed(since: dialStart, outcome: (error as? LinkError)?.isTimeout == true ? .timeout : .fail, transport: transport)
            }
            throw error
        }
        events.dialTimed(since: dialStart, outcome: .ok, transport: transport)
        if let timed = link as? any TimedMacLink {
            let steps = timed.timings.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " ")
            ConnectTimeline.shared.mark("link_connected", detail: steps)
            events.connected(timed.timings, transport: transport)
            WorkspaceListLoadRecorder.shared.noteLink(macID: endpoint.macDeviceID, path: nil,
                                                      transport: LatencyRecorder.Transport(transport).rawValue,
                                                      dialSteps: timed.timings)
        } else {
            ConnectTimeline.shared.mark("link_connected")
            events.connected([], transport: transport)
        }
        return link
    }

    /// Path updates come in bursts (one interface goes, another comes);
    /// the roam waits this long for the burst to end.
    nonisolated static let networkSettle: Duration = .milliseconds(150)
    @ObservationIgnored private var networkTask: Task<Void, Never>?

    /// The phone's network changed or came back: the live link moves onto it
    /// without a redial (WireGuard roams in place), and a link that already
    /// failed redials now instead of at its backoff.
    public func networkChanged(baseURL: URL, teamID: String, deviceID: String) {
        networkTask?.cancel()
        let dialer = dialer
        let accessToken = accessToken
        let clock = clock
        let events = events
        networkTask = Task { [weak self] in
            do { try await clock.sleep(for: Self.networkSettle) } catch { return }
            ConnectTimeline.shared.mark("network_changed")
            // Revoked (now or during the settle): no roam with the refused token.
            guard self?.phase != .signedOut else { return }
            // Detached: the roam must not wait for the main actor.
            let steps = await Task.detached { () -> [(String, Double)] in
                guard let token = try? await accessToken(false) else { return [] }
                return await dialer.networkChanged(baseURL: baseURL, teamID: teamID, deviceID: deviceID, accessToken: token)
            }.value
            log.info("network changed: \(steps.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " "), privacy: .public)")
            ConnectTimeline.shared.mark("network_roamed", detail: steps.map { "\($0.0)=\(Int($0.1.rounded()))" }.joined(separator: " "))
            events.roamed(steps)
            guard let self, !Task.isCancelled else { return }
            self.send(.networkChanged)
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
        let heldStandby = machine.standby != nil
        let before = machine.phase
        let effects = machine.handle(event)
        // One row per event: what restarted a dial is read from the log, not inferred from timing.
        if !event.isRoutine || !effects.isEmpty || before != machine.phase {
            let did = effects.isEmpty ? "nothing" : effects.map(\.logName).joined(separator: " ")
            log.info("link event \(event.logName, privacy: .public) in \(before.logName, privacy: .public): \(did, privacy: .public)")
        }
        switch event {
        case .linkDropped(_, let reason), .probeFailed(_, let reason):
            if wasConnected, !machine.phase.isConnected {
                if reconnectStart == nil { reconnectStart = events.latency.now() }
                onSignal?(.dropped(reason: reason))
            }
        default:
            break
        }
        let resumed = if case .resumed = event { true } else { false }
        quickProbe = (event == .foreground || event == .resume || resumed) && effects.contains { if case .probe = $0 { true } else { false } }
        if target != machine.target {
            target = machine.target
        }
        if phase != machine.phase {
            log.info("link \(String(describing: self.machine.phase), privacy: .public)")
            let previous = phase
            phase = machine.phase
            events.phaseChanged(phase, macID: machine.target?.macID)
            noteLatency(from: previous, to: phase)
            onSignal?(.phase(phase))
        }
        // After the phase, so a listener reads the link as it now is.
        if heldStandby, machine.standby == nil, !machine.phase.isConnected { onSignal?(.standbyEnded) }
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
        // Before the effects: a background probe still out is cancelled first, so a probe an
        // effect starts now (a short resume's quick probe) is the one that runs.
        if wasBackgrounded != machine.isBackgrounded, phase.isConnected {
            probeTask?.cancel()
            probeTask = nil
            startHeartbeat(generation: machine.generation)
        }
        for effect in effects { run(effect) }
    }

    /// Cancels every dial in flight but `keep`'s. The dialer hears it (``MacLinkDialer/dial``
    /// runs in the cancelled task): the Rust dial ends and tells the Mac, so no link comes up
    /// for it. A dial that had already landed closes its link here.
    private func cancelDials(except keep: Int? = nil) {
        for (generation, task) in dialTasks where generation != keep { task.cancel() }
        dialTasks = dialTasks.filter { $0.key == keep }
    }

    /// When the live link dropped under the phone and has not come back (``LatencyRecorder/now()``),
    /// for the `reconnect` time to usable. A deliberate redial (a resume, a transport switch, a
    /// retarget) is not a drop. Cleared when the link closes on purpose, the Mac goes offline or
    /// the session ends.
    @ObservationIgnored private var reconnectStart: TimeInterval?

    /// Observability for a phase change: the round trip a connect measured, how long a drop took
    /// to come back, and what the launch record says about the link.
    private func noteLatency(from old: LinkMachine.Phase, to new: LinkMachine.Phase) {
        switch new {
        case .connected(let transport, let path, let rtt):
            ConnectTimeline.shared.updateLaunchFacts {
                $0.transport = .init(transport)
                $0.path = .init(path)
            }
            if let macID = machine.target?.macID {
                WorkspaceListLoadRecorder.shared.noteLink(macID: macID, path: LatencyRecorder.Path(path).rawValue,
                                                          transport: LatencyRecorder.Transport(transport).rawValue)
            }
            guard !old.isConnected else { return }
            events.linkUp(transport: transport, path: path, rtt: rtt)
            if let start = reconnectStart {
                reconnectStart = nil
                events.reconnected(since: start, transport: transport, path: path)
            }
        case .connecting, .waiting:
            break
        case .idle, .macOffline, .signedOut:
            reconnectStart = nil
        }
    }

    private func run(_ effect: LinkMachine.Effect) {
        switch effect {
        case .close:
            closeStandby()
            cancelDials()
            watchTask?.cancel()
            heartbeatTask?.cancel()
            probeTask?.cancel()
            probeTask = nil
            retryTask?.cancel()
            prepared = nil
            if let link {
                self.link = nil
                onLink?(nil)
                Task { await link.close() }
            }
        case .dial(let generation, let macID, let transport):
            // A dial the machine still lets land (``LinkMachine/racing``) keeps running.
            cancelDials(except: machine.racing)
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
            // Beside a link kept a moment ago, this dial's link may yet lose to it and close:
            // it opens no channel and sends the Mac nothing until that is settled.
            let settle = settle
            let work = Task.detached { () async throws -> (link: any MacLink, prepared: (any Sendable)?) in
                let link = try await Self.connect(dialer: dialer, endpoint: endpoint, transport: transport,
                                                  forceRefresh: forceRefresh, events: events, accessToken: accessToken)
                guard let prepare, !Task.isCancelled, settle?.isPending != true else { return (link, nil) }
                return (link, await prepare(link, macDeviceID))
            }
            dialStarts += 1
            dialTasks[generation] = Task { [weak self] in
                do {
                    let (link, prepared) = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    guard let self else {
                        await link.close()
                        return
                    }
                    self.dialTasks[generation] = nil
                    guard !Task.isCancelled, self.machine.accepts(dial: generation) else {
                        await link.close()
                        return
                    }
                    // The first dial to land is the link; one racing it closes when it lands.
                    self.cancelDials()
                    if generation != self.machine.generation { ConnectTimeline.shared.mark("link_race_won", detail: "earlier dial") }
                    // A link adopted before this one that has not said it is up yet (its first state
                    // still to come) is replaced, and closed rather than left open on the Mac.
                    if let pending = self.link, ObjectIdentifier(pending) != ObjectIdentifier(link) {
                        self.link = nil
                        Task { await pending.close() }
                    }
                    self.prepared = prepared.map { (ObjectIdentifier(link), $0) }
                    self.adopt(link, generation: generation)
                } catch {
                    log.error("dial failed: \(String(describing: error), privacy: .public)")
                    self?.dialTasks[generation] = nil
                    // A dial cancelled by a newer one (re-target, foreground) is not a failure.
                    if !Task.isCancelled, !(error is CancellationError), self?.machine.accepts(dial: generation) == true {
                        events.dialFailed(error, transport: transport)
                        self?.onSignal?(.dialFailed(reason: Self.reason(error), code: LinkConnectivityEvents.errorCode(error)))
                    }
                    // A dial given up ends where it runs now (``FFIMacLink``), so it throws: the
                    // machine that gave it up has moved on and is told nothing. Told of a failure,
                    // it retried: one more dial, and one more link for the Mac to bring up and drop.
                    if Task.isCancelled || error is CancellationError { return }
                    if Self.sessionRevoked(error, afterRefresh: forceRefresh) {
                        // A fresh token was refused too: the account's session is
                        // gone, and no redial can fix that (matrix cell
                        // pairing_revoked_token).
                        self?.send(.signedOut(generation: generation))
                        return
                    }
                    if Self.authRefused(error) { self?.refreshTokenNextDial = true }
                    if let block = Self.networkBlock(error) {
                        self?.send(.networkBlocked(generation: generation, block))
                    }
                    self?.send(.dialFailed(generation: generation, reason: Self.reason(error)))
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
            let timeout = quickProbe ? Self.foregroundProbeTimeout
                : (machine.isBackgrounded ? Self.backgroundProbeTimeout : Self.probeTimeout)
            quickProbe = false
            probe(generation: generation, timeout: timeout)
        case .quickProbe(let generation):
            var rtt: UInt32?
            if case .connected(_, _, let measured) = phase { rtt = measured }
            probe(generation: generation, timeout: Self.presenceProbeDeadline(rttMillis: rtt))
        case .keepStandby:
            keepStandby()
        case .promoteStandby(let generation):
            promoteStandby(generation: generation)
        case .closeStandby:
            closeStandby()
        case .handOver(let generation):
            guard let link, generation == machine.generation, phase.isConnected else { return }
            ConnectTimeline.shared.mark("link_handed_over", detail: "the kept link stayed silent")
            handOver(link)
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
        if machine.standbyUnsettled {
            let settle = StandbySettle()
            self.settle = settle
            settleTask = Task { [weak self] in
                do { try await clock.sleep(for: Self.standbySettle) } catch { return }
                settle.end()
                self?.send(.standbySettled(generation: generation))
            }
        }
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
        cancelDials()
        retryTask?.cancel()
        endSettle()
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
        startHeartbeat(generation: generation)
        onSignal?(.kept)
    }

    /// The kept link's settle window is over (it answered, closed, or its time passed).
    private func endSettle() {
        settleTask?.cancel()
        settleTask = nil
        settle?.end()
        settle = nil
    }

    private func closeStandby() {
        endSettle()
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
            var transport: TransportKind? = self.machine.transport
            var path: LinkPathKind?
            if case .connected(let connectedTransport, let connectedPath, _) = self.phase {
                transport = connectedTransport
                path = connectedPath
            }
            self.events.probed(result, transport: transport, path: path)
            switch result {
            case .success(let rtt):
                ConnectTimeline.shared.mark("link_alive", detail: rtt.map { "\($0) ms" } ?? "traffic")
                guard case .connected(_, let path, _) = self.phase else { return }
                // Alive without a pong: no new round trip to show (nil keeps the last one).
                self.send(.linkUpdated(generation: generation, path: path, rttMillis: rtt))
            case .failure(let error):
                self.send(.probeFailed(generation: generation, reason: Self.reason(error)))
            }
        }
    }

    /// Sends what `link` measured since it was last asked (``MacLink/takeLinkProof()``) with the
    /// link's latency records, keyed by how it travels now. Called on the heartbeat's own wake and
    /// when the link drops, so nothing runs on a timer for it.
    private func noteLinkProof(of link: any MacLink) {
        guard let proof = link.takeLinkProof() else { return }
        var transport: TransportKind? = machine.transport
        var path: LinkPathKind?
        if case .connected(let connectedTransport, let connectedPath, _) = phase {
            transport = connectedTransport
            path = connectedPath
        }
        events.measured(proof, transport: transport, path: path)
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
                    // Before the phase leaves connected: the drop is keyed by how the link travelled.
                    self.noteLinkProof(of: link)
                    self.events.dropped(reason: reason)
                    self.send(.linkDropped(generation: generation, reason: reason))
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

    /// Both adoption paths start liveness only after the machine is connected. `dialed` is the
    /// generation of the dial that brought the link up; an earlier dial that won a race is the
    /// link under the machine's current one.
    private func connected(_ link: any MacLink, generation dialed: Int, path: LinkPathKind) {
        send(.dialSucceeded(generation: dialed, path: path))
        // Held beside a kept link that may still answer (``LinkMachine/landed``): not handed
        // over, no channel opened on it; `.handOver` follows, or it closes.
        guard phase.isConnected else {
            ConnectTimeline.shared.mark("link_held", detail: "waiting for the kept link")
            return
        }
        handOver(link)
    }

    /// The link is the coordinator's from here, and its liveness starts.
    private func handOver(_ link: any MacLink) {
        let generation = machine.generation
        onLink?(link)
        guard generation == machine.generation, phase.isConnected else { return }
        probe(generation: generation, timeout: machine.isBackgrounded ? Self.backgroundProbeTimeout : Self.foregroundProbeTimeout)
        startHeartbeat(generation: generation)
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
                // The beat this loop already wakes on carries what the link measured: no timer of its own.
                if let link = self.link { self.noteLinkProof(of: link) }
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
        let once = RaceOnce()
        return await withCheckedContinuation { continuation in
            let work = Task {
                let result: Result<T, any Error>
                do { result = .success(try await operation()) } catch { result = .failure(error) }
                if once.claim() { continuation.resume(returning: result) }
            }
            Task {
                try? await clock.sleep(for: timeout)
                if once.claim() {
                    work.cancel()
                    continuation.resume(returning: .failure(LinkError(code: "timeout", message: "")))
                }
            }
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
        if let failure = error as? any LinkServiceFailure { return failure.status == 401 }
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

    /// A short, display-safe reason for a dial or link error, lower case: it follows a line's own
    /// words ("WebRTC failed: …", "Workspaces: …"). Said on its own, use ``line(_:macName:)``.
    /// The mapping lives with ``LinkError`` (`displayReason`); never a code or a type name.
    nonisolated static func reason(_ error: any Error) -> String {
        if let error = error as? LinkError { return error.displayReason }
        if error is any LinkServiceFailure { return "the cmux service refused the request" }
        return String(UserFacingError.message(error, fallback: "the connection to the Mac failed").prefix(80))
    }

    /// ``reason(_:)`` said on its own (the chat's top notice, a send that came back, a toast, an
    /// alert): sentence case, naming the Mac when the caller knows it ("Reconnecting to Studio Mac…").
    /// The mapping lives with ``LinkError`` (`displayLine(macName:)`).
    nonisolated static func line(_ error: any Error, macName: String? = nil) -> String {
        if let error = error as? LinkError { return error.displayLine(macName: macName) }
        // The service's own sentence (LiveAPI.Failure's), an Apple error's, or the fallback line.
        return UserFacingError.message(error, fallback: LinkError.failedLine(macName: macName))
    }
}

/// Whether a link kept after an unanswered probe is still inside ``LinkController/standbySettle``,
/// read off the main actor by the dial started beside it.
final class StandbySettle: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = true
    var isPending: Bool { lock.withLock { pending } }
    func end() { lock.withLock { pending = false } }
}

/// One winner for ``LinkController/race(timeout:clock:_:)``.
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
