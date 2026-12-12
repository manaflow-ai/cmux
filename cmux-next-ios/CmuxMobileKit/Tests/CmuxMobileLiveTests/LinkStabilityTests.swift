import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

// ios-link-stability (2026-12-05). Aziz's two Macs' hostd logs for the day: 138 links up, 37 of them
// closed within 1 s, 28 of those with a second dial to the same Mac in flight (the phone dropped the
// first dial's link when it landed, because a network change, the Mac's presence or a resume had
// restarted the dial). Every return to the app closed the live link and dialed a new one (the Mac
// logs it as "peer closed", relinked 0.1 to 0.5 s later), and the phone said "Reconnecting…" then
// "Connected" each time.
//
// The machine now (1) keeps the link across a short background and probes it, keeps it beside the
// redial after a long one; (2) lets a dial in flight race the one that restarted it, the first up
// being the link. The banner part is `ReconnectQuietTests` (iOS only).

private let studio = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

private func connectedMachine(keepsStandby: Bool = true) -> LinkMachine {
    var machine = LinkMachine(transport: .wireGuard)
    machine.keepsStandby = keepsStandby
    _ = machine.handle(.target(studio))
    _ = machine.handle(.dialSucceeded(generation: machine.generation, path: .direct))
    return machine
}

@Suite struct LinkResumeAwayTests {
    /// The Mac closes a link it heard nothing on for its keepalive timeout (20 s); a suspension
    /// shorter than that leaves the link alive on its side.
    @Test func shortSuspendIsTheMacsKeepaliveTimeout() {
        #expect(LinkMachine.shortSuspend == .seconds(20))
    }

    /// An app switch: the live link and every channel on it stay; one quick probe checks it.
    @Test(arguments: [Duration.milliseconds(300), .seconds(1), .seconds(5), .milliseconds(19_999)])
    func aShortBackgroundKeepsTheLinkAndOnlyProbesIt(away: Duration) {
        var machine = connectedMachine()
        let generation = machine.generation
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: away)) == [.quickProbe(generation: generation)])
        #expect(machine.phase.isConnected)
        #expect(machine.generation == generation, "no redial")
        #expect(!machine.isBackgrounded)
    }

    /// The quick probe goes unanswered (the Mac restarted meanwhile): the usual probe-failed path,
    /// the link kept beside the redial.
    @Test func aShortBackgroundOnADeadLinkKeepsItBesideTheRedial() {
        var machine = connectedMachine()
        _ = machine.handle(.background)
        _ = machine.handle(.resumed(after: .seconds(3)))
        #expect(machine.handle(.probeFailed(generation: 1, reason: "timeout")) == [.keepStandby, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.standby == 1)
    }

    /// Longer than the Mac's keepalive timeout: the link may be gone, so the dial starts at once, but
    /// the old link stays beside it; if it answers first, nothing is re-attached.
    @Test(arguments: [Duration.seconds(20), .seconds(60), .seconds(8 * 3600)])
    func aLongBackgroundDialsAtOnceWithTheLinkKeptBeside(away: Duration) {
        var machine = connectedMachine()
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: away)) == [.keepStandby, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.standby == 1)
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        // The old link answered first: it is the link again; the redial is dropped.
        var alive = machine
        #expect(alive.handle(.standbyAlive(generation: 1, path: .turn, rttMillis: 30)) == [.promoteStandby(generation: 3)])
        #expect(alive.phase == .connected(.wireGuard, .turn, rttMillis: 30))
        #expect(alive.handle(.dialSucceeded(generation: 2, path: .direct)) == [], "the dropped redial's late link is not adopted")
        // The redial landed first: the old link closes.
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .direct)) == [.closeStandby])
        #expect(machine.standby == nil)
    }

    @Test func aLongBackgroundWithoutStandbyClosesAndRedials() {
        var machine = connectedMachine(keepsStandby: false)
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: .seconds(60))) == [.close, .dial(generation: 2, macID: "m1", transport: .wireGuard)])
    }

    /// A retry waiting out its backoff across the background dials now.
    @Test func aWaitingRetryDialsOnResume() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(studio))
        _ = machine.handle(.dialFailed(generation: 1, reason: "x"))
        _ = machine.handle(.dialFailed(generation: 2, reason: "x"))
        guard case .waiting = machine.phase else { Issue.record("expected waiting"); return }
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: .seconds(2))) == [.dial(generation: 4, macID: "m1", transport: .wireGuard)])
    }

    /// Nothing to resume: no Mac, an offline Mac, a scene that never went to the background.
    @Test func aResumeWithNothingToResumeOnlyForegrounds() {
        var idle = LinkMachine(transport: .wireGuard)
        _ = idle.handle(.background)
        #expect(idle.handle(.resumed(after: .seconds(60))).isEmpty)
        var notBackgrounded = connectedMachine()
        #expect(notBackgrounded.handle(.resumed(after: .seconds(60))) == [.probe(generation: 1)])
        var offline = LinkMachine(transport: .wireGuard)
        _ = offline.handle(.target(LinkMachine.Target(macID: "m1", name: "Studio", isOnline: false)))
        _ = offline.handle(.background)
        #expect(offline.handle(.resumed(after: .seconds(60))).isEmpty)
    }
}

@Suite struct LinkDialRaceTests {
    /// A network change while a dial is in flight starts another and keeps the first: whichever
    /// lands first is the link, under the current generation, and the other is ignored.
    @Test func aRestartedDialStillLandsAndIsTheLink() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        #expect(machine.handle(.networkChanged) == [.dial(generation: 3, macID: "m1", transport: .wireGuard)])
        #expect(machine.racing == 2)
        #expect(machine.accepts(dial: 2) && machine.accepts(dial: 3))
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turn)) == [])
        #expect(machine.phase == .connected(.wireGuard, .turn, rttMillis: nil))
        #expect(machine.generation == 3, "the winner is the link under the current generation")
        #expect(machine.racing == nil)
        // The other dial's late link and failure change nothing.
        #expect(machine.handle(.dialSucceeded(generation: 3, path: .direct)) == [])
        #expect(machine.handle(.dialFailed(generation: 3, reason: "timeout")) == [])
        #expect(machine.phase == .connected(.wireGuard, .turn, rttMillis: nil))
        #expect(machine.handle(.linkUpdated(generation: 3, path: .direct, rttMillis: 12)) == [])
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: 12))
    }

    @Test func theNewDialCanWinToo() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = machine.handle(.macSignaled)
        #expect(machine.racing == 2)
        _ = machine.handle(.dialSucceeded(generation: 3, path: .direct))
        #expect(machine.phase.isConnected)
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turn)) == [])
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: nil))
    }

    /// The racer failing leaves the current dial alone: no retry, no failure shown.
    @Test func theRacersFailureLeavesTheCurrentDial() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = machine.handle(.networkChanged)
        #expect(machine.handle(.dialFailed(generation: 2, reason: "timeout")) == [])
        #expect(machine.racing == nil)
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        #expect(machine.generation == 3)
    }

    /// The current dial failing first retries at once, and the earlier dial still races the retry.
    @Test func theSilentRetryKeepsTheRacer() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = machine.handle(.networkChanged)
        #expect(machine.handle(.dialFailed(generation: 3, reason: "x")) == [.dial(generation: 4, macID: "m1", transport: .wireGuard)])
        #expect(machine.racing == 2)
        _ = machine.handle(.dialSucceeded(generation: 2, path: .direct))
        #expect(machine.phase.isConnected)
    }

    /// At most one earlier dial races: a second restart drops the oldest.
    @Test func onlyTheLatestEarlierDialRaces() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = machine.handle(.networkChanged)
        _ = machine.handle(.networkChanged)
        #expect(machine.racing == 3)
        #expect(!machine.accepts(dial: 2))
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .direct)) == [])
        #expect(!machine.phase.isConnected)
        _ = machine.handle(.dialSucceeded(generation: 3, path: .direct))
        #expect(machine.phase.isConnected)
    }

    /// A resume while a dial is in flight across the suspension races it too.
    @Test func aResumeRacesTheDialInFlight() {
        var machine = LinkMachine(transport: .wireGuard)
        _ = machine.handle(.target(studio))
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: .seconds(40))) == [.dial(generation: 2, macID: "m1", transport: .wireGuard)])
        #expect(machine.racing == 1)
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        #expect(machine.phase.isConnected)
    }

    /// A deliberate redial (transport, relay-only, a new Mac, a retry after a wait) races nothing:
    /// a link of the old settings is never adopted.
    @Test func aDeliberateRedialDropsTheRacer() {
        var machine = connectedMachine()
        _ = machine.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = machine.handle(.networkChanged)
        #expect(machine.racing == 2)
        _ = machine.handle(.relayOnly(true))
        #expect(machine.racing == nil)
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .direct)) == [])
        #expect(machine.handle(.dialSucceeded(generation: 3, path: .direct)) == [])
        #expect(!machine.phase.isConnected)
        // Waiting out a backoff drops it too.
        var waiting = connectedMachine()
        _ = waiting.handle(.linkDropped(generation: 1, reason: "network lost"))
        _ = waiting.handle(.networkChanged)
        _ = waiting.handle(.dialFailed(generation: 3, reason: "x"))
        _ = waiting.handle(.dialFailed(generation: 4, reason: "x"))
        guard case .waiting = waiting.phase else { Issue.record("expected waiting"); return }
        #expect(waiting.racing == nil)
        #expect(waiting.handle(.dialSucceeded(generation: 2, path: .direct)) == [])
    }

    @Test func redialingIsConnectingOrARetryThatIsNotOffline() {
        let offline = LinkController.reason(LinkError(code: "offline", message: ""))
        #expect(LinkMachine.Phase.connecting(.wireGuard, attempt: 1).isRedialing)
        #expect(LinkMachine.Phase.waiting(.wireGuard, attempt: 2, reason: "timeout", retryIn: .seconds(1)).isRedialing)
        #expect(!LinkMachine.Phase.waiting(.wireGuard, attempt: 2, reason: offline, retryIn: .seconds(1)).isRedialing)
        #expect(!LinkMachine.Phase.connected(.wireGuard, .direct, rttMillis: nil).isRedialing)
        #expect(!LinkMachine.Phase.macOffline.isRedialing)
        #expect(!LinkMachine.Phase.idle.isRedialing)
    }
}

// MARK: The controller

/// A link that is up when its dial returns, and records its close and probes.
private final class RaceLink: MacLink, @unchecked Sendable {
    let transport: TransportKind = .wireGuard
    let states: AsyncStream<LinkState>
    let continuation: AsyncStream<LinkState>.Continuation
    let connectedPath: LinkPathKind?
    private let lock = NSLock()
    private var closed = false
    private var silent = false
    private var probes = 0
    var isClosed: Bool { lock.withLock { closed } }
    var probeCount: Int { lock.withLock { probes } }

    init(path: LinkPathKind) {
        connectedPath = path
        (states, continuation) = AsyncStream.makeStream()
        continuation.yield(.connected(.wireGuard, path, rttMillis: nil))
    }
    func dropSilently() { lock.withLock { silent = true } }
    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        throw LinkError(code: "unknown_service", message: service)
    }
    func ping() async throws -> UInt32 { 1 }
    func probe(timeout: Duration) async throws -> UInt32? {
        let isSilent = lock.withLock { probes += 1; return silent }
        if isSilent { try await Task.sleep(for: .seconds(60)) } // test: a silent peer that never answers within the test
        return 1
    }
    func close() async {
        lock.withLock { closed = true }
        continuation.finish()
    }
}

/// Each dial waits until the test releases it, in any order, as two dials racing on the wire do.
/// Dial `n`'s link takes path `paths[n]` (direct by default).
private final class GatedDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    private var opened: Set<Int> = []
    private var made: [Int: RaceLink] = [:]
    let paths: [Int: LinkPathKind]
    /// Dials that open without waiting (the first link, say).
    init(paths: [Int: LinkPathKind] = [:], openAtOnce: Set<Int> = []) {
        self.paths = paths
        opened = openAtOnce
    }
    var dials: Int { lock.withLock { started } }
    func link(_ number: Int) -> RaceLink? { lock.withLock { made[number] } }

    func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink {
        let number = lock.withLock { started += 1; return started }
        await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if opened.contains(number) { return true }
                gates[number] = gate
                return false
            }
            if go { gate.resume() }
        }
        let link = RaceLink(path: paths[number] ?? .direct)
        lock.withLock { made[number] = link }
        return link
    }

    func release(_ number: Int) {
        let gate = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            opened.insert(number)
            return gates.removeValue(forKey: number)
        }
        gate?.resume()
    }
}

@MainActor
@Suite struct LinkControllerRaceTests {
    private func controller(_ dialer: any MacLinkDialer, clock: LinkTestClock) -> LinkController {
        let controller = LinkController(transport: .wireGuard, dialer: dialer, clock: clock, beat: .off) { _ in "token" }
        controller.endpoint = {
            LinkEndpoint(baseURL: URL(string: "https://example.invalid")!, teamID: "t", deviceID: "d", macDeviceID: $0)
        }
        controller.send(.target(.init(macID: "m", name: "Mac", isOnline: true)))
        return controller
    }

    private func same(_ a: (any MacLink)?, _ b: RaceLink?) -> Bool {
        guard let a, let b else { return false }
        return ObjectIdentifier(a) == ObjectIdentifier(b)
    }

    /// The 2026-12-05 shape: a network change restarts a dial, the first dial's link lands first
    /// (142 ms, direct) and the second later (354 ms, TURN). Before, the phone closed the first
    /// on arrival and waited for the second; now the first is the link and the second closes.
    @Test func theFirstDialToLandIsTheLinkAndTheOtherCloses() async throws {
        let dialer = GatedDialer(paths: [1: .direct, 2: .turn])
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.dials == 1 }
        controller.send(.networkChanged)
        try await pollUntil { dialer.dials == 2 }
        #expect(controller.dialStarts == 2)
        dialer.release(1)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(1)), "the first dial's link is the link")
        if case .connected(_, let path, _) = controller.phase { #expect(path == .direct) }
        dialer.release(2)
        try await pollUntil { dialer.link(2)?.isClosed == true }
        #expect(same(controller.link, dialer.link(1)), "the later link did not replace it")
        #expect(dialer.link(1)?.isClosed == false)
        #expect(controller.phase.isConnected)
    }

    @Test func theNewDialCanLandFirst() async throws {
        let dialer = GatedDialer()
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.dials == 1 }
        controller.send(.macSignaled)
        try await pollUntil { dialer.dials == 2 }
        dialer.release(2)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(2)))
        dialer.release(1)
        try await pollUntil { dialer.link(1)?.isClosed == true }
        #expect(same(controller.link, dialer.link(2)))
        #expect(dialer.link(2)?.isClosed == false)
    }

    /// A deliberate redial (relay-only on) does not let the old dial's link in.
    @Test func aDeliberateRedialClosesTheOldDialsLink() async throws {
        let dialer = GatedDialer()
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.dials == 1 }
        controller.send(.relayOnly(true))
        try await pollUntil { dialer.dials == 2 }
        dialer.release(1)
        try await pollUntil { dialer.link(1)?.isClosed == true }
        #expect(!controller.phase.isConnected)
        dialer.release(2)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(2)))
    }

    /// An app switch keeps the link: no redial, no close, one quick probe.
    @Test func aShortResumeKeepsTheLinkAndOnlyProbesIt() async throws {
        let dialer = GatedDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.link(1)?.probeCount == 1 }
        let generation = controller.dialGeneration
        var phases: [LinkMachine.Phase] = []
        controller.onSignal = { if case .phase(let phase) = $0 { phases.append(phase) } }
        controller.send(.background)
        controller.send(.resumed(after: .seconds(4)))
        #expect(controller.phase.isConnected, "no reconnect shown for an app switch")
        try await pollUntil { dialer.link(1)?.probeCount == 2 }
        #expect(controller.lastProbeTimeout == LinkController.presenceProbeTimeout)
        #expect(dialer.dials == 1, "no redial")
        #expect(dialer.link(1)?.isClosed == false)
        #expect(controller.dialGeneration == generation)
        let leftConnected = phases.contains { !$0.isConnected }
        #expect(!leftConnected, "the phase never left connected: \(phases)")
    }

    /// Back after a minute: the dial starts at once with the old link kept beside it; whichever
    /// answers first is the link and the other closes.
    @Test func aLongResumeDialsWithTheOldLinkBeside() async throws {
        let dialer = GatedDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.link(1)?.probeCount == 1 }
        dialer.link(1)?.dropSilently()
        controller.send(.background)
        controller.send(.resumed(after: .seconds(90)))
        try await pollUntil { dialer.dials == 2 }
        #expect(controller.standbyLink != nil, "the old link stays beside the redial")
        #expect(dialer.link(1)?.isClosed == false)
        dialer.release(2)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(2)))
        try await pollUntil { dialer.link(1)?.isClosed == true }
        #expect(controller.standbyLink == nil)
    }

    /// Back after a minute with the old link still up (iOS kept the app running): the old link
    /// answers before the redial lands and is the link again, the coordinator is told
    /// (`kept`, its list goes live again), and the redial's link closes when it lands.
    @Test func aLongResumeWhoseOldLinkAnswersKeepsItAndSaysSo() async throws {
        let dialer = GatedDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let controller = controller(dialer, clock: clock)
        defer { controller.send(.target(nil)); clock.stop() }
        try await pollUntil { dialer.link(1)?.probeCount == 1 }
        var signals: [LinkController.LinkSignal] = []
        var handedOver = 0
        controller.onSignal = { signals.append($0) }
        controller.onLink = { _ in handedOver += 1 }
        controller.send(.background)
        controller.send(.resumed(after: .seconds(90)))
        try await pollUntil { dialer.dials == 2 }
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(1)), "the old link is the link again")
        #expect(controller.standbyLink == nil)
        #expect(signals.contains(.kept))
        #expect(handedOver == 0, "nothing new was handed over: its channels are as they were")
        dialer.release(2)
        try await pollUntil { dialer.link(2)?.isClosed == true }
        #expect(dialer.link(1)?.isClosed == false)
        #expect(same(controller.link, dialer.link(1)))
    }
}
