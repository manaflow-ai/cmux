import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

// ios-one-dial (2026-12-11). One iPhone on cellular, 44 minutes in the foreground: the Mac logged
// 11 links that closed within a second of `link up`. 9 were redials the phone had already dropped:
// a probe went unanswered on a slow relayed link, the link was kept beside a redial, the kept link
// answered 0.1 to 0.6 s later, and the redial ran on (the Rust dial did not hear the cancel), so the
// Mac brought its link up 0.7 to 17.8 s later and the phone closed it on arrival. Twice more
// (00:17:55Z, 00:23:16Z) the redial landed 0.8 and 1.0 s after the probe failed, before the kept
// link's first standby probe had its second, and replaced a link the Mac was still serving: every
// channel reopened and every list was read again.
//
// Now (1) a dropped dial is cancelled where it runs (the dialer hears it; in the app the Rust dial
// ends and tells the Mac: `cmux-mobile-link-ffi/tests/dial_cancel.rs`), and (2) a redial that lands
// while the kept link's first standby probe is still out waits for it: the kept link wins if it
// answers, and the redial's link, which opened no channel, closes.

private let studio = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

/// A connected machine as the app runs it, whose probe just went unanswered: the link is kept
/// (generation 1) beside a redial (generation 2).
private func machineBesideARedial() -> LinkMachine {
    var machine = LinkMachine(transport: .wireGuard)
    machine.holdsLandedDial = true
    _ = machine.handle(.target(studio))
    _ = machine.handle(.dialSucceeded(generation: 1, path: .turn))
    _ = machine.handle(.probeFailed(generation: 1, reason: "timed out"))
    return machine
}

@Suite struct LinkKeptLinkWinsTests {
    @Test func anUnansweredProbeKeepsTheLinkUnsettledBesideTheRedial() {
        let machine = machineBesideARedial()
        #expect(machine.standby == 1)
        #expect(machine.standbyUnsettled)
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1))
        #expect(machine.generation == 2)
    }

    /// The redial lands first: it is not the link yet, and the kept link that then answers is.
    @Test func aRedialThatLandsFirstWaitsAndTheKeptLinkThatAnswersWins() {
        var machine = machineBesideARedial()
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turnTLS)) == [])
        #expect(machine.phase == .connecting(.wireGuard, attempt: 1), "not connected on the redial's link")
        #expect(machine.landed == .turnTLS)
        #expect(machine.standby == 1, "the kept link is not closed")
        #expect(machine.handle(.standbyAlive(generation: 1, path: .turn, rttMillis: 480)) == [.promoteStandby(generation: 3)])
        #expect(machine.phase == .connected(.wireGuard, .turn, rttMillis: 480))
        #expect(machine.landed == nil)
        #expect(machine.standby == nil)
        // The settle timer, late: nothing.
        #expect(machine.handle(.standbySettled(generation: 1)) == [])
    }

    /// The kept link stays silent through its first standby probe: the redial's link is the link.
    @Test func aKeptLinkThatStaysSilentGivesWayToTheRedialThatLanded() {
        var machine = machineBesideARedial()
        _ = machine.handle(.dialSucceeded(generation: 2, path: .turnTLS))
        #expect(machine.handle(.standbySettled(generation: 1)) == [.closeStandby, .handOver(generation: 2)])
        #expect(machine.phase == .connected(.wireGuard, .turnTLS, rttMillis: nil))
        #expect(machine.standby == nil)
        #expect(machine.landed == nil)
    }

    /// A redial that lands after the kept link's first probe had its time is the link at once.
    @Test func aRedialThatLandsAfterTheSettleIsTheLinkAtOnce() {
        var machine = machineBesideARedial()
        #expect(machine.handle(.standbySettled(generation: 1)) == [])
        #expect(machine.standby == 1, "still kept and probed")
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turnTLS)) == [.closeStandby])
        #expect(machine.phase == .connected(.wireGuard, .turnTLS, rttMillis: nil))
    }

    /// The kept link closes while the redial's link waits: the redial's link is the link.
    @Test func aKeptLinkThatClosesHandsTheRedialOver() {
        var machine = machineBesideARedial()
        _ = machine.handle(.dialSucceeded(generation: 2, path: .direct))
        #expect(machine.handle(.standbyLost(generation: 1)) == [.closeStandby, .handOver(generation: 2)])
        #expect(machine.phase == .connected(.wireGuard, .direct, rttMillis: nil))
    }

    /// The redial's link closes while it waits: dial again, the kept link still beside it.
    @Test func aWaitingRedialThatClosesIsDialedAgainBesideTheKeptLink() {
        var machine = machineBesideARedial()
        _ = machine.handle(.dialSucceeded(generation: 2, path: .direct))
        #expect(machine.handle(.linkDropped(generation: 2, reason: "closed")) == [.dial(generation: 3, macID: "m1", transport: .wireGuard)])
        #expect(machine.landed == nil)
        #expect(machine.standby == 1)
        #expect(machine.standbyUnsettled)
        #expect(machine.handle(.standbyAlive(generation: 1, path: .turn, rttMillis: 90)) == [.promoteStandby(generation: 4)])
    }

    /// Nothing restarts the dial while a landed redial waits: its link is already up.
    @Test func aNetworkChangeOrThePresenceOfTheMacStartsNoDialWhileARedialWaits() {
        var machine = machineBesideARedial()
        _ = machine.handle(.dialSucceeded(generation: 2, path: .direct))
        #expect(machine.handle(.networkChanged) == [])
        #expect(machine.handle(.macSignaled) == [])
        _ = machine.handle(.background)
        #expect(machine.handle(.resumed(after: .seconds(3))) == [])
        #expect(machine.generation == 2)
        #expect(machine.landed == .direct)
    }

    /// Two dials race beside the kept link (the network changed after the redial started). The
    /// earlier lands and waits; the later, given up where it runs, ends as a failed dial. That is
    /// no failure: a retry dropped the link that waits and dialed a third.
    @Test func theLoserOfTwoRacingDialsNeverDropsTheRedialThatWaits() {
        var machine = machineBesideARedial()
        _ = machine.handle(.networkChanged)
        let current = machine.generation
        #expect(current == 3, "a second dial races the first")
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .turnTLS)) == [])
        #expect(machine.landed == .turnTLS)
        #expect(machine.handle(.dialFailed(generation: current, reason: "cancelled")) == [])
        #expect(machine.generation == current, "no third dial")
        #expect(machine.landed == .turnTLS)
        #expect(machine.handle(.standbySettled(generation: 1)) == [.closeStandby, .handOver(generation: current)])
        #expect(machine.phase == .connected(.wireGuard, .turnTLS, rttMillis: nil))
    }

    /// A link kept beside a redial after a long background was silent for a long time already:
    /// the redial that lands is the link at once, as before.
    @Test func aRedialAfterALongBackgroundDoesNotWait() {
        var machine = LinkMachine(transport: .wireGuard)
        machine.holdsLandedDial = true
        _ = machine.handle(.target(studio))
        _ = machine.handle(.dialSucceeded(generation: 1, path: .direct))
        _ = machine.handle(.background)
        _ = machine.handle(.resumed(after: .seconds(90)))
        #expect(machine.standby == 1)
        #expect(!machine.standbyUnsettled)
        #expect(machine.handle(.dialSucceeded(generation: 2, path: .direct)) == [.closeStandby])
        #expect(machine.phase.isConnected)
    }
}

/// A link whose probes answer until it is told to go quiet; a quiet probe waits until the link
/// answers again or closes, as a ping on a slow relay does.
private final class QuietLink: MacLink, @unchecked Sendable {
    let transport: TransportKind = .wireGuard
    let states: AsyncStream<LinkState>
    let continuation: AsyncStream<LinkState>.Continuation
    let connectedPath: LinkPathKind?
    private let lock = NSLock()
    private var closed = false
    private var quiet = false
    private var probes = 0
    private var opens = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var isClosed: Bool { lock.withLock { closed } }
    var probeCount: Int { lock.withLock { probes } }
    var channelOpens: Int { lock.withLock { opens } }

    init(path: LinkPathKind) {
        connectedPath = path
        (states, continuation) = AsyncStream.makeStream()
        continuation.yield(.connected(.wireGuard, path, rttMillis: nil))
    }

    func goQuiet() { lock.withLock { quiet = true } }

    /// The quiet link answers: every probe out returns, and later ones answer at once.
    func answer() {
        let out = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            quiet = false
            defer { waiting = [] }
            return waiting
        }
        out.forEach { $0.resume() }
    }

    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        lock.withLock { opens += 1 }
        throw LinkError(code: "unknown_service", message: service)
    }
    func ping() async throws -> UInt32 { 1 }
    func probe(timeout: Duration) async throws -> UInt32? {
        await withCheckedContinuation { (wait: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                probes += 1
                if !quiet || closed { return true }
                waiting.append(wait)
                return false
            }
            if go { wait.resume() }
        }
        if isClosed { throw LinkError(code: "closed", message: "") }
        return 40
    }
    func close() async {
        let out = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = true
            defer { waiting = [] }
            return waiting
        }
        out.forEach { $0.resume() }
        continuation.finish()
    }
}

/// Each dial waits until the test releases it, and says whether its caller cancelled it meanwhile
/// (what `FFIMacLinkDialer` turns into the Rust dial's cancel).
private final class HeardDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    private var opened: Set<Int>
    private var made: [Int: QuietLink] = [:]
    private var cancelledDials: Set<Int> = []
    init(openAtOnce: Set<Int> = []) { opened = openAtOnce }
    var dials: Int { lock.withLock { started } }
    func link(_ number: Int) -> QuietLink? { lock.withLock { made[number] } }
    func heardCancel(_ number: Int) -> Bool { lock.withLock { cancelledDials.contains(number) } }

    func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink {
        let number = lock.withLock { started += 1; return started }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
                let go = lock.withLock { () -> Bool in
                    if opened.contains(number) { return true }
                    gates[number] = gate
                    return false
                }
                if go { gate.resume() }
            }
        } onCancel: {
            // A cancelled dial ends, as the Rust dial does.
            let gate = self.lock.withLock { () -> CheckedContinuation<Void, Never>? in
                self.cancelledDials.insert(number)
                return self.gates.removeValue(forKey: number)
            }
            gate?.resume()
        }
        if heardCancel(number) { throw CancellationError() }
        let link = QuietLink(path: .turn)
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

private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@MainActor
@Suite struct LinkControllerOneDialTests {
    /// A controller connected on dial 1, whose `prepare` (the coordinator's first channels and
    /// setup batch) counts its runs.
    private func connected(_ dialer: HeardDialer, clock: LinkTestClock, prepares: Count) async throws -> LinkController {
        let controller = LinkController(transport: .wireGuard, dialer: dialer, clock: clock, beat: .off) { _ in "token" }
        controller.endpoint = {
            LinkEndpoint(baseURL: URL(string: "https://example.invalid")!, teamID: "t", deviceID: "d", macDeviceID: $0)
        }
        controller.prepare = { _, _ in
            prepares.add()
            return nil
        }
        controller.send(.target(.init(macID: "m", name: "Mac", isOnline: true)))
        try await pollUntil { controller.phase.isConnected && dialer.link(1)?.probeCount == 1 && !controller.isProbing }
        return controller
    }

    private func same(_ a: (any MacLink)?, _ b: QuietLink?) -> Bool {
        guard let a, let b else { return false }
        return ObjectIdentifier(a) == ObjectIdentifier(b)
    }

    /// The link's probe goes unanswered: it is kept beside redial 2, whose dial waits.
    private func probeGoesUnanswered(_ controller: LinkController, _ dialer: HeardDialer) async throws {
        dialer.link(1)?.goQuiet()
        controller.send(.probeFailed(generation: controller.dialGeneration, reason: "timed out"))
        try await pollUntil { dialer.dials == 2 }
        #expect(controller.standbyLink != nil)
    }

    /// The kept link answers before the redial lands (9 of the 11 duplicate links): the redial
    /// is cancelled where it runs, so no link comes up for it.
    @Test func theKeptLinkAnswersAndTheRedialIsCancelledWhereItRuns() async throws {
        let dialer = HeardDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let prepares = Count()
        let controller = try await connected(dialer, clock: clock, prepares: prepares)
        defer { controller.send(.target(nil)); clock.stop() }
        var handedOver = 0
        controller.onLink = { _ in handedOver += 1 }
        try await probeGoesUnanswered(controller, dialer)
        dialer.link(1)?.answer()
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(1)))
        try await pollUntil { dialer.heardCancel(2) }
        #expect(dialer.link(2) == nil, "the cancelled dial made no link")
        #expect(handedOver == 0)
        #expect(prepares.value == 1, "only the first link was prepared")
    }

    /// The redial lands before the kept link answers (00:17:55Z and 00:23:16Z): it waits, opens
    /// nothing, and the kept link that answers is the link with nothing handed over again.
    @Test func aRedialThatLandsFirstWaitsAndTheKeptLinkThatAnswersIsTheLink() async throws {
        let dialer = HeardDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let prepares = Count()
        let controller = try await connected(dialer, clock: clock, prepares: prepares)
        defer { controller.send(.target(nil)); clock.stop() }
        var handedOver = 0
        var signals: [LinkController.LinkSignal] = []
        controller.onLink = { _ in handedOver += 1 }
        controller.onSignal = { signals.append($0) }
        try await probeGoesUnanswered(controller, dialer)
        dialer.release(2)
        try await pollUntil { dialer.link(2) != nil && same(controller.link, dialer.link(2)) }
        #expect(!controller.phase.isConnected, "the redial's link is not the link while the kept one may answer")
        #expect(handedOver == 0, "the coordinator was not given the redial's link")
        #expect(dialer.link(1)?.isClosed == false, "the kept link was not closed")
        dialer.link(1)?.answer()
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(1)), "the kept link is the link again")
        #expect(signals.contains(.kept))
        #expect(handedOver == 0, "nothing was handed over: every channel is as it was")
        try await pollUntil { dialer.link(2)?.isClosed == true }
        #expect(dialer.link(2)?.channelOpens == 0, "the redial's link opened no channel on the Mac")
        #expect(prepares.value == 1, "the redial's link was not prepared: nothing was read again")
        #expect(dialer.link(1)?.isClosed == false)
    }

    /// The kept link stays silent for its first standby probe: the redial that landed is handed
    /// over then, once, and the kept link closes.
    @Test func aKeptLinkThatStaysSilentGivesWayAfterItsFirstProbe() async throws {
        let dialer = HeardDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let prepares = Count()
        let controller = try await connected(dialer, clock: clock, prepares: prepares)
        defer { controller.send(.target(nil)); clock.stop() }
        var handedOver: [ObjectIdentifier?] = []
        controller.onLink = { link in handedOver.append(link.map { ObjectIdentifier($0) }) }
        let kept = clock.now
        try await probeGoesUnanswered(controller, dialer)
        try await pollUntil { clock.isSleeping(until: kept.advanced(by: LinkController.standbySettle)) }
        dialer.release(2)
        try await pollUntil { dialer.link(2) != nil && same(controller.link, dialer.link(2)) }
        #expect(!controller.phase.isConnected)
        #expect(handedOver.isEmpty)
        clock.advance(by: LinkController.standbySettle)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(2)))
        #expect(handedOver == [dialer.link(2).map { ObjectIdentifier($0) }], "handed over once")
        try await pollUntil { dialer.link(1)?.isClosed == true }
        #expect(controller.standbyLink == nil)
        #expect(dialer.link(2)?.isClosed == false)
    }

    /// A redial that lands after the kept link's first probe had its time is the link at once,
    /// prepared in the dial's own step as any dial is.
    @Test func aRedialThatLandsAfterTheSettleIsTheLinkAtOnce() async throws {
        let dialer = HeardDialer(openAtOnce: [1])
        let clock = LinkTestClock()
        let prepares = Count()
        let controller = try await connected(dialer, clock: clock, prepares: prepares)
        defer { controller.send(.target(nil)); clock.stop() }
        let kept = clock.now
        try await probeGoesUnanswered(controller, dialer)
        try await pollUntil { clock.isSleeping(until: kept.advanced(by: LinkController.standbySettle)) }
        clock.advance(by: LinkController.standbySettle)
        try await pollUntil { !clock.isSleeping(until: kept.advanced(by: LinkController.standbySettle)) }
        // The settle's send runs on the main actor after its sleep returns.
        try await pollUntil { !controller.settlePending }
        #expect(controller.standbyLink != nil, "still kept and probed")
        dialer.release(2)
        try await pollUntil { controller.phase.isConnected }
        #expect(same(controller.link, dialer.link(2)))
        #expect(prepares.value == 2)
        try await pollUntil { dialer.link(1)?.isClosed == true }
    }
}
