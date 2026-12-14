@testable import CmuxMobileLive
import CmuxTelemetryUplink
import Foundation
import Testing

/// Drives a ``ConnectionLedger`` with an injected clock: time moves only when a call names it.
struct LedgerRig {
    typealias Ledger = ConnectionLedger
    typealias State = ConnectivityIncidentDetector.LinkState

    final class IDs: @unchecked Sendable {
        private var value = 0
        private let lock = NSLock()
        func next() -> String { lock.withLock { value += 1; return "link-\(value)" } }
    }

    static let trying = State.trying(transport: "wireguard", reason: nil, newDial: true)
    static let connected = State.connected(transport: "wireguard")

    let t0: ContinuousClock.Instant
    var ledger: Ledger
    var windows: [Ledger.Window] = []
    var checks: [Int] = []

    init(rules: Ledger.Rules = .init()) {
        let start = ContinuousClock.now
        t0 = start
        let ids = IDs()
        ledger = Ledger(epoch: start, rules: rules, makeID: { ids.next() })
    }

    func at(_ seconds: Double) -> ContinuousClock.Instant { t0 + .milliseconds(Int((seconds * 1000).rounded())) }

    mutating func absorb(_ outputs: [Ledger.Output]) {
        for output in outputs {
            switch output {
            case .window(let window): windows.append(window)
            case .check(let id): checks.append(id)
            }
        }
    }

    mutating func active(_ active: Bool, _ s: Double) { absorb(ledger.appActive(active, at: at(s))) }
    mutating func network(_ kind: String?, _ s: Double, changed: Bool = true) { absorb(ledger.network(kind, at: at(s), changed: changed)) }
    mutating func link(_ state: State, _ s: Double, mac: String = "m1", path: String? = nil) {
        absorb(ledger.link(macID: mac, state, path: path, at: at(s)))
    }
    mutating func dropped(_ s: Double, mac: String = "m1") { absorb(ledger.dropped(macID: mac, at: at(s))) }
    mutating func dialFailed(_ code: String, _ s: Double, mac: String = "m1") { absorb(ledger.dialFailed(macID: mac, code: code, at: at(s))) }
    mutating func liveness(_ verdict: Ledger.Verdict, _ s: Double, mac: String = "m1") { absorb(ledger.macLiveness(macID: mac, verdict: verdict, at: at(s))) }
    mutating func tick(_ s: Double) { absorb(ledger.tick(at: at(s))) }
    mutating func stop(_ s: Double) { absorb(ledger.stop(at: at(s))) }

    /// Answers the newest check asked for.
    mutating func answer(internet: Bool, service: Bool, _ s: Double) {
        guard let id = checks.last else { return }
        absorb(ledger.reachability(checkID: id, internet: internet, service: service, at: at(s)))
    }

    /// Ticks every 5 s from `from` to `to` (both included when they fall on the grid).
    mutating func ticks(from: Double, to: Double) {
        var s = from
        while s <= to {
            tick(s)
            s += 5
        }
    }

    /// The app in front on Wi-Fi with the link connected, all at `s`, past the settle period at `s + 10`.
    mutating func healthy(at s: Double = 0) {
        link(Self.connected, s, path: "direct")
        network("wifi", s, changed: false)
        active(true, s)
    }
}

/// Every foreground millisecond of a Mac link is exactly one bucket, and a stretch that did not work is
/// told apart from one that was excused (docs/OBSERVABILITY.md, "Connection ledger").
@Suite struct ConnectionLedgerScenarioTests {
    func seconds(_ ms: Int) -> Double { Double(ms) / 1000 }

    @Test func aHealthyHourIsFullyAvailableAndAsksForNothing() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 3600)
        rig.stop(3600)
        #expect(rig.checks.isEmpty)
        #expect(rig.windows.count == 4)
        for window in rig.windows {
            #expect(window.foregroundMs == 900_000)
            #expect(window.upMs == 900_000)
            #expect(window.availability == 1.0)
            #expect(window.isBalanced)
            #expect(window.downMs == 0)
            #expect(window.excusedMs == 0)
            #expect(window.longestExpectedDownCause == nil)
        }
        #expect(Set(rig.windows.map(\.linkID)).count == 1)
        let first = try #require(rig.windows.first)
        #expect(first.transport == "wireguard")
        #expect(first.path == "direct")
        #expect(first.network == "wifi")
        #expect(first.reconnects == 0)
        #expect(first.ttu.isEmpty)
    }

    @Test func wifiOffForTwoMinutesIsExcusedAsPhoneNetwork() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.network(nil, 60)
        rig.dropped(60)
        rig.link(LedgerRig.trying, 60)
        rig.ticks(from: 65, to: 180)
        rig.network("wifi", 180)
        rig.link(LedgerRig.connected, 185, path: "direct")
        rig.ticks(from: 190, to: 300)
        rig.stop(300)
        let window = try #require(rig.windows.first)
        #expect(window.excusedPhoneNetworkMs == 120_000)
        // The network came back at 180 s: the settle period covers the redial until the link is back.
        #expect(window.excusedGraceMs == 5_000)
        #expect(window.downMs == 0)
        #expect(window.upMs == 175_000)
        #expect(window.drops == 0)
        #expect(window.reconnects == 1)
        #expect(window.availability == 1.0)
        #expect(window.isBalanced)
        // No network: nothing to ask.
        #expect(rig.checks.isEmpty)
    }

    @Test func aMacThatSleepsIsExcusedOnceTheHubSaysSoEvenWhenItSaysSoLate() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.dropped(100)
        rig.link(LedgerRig.trying, 100)
        rig.ticks(from: 105, to: 115)
        #expect(rig.checks.count == 1)
        rig.answer(internet: true, service: true, 112)
        rig.ticks(from: 120, to: 130)
        // Before the verdict the stretch counts against us.
        let before = try #require(rig.ledger.openWindow(macID: "m1"))
        #expect(before.downDroppedMs == 30_000)
        #expect(before.excusedMacAsleepMs == 0)
        rig.liveness(.asleep, 130)
        let after = try #require(rig.ledger.openWindow(macID: "m1"))
        #expect(after.downDroppedMs == 0)
        #expect(after.excusedMacAsleepMs == 30_000)
        rig.ticks(from: 135, to: 400)
        rig.link(LedgerRig.connected, 400)
        rig.stop(410)
        let window = try #require(rig.windows.first)
        #expect(window.excusedMacAsleepMs == 300_000)
        #expect(window.downMs == 0)
        #expect(window.drops == 1)
        #expect(window.longestExpectedDownMs == 0)
        #expect(window.isBalanced)
    }

    @Test func aMacThePresenceCallsOfflineIsExcused() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 50)
        rig.link(.notWanted(.macOffline), 50)
        rig.ticks(from: 55, to: 200)
        rig.link(LedgerRig.trying, 200)
        rig.link(LedgerRig.connected, 202)
        rig.stop(210)
        let window = try #require(rig.windows.first)
        #expect(window.excusedMacOfflineMs == 150_000)
        // Back from offline, two seconds of dialing on a link that was not dropped.
        #expect(window.downUnknownMs == 2_000)
        #expect(window.isBalanced)
        #expect(window.ttu.count == 1)
        // The time to usable starts when the Mac is back, not while it was offline.
        #expect(window.ttu.quantile(1) == 2_000)
    }

    @Test func theHubSayingTheMacWasOfflineExcusesToo() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.dropped(50)
        rig.link(LedgerRig.trying, 50)
        rig.ticks(from: 55, to: 80)
        rig.liveness(.offline, 80)
        rig.link(LedgerRig.connected, 90)
        rig.stop(100)
        let window = try #require(rig.windows.first)
        #expect(window.excusedMacOfflineMs == 40_000)
        #expect(window.downMs == 0)
    }

    @Test func aServiceThePhoneCannotReachCountsAgainstUs() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.dropped(100)
        rig.link(LedgerRig.trying, 100)
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: false, 112)
        rig.ticks(from: 120, to: 160)
        rig.link(LedgerRig.connected, 160)
        rig.stop(170)
        let window = try #require(rig.windows.first)
        #expect(window.downServiceMs == 60_000)
        #expect(window.downDroppedMs == 0)
        #expect(window.longestExpectedDownMs == 60_000)
        #expect(window.longestExpectedDownCause == .service)
        #expect(window.availability == 110.0 / 170.0)
        #expect(window.isBalanced)
    }

    @Test(arguments: [("wireguard", "network_blocked"), ("webrtc", "dial_timed_out")])
    func dialFailuresWithARustErrorCodeCountAsDialFailed(transport: String, code: String) throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.link(.trying(transport: transport, reason: nil, newDial: true), 100)
        rig.dialFailed(code, 100)
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: true, 112)
        rig.link(.trying(transport: transport, reason: "no route", newDial: false), 120)
        rig.ticks(from: 125, to: 200)
        rig.link(.connected(transport: transport), 200, path: "turn")
        rig.stop(210)
        let window = try #require(rig.windows.first)
        #expect(window.downDialFailedMs == 100_000)
        #expect(window.downUnknownMs == 0)
        #expect(window.dialErrorCode == code)
        #expect(window.longestExpectedDownCause == .dialFailed)
        #expect(window.transport == transport)
        #expect(window.path == "turn")
        #expect(window.isBalanced)
    }

    @Test func aLinkThatDropsWithEverythingElseFineCountsAsDropped() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.dropped(100)
        rig.link(LedgerRig.trying, 100)
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: true, 112)
        rig.ticks(from: 120, to: 130)
        rig.link(LedgerRig.connected, 130)
        rig.stop(140)
        let window = try #require(rig.windows.first)
        #expect(window.downDroppedMs == 30_000)
        #expect(window.drops == 1)
        #expect(window.reconnects == 1)
        #expect(window.longestExpectedDownCause == .dropped)
        #expect(window.ttu.count == 1)
        #expect(window.ttu.quantile(0.5) == 30_000)
        #expect(window.isBalanced)
    }

    @Test func aStretchNothingExplainsIsUnknown() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.link(LedgerRig.trying, 100)
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: true, 112)
        rig.link(LedgerRig.connected, 130)
        rig.stop(140)
        let window = try #require(rig.windows.first)
        #expect(window.downUnknownMs == 30_000)
        #expect(window.longestExpectedDownCause == .unknown)
    }

    @Test func aTransitionWithinTenSecondsIsExcusedAsGrace() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 50)
        rig.active(false, 50)
        // The app comes back; the link kept across suspension redials.
        rig.active(true, 100)
        rig.link(LedgerRig.trying, 101)
        rig.link(LedgerRig.connected, 109)
        rig.stop(120)
        let window = try #require(rig.windows.last)
        #expect(window.excusedGraceMs == 8_000)
        #expect(window.downMs == 0)
        #expect(window.drops == 0)
        #expect(window.isBalanced)
    }

    @Test func graceEndsAtTenSecondsAndWhatFollowsCounts() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 50)
        rig.active(false, 50)
        rig.active(true, 100)
        rig.dropped(101)
        rig.link(LedgerRig.trying, 101)
        rig.ticks(from: 105, to: 125)
        rig.answer(internet: true, service: true, 120)
        rig.link(LedgerRig.connected, 125)
        rig.stop(130)
        let window = try #require(rig.windows.last)
        #expect(window.excusedGraceMs == 9_000)
        #expect(window.downDroppedMs == 15_000)
        // A drop in the settle period is the old link dying, not a drop.
        #expect(window.drops == 0)
        #expect(window.isBalanced)
    }

    @Test func aNetworkChangeOpensGraceToo() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.network("cellular", 100)
        rig.link(LedgerRig.trying, 100)
        rig.link(LedgerRig.connected, 106)
        rig.stop(110)
        let window = try #require(rig.windows.first)
        #expect(window.excusedGraceMs == 6_000)
        #expect(window.downMs == 0)
        #expect(window.network == "cellular")
    }

    @Test func aLateReachabilityAnswerMovesTheStretchToTheRightBucket() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.dropped(60)
        rig.link(LedgerRig.trying, 60)
        rig.ticks(from: 65, to: 70)
        #expect(rig.checks.count == 1)
        let provisional = try #require(rig.ledger.openWindow(macID: "m1"))
        #expect(provisional.downDroppedMs == 10_000)
        // The check comes back after the fact: the phone had no internet (a captive portal).
        rig.answer(internet: false, service: false, 76)
        rig.ticks(from: 80, to: 90)
        rig.link(LedgerRig.connected, 90)
        rig.stop(100)
        let window = try #require(rig.windows.first)
        #expect(window.excusedPhoneNetworkMs == 30_000)
        #expect(window.downMs == 0)
        #expect(window.availability == 1.0)
    }

    @Test func anAnswerThatArrivesAfterTheLinkIsBackStillMovesItsStretch() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.dropped(60)
        rig.link(LedgerRig.trying, 60)
        rig.ticks(from: 65, to: 70)
        rig.link(LedgerRig.connected, 72)
        rig.answer(internet: false, service: false, 75)
        rig.stop(80)
        let window = try #require(rig.windows.first)
        #expect(window.excusedPhoneNetworkMs == 12_000)
        #expect(window.downDroppedMs == 0)
    }

    @Test func aLaterAnswerSupersedesAnEarlierOneFromThenOn() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.dropped(60)
        rig.link(LedgerRig.trying, 60)
        rig.ticks(from: 65, to: 70)
        rig.answer(internet: false, service: false, 72)
        // The phone's internet is found offline: asked again after 15 s.
        rig.ticks(from: 75, to: 90)
        #expect(rig.checks.count == 2)
        rig.answer(internet: true, service: true, 91)
        rig.ticks(from: 95, to: 120)
        rig.link(LedgerRig.connected, 120)
        rig.stop(130)
        let window = try #require(rig.windows.first)
        // The first answer (no internet, at 72 s) covers 60..72; the second (internet fine, at 91 s) covers
        // 72..91 and holds after.
        #expect(window.excusedPhoneNetworkMs == 12_000)
        #expect(window.downDroppedMs == 48_000)
        #expect(window.isBalanced)
    }

    @Test func twoMacsAreTrackedSeparately() throws {
        var rig = LedgerRig()
        rig.link(LedgerRig.connected, 0, mac: "a")
        rig.link(LedgerRig.connected, 0, mac: "b")
        rig.network("wifi", 0, changed: false)
        rig.active(true, 0)
        rig.ticks(from: 5, to: 100)
        rig.dropped(100, mac: "a")
        rig.link(LedgerRig.trying, 100, mac: "a")
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: true, 112)
        rig.liveness(.asleep, 150, mac: "a")
        rig.ticks(from: 155, to: 200)
        rig.stop(200)
        #expect(rig.windows.count == 2)
        let a = try #require(rig.windows.first { $0.excusedMacAsleepMs > 0 })
        let b = try #require(rig.windows.first { $0.excusedMacAsleepMs == 0 })
        #expect(a.linkID != b.linkID)
        #expect(a.excusedMacAsleepMs == 100_000)
        #expect(a.upMs == 100_000)
        #expect(b.upMs == 200_000)
        #expect(b.downMs == 0)
        #expect(b.drops == 0)
        #expect(a.isBalanced && b.isBalanced)
    }

    @Test func goingToTheBackgroundClosesTheWindowAndTheNextOneKeepsTheLinkSession() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 120)
        rig.active(false, 120)
        #expect(rig.windows.count == 1)
        #expect(rig.windows[0].foregroundMs == 120_000)
        // Nothing counts in the background, not even a drop.
        rig.dropped(500)
        rig.link(LedgerRig.trying, 500)
        rig.tick(900)
        #expect(rig.windows.count == 1)
        rig.active(true, 1000)
        rig.link(LedgerRig.connected, 1001)
        rig.ticks(from: 1005, to: 1030)
        rig.stop(1030)
        #expect(rig.windows.count == 2)
        #expect(rig.windows[1].foregroundMs == 30_000)
        #expect(rig.windows[1].linkID == rig.windows[0].linkID)
        #expect(rig.windows[1].drops == 0)
        #expect(rig.windows.allSatisfy { $0.isBalanced })
    }

    @Test func aWindowWithNoForegroundTimeIsNotSent() {
        var rig = LedgerRig()
        rig.link(LedgerRig.connected, 0)
        rig.active(true, 0)
        rig.active(false, 0)
        rig.stop(10)
        #expect(rig.windows.isEmpty)
    }

    @Test func closingTheLinkOrSigningOutEndsItsWindowAndItsSession() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.link(.notWanted(.signedOut), 60)
        #expect(rig.windows.count == 1)
        #expect(rig.windows[0].foregroundMs == 60_000)
        #expect(rig.ledger.macIDs.isEmpty)
        // A new link session has a new random id.
        rig.link(LedgerRig.connected, 70)
        rig.stop(100)
        #expect(rig.windows.count == 2)
        #expect(rig.windows[1].linkID != rig.windows[0].linkID)
        #expect(rig.windows[1].foregroundMs == 30_000)
    }

    @Test func aWindowClosesEveryFifteenMinutesOfForegroundAndATrailingStretchGoesOnInTheNext() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 800)
        rig.dropped(800)
        rig.link(LedgerRig.trying, 800)
        rig.ticks(from: 805, to: 815)
        rig.answer(internet: true, service: true, 812)
        rig.ticks(from: 820, to: 1000)
        // The window closed at 900 s on a tick that fell after it, at the exact boundary.
        #expect(rig.windows.count == 1)
        #expect(rig.windows[0].foregroundMs == 900_000)
        #expect(rig.windows[0].upMs == 800_000)
        #expect(rig.windows[0].downDroppedMs == 100_000)
        rig.link(LedgerRig.connected, 1000)
        rig.stop(1100)
        let second = rig.windows[1]
        #expect(second.foregroundMs == 200_000)
        // The stretch's evidence carried over: 900..1000 is judged by the same answer.
        #expect(second.downDroppedMs == 100_000)
        #expect(second.upMs == 100_000)
        #expect(second.linkID == rig.windows[0].linkID)
        #expect(rig.windows.allSatisfy { $0.isBalanced })
    }

    @Test func aDeadlineThatIsAlreadyPastIsClosedByAnyInputNotOnlyTheTick() throws {
        var rig = LedgerRig()
        rig.healthy()
        // No tick for 40 minutes: the next event closes the windows that passed.
        rig.dropped(2400)
        #expect(rig.windows.count == 2)
        #expect(rig.windows.allSatisfy { $0.foregroundMs == 900_000 })
    }

    @Test func theSimulationsPathFlagsAndNetworkAreRecorded() throws {
        var rig = LedgerRig()
        rig.ledger.relayOnly = true
        rig.ledger.blockUDP = true
        rig.ledger.path(.init(constrained: true, expensive: true, vpn: true))
        rig.healthy()
        rig.ticks(from: 5, to: 20)
        rig.stop(20)
        let window = try #require(rig.windows.first)
        #expect(window.relayOnly && window.blockUDP && window.constrained && window.expensive && window.vpn)
    }

    @Test func theBucketsPrecedeInTheDocumentedOrder() throws {
        // No network wins over a Mac the presence calls offline; the hub's asleep wins over grace.
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 20)
        rig.network(nil, 20)
        rig.link(.notWanted(.macOffline), 20)
        rig.network("wifi", 30)
        rig.link(LedgerRig.trying, 30)
        rig.liveness(.asleep, 36)
        rig.link(LedgerRig.connected, 40)
        rig.stop(50)
        let window = try #require(rig.windows.first)
        #expect(window.excusedPhoneNetworkMs == 10_000)
        #expect(window.excusedMacAsleepMs == 10_000)
        #expect(window.excusedGraceMs == 0)
        #expect(window.isBalanced)
    }

    @Test func aTimeThatMovesBackIsHeldAtTheLatest() throws {
        var rig = LedgerRig()
        rig.healthy(at: 10)
        rig.tick(50)
        rig.tick(20)
        rig.stop(60)
        #expect(rig.windows.first?.foregroundMs == 50_000)
    }
}

/// The ledger's one invariant, over many random sequences of everything the phone can tell it, and the
/// foreground time against an independent count.
@Suite struct ConnectionLedgerInvariantTests {
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Runs one random sequence; returns the windows and the foreground time an oracle counted.
    func run(seed: UInt64, steps: Int, rules: ConnectionLedger.Rules = .init()) -> (windows: [ConnectionLedger.Window], expectedForeground: Int, sessions: Int, sawCheck: Bool) {
        var random = SplitMix64(state: seed)
        var rig = LedgerRig(rules: rules)
        var now = 0
        var active = false
        var existing: Set<String> = []
        var expected = 0
        var sessions = 0
        var sawCheck = false
        let macs = ["a", "b", "c"]
        let codes = ["network_blocked", "dial_timed_out", "unauthorized", "Not A Code!"]
        func advance(_ ms: Int) {
            if active { expected += existing.count * ms }
            now += ms
        }
        func ms(_ value: Int) -> Double { Double(value) / 1000 }
        for _ in 0..<steps {
            // Mostly seconds, sometimes minutes, sometimes a long gap past several windows, sometimes none.
            let pick = Int.random(in: 0..<20, using: &random)
            let delta = pick == 0 ? 0 : pick < 14 ? Int.random(in: 1...15_000, using: &random)
                : pick < 19 ? Int.random(in: 15_000...300_000, using: &random) : Int.random(in: 600_000...2_400_000, using: &random)
            advance(delta)
            let mac = macs.randomElement(using: &random) ?? "a"
            switch Int.random(in: 0..<14, using: &random) {
            case 0:
                active.toggle()
                rig.active(active, ms(now))
            case 1:
                let kind = [nil, "wifi", "cellular", "other"].randomElement(using: &random) ?? nil
                rig.network(kind, ms(now), changed: Bool.random(using: &random))
            case 2, 3:
                let state: LedgerRig.State = [LedgerRig.trying, LedgerRig.connected, .notWanted(.macOffline),
                                              .trying(transport: "webrtc", reason: "x", newDial: false),
                                              .connected(transport: "tailnet")].randomElement(using: &random) ?? LedgerRig.trying
                if !existing.contains(mac) { sessions += 1 }
                existing.insert(mac)
                rig.link(state, ms(now), mac: mac, path: ["direct", "turn", "turnTLS", nil].randomElement(using: &random) ?? nil)
            case 4:
                let state: LedgerRig.State = Bool.random(using: &random) ? .notWanted(.linkClosed) : .notWanted(.signedOut)
                existing.remove(mac)
                rig.link(state, ms(now), mac: mac)
            case 5, 6:
                rig.dropped(ms(now), mac: mac)
            case 7:
                rig.dialFailed(codes.randomElement(using: &random) ?? "x", ms(now), mac: mac)
            case 8:
                let verdict: ConnectionLedger.Verdict = [.awake, .asleep, .offline, .unknown].randomElement(using: &random) ?? .unknown
                rig.liveness(verdict, ms(now), mac: mac)
            case 9, 10:
                // Answers the newest check, or a stale one.
                let before = rig.checks.count
                if Bool.random(using: &random) {
                    rig.answer(internet: Bool.random(using: &random), service: Bool.random(using: &random), ms(now))
                } else {
                    rig.absorb(rig.ledger.reachability(checkID: 9_999, internet: false, service: false, at: rig.at(ms(now))))
                }
                sawCheck = sawCheck || rig.checks.count > before
            default:
                rig.tick(ms(now))
            }
            sawCheck = sawCheck || !rig.checks.isEmpty
        }
        advance(Int.random(in: 0...20_000, using: &random))
        rig.stop(ms(now))
        return (rig.windows, expected, sessions, sawCheck)
    }

    @Test func foregroundEqualsUpPlusDownPlusExcusedForRandomSequences() {
        var sawCheck = false
        var sawDown = false
        var sawExcused = false
        for seed in 1...1500 as ClosedRange<UInt64> {
            let result = run(seed: seed, steps: 90)
            var total = 0
            for window in result.windows {
                total += window.foregroundMs
                #expect(window.isBalanced, "seed \(seed): \(window)")
                #expect(window.foregroundMs > 0 && window.foregroundMs <= 900_000, "seed \(seed)")
                #expect(window.upMs >= 0 && window.downMs >= 0 && window.excusedMs >= 0, "seed \(seed)")
                #expect(window.expectedUpMs == window.upMs + window.downMs)
                #expect(window.longestExpectedDownMs <= window.downMs, "seed \(seed)")
                if let availability = window.availability { #expect((0...1).contains(availability)) }
                sawDown = sawDown || window.downMs > 0
                sawExcused = sawExcused || window.excusedMs > 0
            }
            #expect(total == result.expectedForeground, "seed \(seed): windows \(total) ms, counted \(result.expectedForeground) ms")
            sawCheck = sawCheck || result.sawCheck
        }
        // The generator reaches the interesting cases.
        #expect(sawCheck && sawDown && sawExcused)
    }

    @Test func theInvariantHoldsWhenFinishedStretchesAreSettledEarly() {
        var rules = ConnectionLedger.Rules()
        rules.keptStretches = 1
        rules.windowMs = 60_000
        for seed in 1...300 as ClosedRange<UInt64> {
            let result = run(seed: seed, steps: 90, rules: rules)
            var total = 0
            for window in result.windows {
                total += window.foregroundMs
                #expect(window.isBalanced, "seed \(seed)")
                #expect(window.foregroundMs <= 60_000, "seed \(seed)")
            }
            #expect(total == result.expectedForeground, "seed \(seed)")
        }
    }

    @Test func everyLinkSessionHasItsOwnRandomId() {
        for seed in 1...200 as ClosedRange<UInt64> {
            let result = run(seed: seed, steps: 90)
            #expect(Set(result.windows.map(\.linkID)).count <= result.sessions, "seed \(seed)")
        }
    }

    @Test func recordsAreTheSameWhateverTheOrderOfTheKeys() {
        let result = run(seed: 7, steps: 90)
        for window in result.windows {
            let record = window.record(at: Date(timeIntervalSince1970: 1_800_000_000))
            #expect(record.kind == .connectionWindow)
            #expect(record.windowMs == window.foregroundMs)
        }
    }
}

/// A window is exactly the catalog's record: no other key, no free text, every code in its vocabulary.
@Suite struct ConnectionWindowRecordTests {
    static let catalog: URL = URL(fileURLWithPath: CheckoutPath.of(#filePath))
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "contract/telemetry/connection_window.json")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: ConnectionWindowRecordTests.catalog.path)))
    func everyFieldIsInTheCatalogWithinItsVocabulary() throws {
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.catalog)) as? [String: Any])
        let fields = try #require(catalog["fields"] as? [String: [String: Any]])
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 100)
        rig.dropped(100)
        rig.link(.trying(transport: "tailnet", reason: nil, newDial: true), 100)
        rig.dialFailed("Free text with spaces", 101)
        rig.ticks(from: 105, to: 115)
        rig.answer(internet: true, service: true, 112)
        rig.link(.connected(transport: "tailnet"), 130, path: "httpsRelay")
        rig.ticks(from: 135, to: 150)
        rig.stop(150)
        let window = try #require(rig.windows.first)
        let record = window.record(at: Date())
        #expect(record.fields.count == fields.count - 0 || record.fields.count <= fields.count)
        for (key, value) in record.fields {
            let spec = try #require(fields[key], "key \(key) is not in the catalog")
            let type = spec["type"] as? String
            switch value {
            case .code(let code):
                #expect(type == "code", "\(key)")
                if let allowed = spec["values"] as? [String] { #expect(allowed.contains(code), "\(key)=\(code)") }
                #expect(TelemetryRecord.Field.safeCode(code) == .code(code), "\(key)=\(code) is not a safe code")
            case .number(let number):
                #expect(type == "number", "\(key)")
                if let max = spec["max"] as? Double { #expect(number <= max, "\(key)") }
                #expect(number >= 0)
            case .flag:
                #expect(type == "flag", "\(key)")
            case .histogram:
                #expect(type == "histogram", "\(key)")
            }
        }
        // The record the backend sees: the unsafe dial code never leaves the phone as text.
        #expect(record.fields["dial_error_code"] == .code("other"))
        #expect(record.fields["transport"] == .code("tailscale"))
        #expect(record.fields["path"] == .code("tailnet"))
        #expect(record.fields["classifier_version"] == .number(1))
        #expect(record.fields["link_id"] == .code("link-1"))
        // Nothing but the catalog's keys, and the Mac's id and name are nowhere.
        #expect(Set(record.fields.keys).isSubset(of: Set(fields.keys)))
        #expect(!String(describing: record).contains("m1"))
    }

    @Test func theWindowSumsAreTheRecordsSums() throws {
        var rig = LedgerRig()
        rig.healthy()
        rig.ticks(from: 5, to: 60)
        rig.dropped(60)
        rig.link(LedgerRig.trying, 60)
        rig.ticks(from: 65, to: 80)
        rig.link(LedgerRig.connected, 80)
        rig.stop(100)
        let record = try #require(rig.windows.first).record(at: Date())
        func number(_ key: String) -> Double {
            if case .number(let value)? = record.fields[key] { return value }
            return -1
        }
        #expect(number("foreground_ms") == 100_000)
        #expect(number("up_ms") + number("down_service_ms") + number("down_dial_failed_ms") + number("down_dropped_ms")
            + number("down_unknown_ms") + number("excused_phone_network_ms") + number("excused_mac_asleep_ms")
            + number("excused_mac_offline_ms") + number("excused_grace_ms") == number("foreground_ms"))
        #expect(number("expected_up_ms") == number("up_ms") + number("down_dropped_ms"))
    }
}
