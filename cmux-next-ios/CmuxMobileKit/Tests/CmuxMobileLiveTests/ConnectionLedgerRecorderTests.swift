@testable import CmuxMobileLive
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import Testing

/// The recorder runs the ledger for everyone, from the incident reporter's events and its one tick, and
/// hands each window to the uplink.
@MainActor
@Suite struct ConnectionLedgerRecorderTests {
    final class Now: @unchecked Sendable {
        private let lock = NSLock()
        private let base = ContinuousClock.now
        private var offset: Duration = .zero
        func get() -> ContinuousClock.Instant { lock.withLock { base + offset } }
        func advance(_ seconds: Int) { lock.withLock { offset += .seconds(seconds) } }
    }

    final class Submitted: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [TelemetryRecord] = []
        func add(_ record: TelemetryRecord) { lock.withLock { items.append(record) } }
        var all: [TelemetryRecord] { lock.withLock { items } }
    }

    final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func ask() { lock.withLock { count += 1 } }
        var asked: Int { lock.withLock { count } }
    }

    func number(_ record: TelemetryRecord, _ key: String) -> Double {
        if case .number(let value)? = record.fields[key] { return value }
        return -1
    }

    func recorder(_ now: Now, _ submitted: Submitted, checks: Checks = Checks(), internet: Bool = true, service: Bool = true) -> ConnectionLedgerRecorder {
        ConnectionLedgerRecorder(now: { now.get() }, wall: { Date(timeIntervalSince1970: 1_800_000_000) },
                                 check: { checks.ask(); return (internet, service) }, submit: { submitted.add($0) })
    }

    func settle(until done: @escaping () -> Bool) async {
        var deadline = AwakeDeadline(.seconds(5))
        while !done(), deadline.hasTimeLeft() {
            try? await Task.sleep(for: .milliseconds(5)) // test: waits for the check task
        }
    }

    @Test func aWindowIsSubmittedToTheUplinkWhenTheAppLeavesTheFront() {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        r.link(macID: "m1", .connected(transport: "wireguard"), path: "direct")
        r.network("wifi", changed: false)
        r.appActive(true)
        for _ in 0..<12 { now.advance(5); r.tick() }
        #expect(submitted.all.isEmpty)
        r.appActive(false)
        #expect(submitted.all.count == 1)
        let record = submitted.all[0]
        #expect(record.kind == .connectionWindow)
        #expect(record.windowMs == 60_000)
        #expect(number(record, "up_ms") == 60_000)
        #expect(number(record, "foreground_ms") == 60_000)
        #expect(record.fields["transport"] == .code("wireguard"))
        #expect(record.fields["network"] == .code("wifi"))
    }

    @Test func aStretchPastTheSettlePeriodAsksTheCheckOnceAndTheAnswerMovesIt() async {
        let now = Now()
        let submitted = Submitted()
        let checks = Checks()
        let r = recorder(now, submitted, checks: checks, internet: false, service: false)
        r.link(macID: "m1", .connected(transport: "webrtc"))
        r.network("wifi", changed: false)
        r.appActive(true)
        for _ in 0..<4 { now.advance(5); r.tick() }
        r.dropped(macID: "m1")
        r.link(macID: "m1", .trying(transport: "webrtc", reason: nil, newDial: true))
        for _ in 0..<4 {
            now.advance(5)
            r.tick()
            await Task.yield()
        }
        await settle { checks.asked == 1 }
        #expect(checks.asked == 1)
        // The answer lands after the fact and is applied to the stretch from its start.
        await settle { (r.openWindow(macID: "m1")?.excusedPhoneNetworkMs ?? 0) > 0 }
        let open = r.openWindow(macID: "m1")
        #expect(open?.downDroppedMs == 0)
        #expect((open?.excusedPhoneNetworkMs ?? 0) >= 20_000)
        r.stop()
        #expect(submitted.all.count == 1)
        #expect(number(submitted.all[0], "down_dropped_ms") == 0)
        #expect(number(submitted.all[0], "drops") == 1)
    }

    @Test func aHealthyLinkNeverAsksTheCheck() async {
        let now = Now()
        let checks = Checks()
        let r = recorder(now, Submitted(), checks: checks)
        r.link(macID: "m1", .connected(transport: "wireguard"))
        r.network("wifi", changed: false)
        r.appActive(true)
        for _ in 0..<720 { now.advance(5); r.tick() }
        await Task.yield()
        #expect(checks.asked == 0)
    }

    @Test func simulationsAreRecorded() {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        r.simulations = ["relay_only"]
        r.link(macID: "m1", .connected(transport: "wireguard"))
        r.appActive(true)
        now.advance(10)
        r.stop()
        #expect(submitted.all.first?.fields["relay_only"] == .flag(true))
        #expect(submitted.all.first?.fields["block_udp"] == .flag(false))
    }

    // MARK: Through the incident reporter

    func reporter(_ now: Now, _ submitted: Submitted, watches: Bool = true) -> ConnectivityIncidentReporter {
        let app = ConnectivityIncidentApp(version: "1.2.0", build: "7", config: "TestFlight", simulator: false, model: "iPhone17,4", os: "27.2")
        return ConnectivityIncidentReporter(file: nil, app: app, watches: watches, ledger: recorder(now, submitted),
                                            isTeam: { false }, check: { (true, true) }, send: { _, _, _ in nil })
    }

    @Test func theReporterFeedsTheLedgerForAPhoneOutsideTheTeam() throws {
        let now = Now()
        let submitted = Submitted()
        let r = reporter(now, submitted)
        r.link(macID: "m1", name: "Studio", .connected(transport: "wireguard"), path: "turnTLS")
        r.currentNetwork("cellular")
        r.appActive(true)
        now.advance(30)
        r.dropped(macID: "m1", reason: "stream ended")
        r.link(macID: "m1", name: "Studio", .trying(transport: "wireguard", reason: nil, newDial: true))
        r.dialFailed(macID: "m1", reason: "no route", code: "network_blocked")
        now.advance(20)
        r.tick()
        r.stop()
        let record = try #require(submitted.all.first)
        #expect(record.kind == .connectionWindow)
        #expect(number(record, "foreground_ms") == 50_000)
        #expect(number(record, "up_ms") == 30_000)
        #expect(number(record, "drops") == 1)
        #expect(record.fields["dial_error_code"] == .code("network_blocked"))
        #expect(record.fields["path"] == .code("turn_tls"))
        #expect(record.fields["network"] == .code("cellular"))
        // The Mac's id and name are nowhere in it.
        #expect(!String(describing: record).contains("m1"))
        #expect(!String(describing: record).contains("Studio"))
    }

    @Test func aReporterThatDoesNotWatchRunsNoLedger() {
        let r = reporter(Now(), Submitted(), watches: false)
        #expect(r.ledger == nil)
    }

    @Test func signOutSendsTheOpenWindow() async {
        let now = Now()
        let submitted = Submitted()
        let r = reporter(now, submitted)
        r.link(macID: "m1", name: "Studio", .connected(transport: "wireguard"))
        r.appActive(true)
        now.advance(15)
        await r.signOut()
        #expect(submitted.all.count == 1)
        #expect(number(submitted.all[0], "foreground_ms") == 15_000)
    }

    // MARK: The link's inputs

    @Test func theDialErrorCodeIsTheRustCodeWhenItIsOneWordElseAFixedWord() {
        #expect(LinkConnectivityEvents.errorCode(LinkError(code: "network_blocked", message: "{}")) == "network_blocked")
        #expect(LinkConnectivityEvents.errorCode(LinkError(code: "Could not reach 10.0.0.1: timed out", message: "")) == "other")
        #expect(LinkConnectivityEvents.errorCode(LiveAPI.Failure(status: 500, code: "x", message: "y")) == "service_refused")
        #expect(LinkConnectivityEvents.errorCode(URLError(.timedOut)) == "other")
    }

    #if os(iOS)
    @Test func aConnectedPhaseGivesTheLedgerItsPath() {
        #expect(LiveCoordinator.ledgerPath(.connected(.webRTC, .turnTLS, rttMillis: 3)) == "turnTLS")
        #expect(LiveCoordinator.ledgerPath(.connected(.wireGuard, .httpsRelay, rttMillis: nil)) == "httpsRelay")
        #expect(LiveCoordinator.ledgerPath(.connecting(.webRTC, attempt: 1)) == nil)
        #expect(LiveCoordinator.ledgerPath(.idle) == nil)
    }
    #endif
}
