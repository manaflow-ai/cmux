@testable import CmuxMobileLive
import CmuxTelemetryUplink
import Foundation
import Testing

// MARK: The service's verdict on the wire

/// `awake` and `lastPingAgeMs` (API 0.21.0, PROTOCOL.md "Mac liveness") in `hello` and `presence`.
@Suite struct MacLivenessWireTests {
    func presence(_ mac: String) -> LiveAPI.Mac? {
        guard case .presence(let value)? = SignalFrame.parse(Data(#"{"type":"presence","mac":\#(mac)}"#.utf8)) else { return nil }
        return value
    }

    @Test func presenceCarriesTheVerdictAndThePingAge() {
        let awake = presence(#"{"deviceId":"m1","name":"mini","online":true,"lastSeenAt":null,"quietMs":4000,"awake":true,"lastPingAgeMs":4000}"#)
        #expect(awake?.awake == true)
        #expect(awake?.lastPingAgeMs == 4000)
        let asleep = presence(#"{"deviceId":"m1","name":"mini","online":true,"lastSeenAt":null,"awake":false,"lastPingAgeMs":61000}"#)
        #expect(asleep?.awake == false)
        #expect(asleep?.lastPingAgeMs == 61000)
    }

    @Test func aMissingVerdictIsNoVerdict() {
        // An older service sends neither field: the shape the app always read.
        let old = presence(#"{"deviceId":"m1","name":"mini","online":true,"lastSeenAt":null,"quietMs":4000}"#)
        #expect(old?.awake == nil)
        #expect(old?.lastPingAgeMs == nil)
        #expect(old == LiveAPI.Mac(deviceId: "m1", name: "mini", online: true))
    }

    @Test func aNullVerdictIsNoVerdict() {
        // A host that never pinged: the service says it does not know.
        let unknown = presence(#"{"deviceId":"m1","name":"mini","online":true,"lastSeenAt":null,"awake":null}"#)
        #expect(unknown?.awake == nil)
        #expect(unknown?.lastPingAgeMs == nil)
    }

    @Test func helloListsCarryItPerMac() throws {
        let hello = Data(#"{"type":"hello","you":"p1","macs":[{"deviceId":"a","name":"A","online":true,"awake":true,"lastPingAgeMs":2000},{"deviceId":"b","name":"B","online":true,"awake":false,"lastPingAgeMs":70000},{"deviceId":"c","name":"C","online":true,"awake":null},{"deviceId":"d","name":"D","online":false}]}"#.utf8)
        guard case .hello(_, let macs)? = SignalFrame.parse(hello) else { Issue.record("no hello"); return }
        #expect(macs.map(\.awake) == [true, false, nil, nil])
        #expect(macs.map(\.lastPingAgeMs) == [2000, 70000, nil, nil])
    }

    // `Mac.livenessInput`: what the ledger is told about a listed Mac.

    @Test func aMacThatSaidSleepIsAsleepWhetherListedOnlineOrOffline() {
        let online = LiveAPI.Mac(deviceId: "m1", name: "mini", online: true, awake: true, offlineReason: "sleep")
        #expect(online.livenessInput.online == true)
        #expect(online.livenessInput.awake == false)
        let offline = LiveAPI.Mac(deviceId: "m1", name: "mini", online: false, offlineReason: "sleep")
        #expect(offline.livenessInput.online == true)
        #expect(offline.livenessInput.awake == false)
    }

    @Test func anyOtherMacPassesItsListingThrough() {
        for reason in [nil, "quit", "connections_off", "signed_out", "not-a-word"] as [String?] {
            for online in [true, false] {
                for awake in [true, false, nil] as [Bool?] {
                    let mac = LiveAPI.Mac(deviceId: "m1", name: "mini", online: online, awake: awake, offlineReason: reason)
                    #expect(mac.livenessInput.online == online, "reason \(String(describing: reason)) online \(online) awake \(String(describing: awake))")
                    #expect(mac.livenessInput.awake == awake, "reason \(String(describing: reason)) online \(online) awake \(String(describing: awake))")
                }
            }
        }
    }
}

// MARK: The tracker

@Suite struct MacLivenessTrackerTests {
    let t0 = ContinuousClock.now
    func at(_ seconds: Int) -> ContinuousClock.Instant { t0 + .seconds(seconds) }

    @Test func anAsleepVerdictIsGivenAndHeld() {
        var tracker = MacLivenessTracker()
        #expect(tracker.observe(macID: "m1", online: true, awake: false, at: at(0)) == .asleep)
        #expect(tracker.heldAsleep == ["m1"])
        // Said again at every tick while it stands.
        for s in stride(from: 5, through: 120, by: 5) {
            let said = tracker.tick(at: at(s))
            #expect(said.map(\.macID) == ["m1"])
            #expect(said.map(\.verdict) == [.asleep])
        }
    }

    @Test func anOlderVerdictThanItsBoundIsUnknownOnceAndThenSilent() {
        var tracker = MacLivenessTracker(rules: .init(staleAfter: .seconds(60)))
        _ = tracker.observe(macID: "m1", online: true, awake: false, at: at(0))
        #expect(tracker.tick(at: at(60)).map(\.verdict) == [.asleep])
        #expect(tracker.tick(at: at(65)).map(\.verdict) == [.unknown])
        #expect(tracker.heldAsleep.isEmpty)
        #expect(tracker.tick(at: at(70)).isEmpty)
    }

    @Test func theServiceSayingItAgainRenewsTheBound() {
        var tracker = MacLivenessTracker(rules: .init(staleAfter: .seconds(60)))
        _ = tracker.observe(macID: "m1", online: true, awake: false, at: at(0))
        #expect(tracker.observe(macID: "m1", online: true, awake: false, at: at(50)) == .asleep)
        #expect(tracker.tick(at: at(100)).map(\.verdict) == [.asleep])
        #expect(tracker.tick(at: at(115)).map(\.verdict) == [.unknown])
    }

    @Test func awakeAndMissingEndAHoldAndOtherwiseSayNothing() {
        var tracker = MacLivenessTracker()
        // Nothing held: no evidence is added for a verdict that excuses nothing.
        #expect(tracker.observe(macID: "m1", online: true, awake: true, at: at(0)) == nil)
        #expect(tracker.observe(macID: "m1", online: true, awake: nil, at: at(1)) == nil)
        #expect(tracker.tick(at: at(5)).isEmpty)
        // Held: the Mac woke, or reconnected and has not pinged yet.
        _ = tracker.observe(macID: "m1", online: true, awake: false, at: at(10))
        #expect(tracker.observe(macID: "m1", online: true, awake: true, at: at(20)) == .awake)
        #expect(tracker.tick(at: at(25)).isEmpty)
        _ = tracker.observe(macID: "m1", online: true, awake: false, at: at(30))
        #expect(tracker.observe(macID: "m1", online: true, awake: nil, at: at(40)) == .unknown)
        #expect(tracker.heldAsleep.isEmpty)
    }

    @Test func anOfflineMacIsThePresenceNotAVerdictAndEndsTheHold() {
        var tracker = MacLivenessTracker()
        _ = tracker.observe(macID: "m1", online: true, awake: false, at: at(0))
        #expect(tracker.observe(macID: "m1", online: false, awake: nil, at: at(10)) == nil)
        #expect(tracker.heldAsleep.isEmpty)
        // An offline listing never holds, whatever it claims.
        #expect(tracker.observe(macID: "m2", online: false, awake: false, at: at(10)) == nil)
        #expect(tracker.heldAsleep.isEmpty)
    }

    @Test func eachMacIsHeldOnItsOwn() {
        var tracker = MacLivenessTracker()
        _ = tracker.observe(macID: "a", online: true, awake: false, at: at(0))
        _ = tracker.observe(macID: "b", online: true, awake: true, at: at(0))
        #expect(tracker.tick(at: at(5)).map(\.macID) == ["a"])
        tracker.forget(macID: "a")
        #expect(tracker.tick(at: at(10)).isEmpty)
    }
}

// MARK: The ledger fed from it

/// The connection ledger excuses a Mac the service says was asleep, and counts it as before when it does not
/// (docs/OBSERVABILITY.md "Connection ledger").
@MainActor
@Suite struct MacLivenessLedgerTests {
    typealias Now = ConnectionLedgerRecorderTests.Now
    typealias Submitted = ConnectionLedgerRecorderTests.Submitted

    func number(_ record: TelemetryRecord, _ key: String) -> Double {
        if case .number(let value)? = record.fields[key] { return value }
        return -1
    }

    func recorder(_ now: Now, _ submitted: Submitted) -> ConnectionLedgerRecorder {
        ConnectionLedgerRecorder(now: { now.get() }, wall: { Date(timeIntervalSince1970: 1_800_000_000) },
                                 check: { (true, true) }, submit: { submitted.add($0) })
    }

    /// The app in front on Wi-Fi with the link up, for `seconds` of foreground time.
    func healthy(_ r: ConnectionLedgerRecorder, _ now: Now, seconds: Int) {
        r.link(macID: "m1", .connected(transport: "wireguard"), path: "direct")
        r.network("wifi", changed: false)
        r.appActive(true)
        run(r, now, seconds: seconds)
    }

    /// Ticks every 5 s for `seconds`; `every` runs after each tick with the seconds elapsed in this call.
    func run(_ r: ConnectionLedgerRecorder, _ now: Now, seconds: Int, every: (Int) -> Void = { _ in }) {
        var elapsed = 0
        while elapsed < seconds {
            now.advance(5)
            elapsed += 5
            r.tick()
            every(elapsed)
        }
    }

    func sleepStarts(_ r: ConnectionLedgerRecorder) {
        r.dropped(macID: "m1")
        r.link(macID: "m1", .trying(transport: "wireguard", reason: nil, newDial: true))
    }

    func availability(_ record: TelemetryRecord) -> Double {
        number(record, "up_ms") / number(record, "expected_up_ms")
    }

    @Test func aMacThatSleepsForTenMinutesMidWindowIsExcusedAndAvailabilityStaysWhole() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 300)
        // The Mac sleeps: its socket stays open, so the link drops and nothing says why until the service notices.
        sleepStarts(r)
        run(r, now, seconds: 45)
        r.macPresence(macID: "m1", online: true, awake: false)
        // The Mac list keeps saying so every 30 s for the rest of the window (a service that holds the socket).
        run(r, now, seconds: 555) { elapsed in
            if elapsed % 30 == 0 { r.macPresence(macID: "m1", online: true, awake: false) }
        }
        let record = try #require(submitted.all.first)
        #expect(submitted.all.count == 1)
        #expect(number(record, "foreground_ms") == 900_000)
        #expect(number(record, "up_ms") == 300_000)
        #expect(number(record, "excused_mac_asleep_ms") == 600_000)
        for key in ["down_service_ms", "down_dial_failed_ms", "down_dropped_ms", "down_unknown_ms"] {
            #expect(number(record, key) == 0, "\(key)")
        }
        #expect(availability(record) == 1)
        #expect(number(record, "expected_up_ms") == 300_000)
    }

    @Test func aVerdictThatIsNotRenewedGoesStaleAndTheRestCountsAsBefore() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 300)
        sleepStarts(r)
        run(r, now, seconds: 45)
        r.macPresence(macID: "m1", online: true, awake: false)
        // Said once and never again: it stands for the bound (120 s), then the phone no longer takes the service's word.
        run(r, now, seconds: 555)
        let record = try #require(submitted.all.first)
        let excused = number(record, "excused_mac_asleep_ms")
        #expect(excused >= 165_000 && excused <= 170_000)
        // The rest is what it was without a verdict: the drop that began the stretch.
        #expect(number(record, "down_dropped_ms") == 600_000 - excused)
        #expect(availability(record) < 0.5)
    }

    @Test func aMacThatWakesEndsTheExcuse() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 300)
        sleepStarts(r)
        run(r, now, seconds: 45)
        r.macPresence(macID: "m1", online: true, awake: false)
        run(r, now, seconds: 55)
        // It wakes and reconnects: online, no ping yet. Its link is not back for another 30 s.
        r.macPresence(macID: "m1", online: true, awake: nil)
        run(r, now, seconds: 30)
        r.link(macID: "m1", .connected(transport: "wireguard"), path: "direct")
        run(r, now, seconds: 470)
        let record = try #require(submitted.all.first)
        #expect(number(record, "foreground_ms") == 900_000)
        let excused = number(record, "excused_mac_asleep_ms")
        // From the stretch's start to the wake (100 s), give or take the tick the wake fell in.
        #expect(excused >= 95_000 && excused <= 105_000)
        // The 30 s after the wake count as down: awake, and the link not back.
        #expect(number(record, "down_dropped_ms") >= 30_000 && number(record, "down_dropped_ms") <= 35_000)
        #expect(number(record, "up_ms") == 300_000 + 470_000)
    }

    @Test func noVerdictAndAnAwakeVerdictExcuseNothing() throws {
        for awake in [nil, true] as [Bool?] {
            let now = Now()
            let submitted = Submitted()
            let r = recorder(now, submitted)
            healthy(r, now, seconds: 300)
            sleepStarts(r)
            r.macPresence(macID: "m1", online: true, awake: awake)
            run(r, now, seconds: 120) { elapsed in
                if elapsed % 30 == 0 { r.macPresence(macID: "m1", online: true, awake: awake) }
            }
            r.stop()
            let record = try #require(submitted.all.first)
            #expect(number(record, "excused_mac_asleep_ms") == 0)
            // The drop was outside the settle period, so all of the stretch counts.
            #expect(number(record, "down_dropped_ms") == 120_000)
            #expect(availability(record) < 1)
        }
    }

    @Test func aVerdictWhileTheLinkIsUpChangesNothing() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 300)
        // A real drop that the Mac did not cause, and the link back.
        sleepStarts(r)
        run(r, now, seconds: 60)
        r.link(macID: "m1", .connected(transport: "wireguard"), path: "direct")
        run(r, now, seconds: 60)
        // The service now says the Mac is asleep (a reading about now, not about the stretch that ended).
        r.macPresence(macID: "m1", online: true, awake: false)
        run(r, now, seconds: 60)
        r.stop()
        let record = try #require(submitted.all.first)
        #expect(number(record, "excused_mac_asleep_ms") == 0)
        #expect(number(record, "down_dropped_ms") == 60_000)
    }

    @Test func aMacTheServiceCallsOfflineIsThePresenceAndNeverAVerdict() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 300)
        sleepStarts(r)
        run(r, now, seconds: 45)
        r.macPresence(macID: "m1", online: true, awake: false)
        run(r, now, seconds: 45)
        // The service gives up on its half-open socket: offline, which the link's own state says (not wanted: Mac offline).
        r.macPresence(macID: "m1", online: false, awake: nil)
        r.link(macID: "m1", .notWanted(.macOffline))
        run(r, now, seconds: 510)
        let record = try #require(submitted.all.first)
        #expect(number(record, "foreground_ms") == 900_000)
        #expect(number(record, "excused_mac_asleep_ms") == 90_000)
        #expect(number(record, "excused_mac_offline_ms") == 510_000)
        #expect(number(record, "down_dropped_ms") == 0)
        #expect(availability(record) == 1)
    }

    @Test func theRecordCarriesNoMacIdentity() throws {
        let now = Now()
        let submitted = Submitted()
        let r = recorder(now, submitted)
        healthy(r, now, seconds: 60)
        sleepStarts(r)
        r.macPresence(macID: "m1", online: true, awake: false)
        run(r, now, seconds: 60)
        r.stop()
        let record = try #require(submitted.all.first)
        #expect(!String(describing: record).contains("m1"))
    }

    @Test func theReporterPassesTheVerdictToTheLedger() throws {
        let now = Now()
        let submitted = Submitted()
        let app = ConnectivityIncidentApp(version: "1.2.0", build: "7", config: "TestFlight", simulator: false, model: "iPhone17,4", os: "27.2")
        let reporter = ConnectivityIncidentReporter(file: nil, app: app, watches: true, ledger: recorder(now, submitted),
                                                    isTeam: { false }, check: { (true, true) }, send: { _, _, _ in nil })
        reporter.link(macID: "m1", name: "Studio", .connected(transport: "wireguard"))
        reporter.currentNetwork("wifi")
        reporter.appActive(true)
        now.advance(60)
        reporter.dropped(macID: "m1", reason: "stream ended")
        reporter.link(macID: "m1", name: "Studio", .trying(transport: "wireguard", reason: nil, newDial: true))
        reporter.macPresence(macID: "m1", online: true, awake: false)
        now.advance(60)
        reporter.tick()
        reporter.stop()
        let record = try #require(submitted.all.first)
        #expect(number(record, "excused_mac_asleep_ms") == 60_000)
    }
}
