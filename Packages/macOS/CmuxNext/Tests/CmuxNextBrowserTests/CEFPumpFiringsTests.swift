import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextBrowser

/// One firing of the pump is one `CefDoMessageLoopWork` call on the app's main thread. At 1,500 workspaces under load
/// one held it 297 ms with 13.6 ms of CPU (2026-12-07: a task destroyed a hidden page's compositor and waited for the
/// GPU process), and nothing said which of cmux's steps it followed: the stall journal starts at 50 ms and stops at
/// cmux's frames. The firing journal (`debug.cef` `pump_firings`) counts every firing by length, wall against CPU, and
/// keeps the long ones with the page steps of the 100 ms before them.
@MainActor
@Suite struct CEFPumpFiringsTests {
    private static let hide = "visible(false) was=true shown=true"
    private static let show = "visible(true) was=false shown=true"

    @Test func everyFiringIsCountedByItsLength() {
        var firings = CEFPumpFirings()
        for wall in [0.000_5, 0.003, 0.006, 0.012, 0.02, 0.07, 0.297] { firings.record(start: 100, wall: wall, cpu: wall) }
        #expect(firings.buckets.map(\.count) == [1, 1, 1, 1, 1, 1, 1])
        #expect(firings.buckets.map(\.under) == [0.001, 0.004, 0.008, 0.016, 0.05, 0.1, nil])
        #expect(firings.long.map(\.wall) == [0.012, 0.02, 0.07, 0.297], "long from 8 ms: half a 60 Hz refresh")
        #expect(abs(firings.buckets[6].wall - 0.297) < 1e-9 && abs(firings.buckets[6].cpu - 0.297) < 1e-9)
    }

    /// The firing of the benchmark run: 297 ms of wall time, 13.6 ms of CPU. A firing that computed for as long is not
    /// a wait.
    @Test func aLongFiringThatSleptIsAWait() {
        var firings = CEFPumpFirings()
        firings.record(start: 100, wall: 0.297, cpu: 0.013_6)
        firings.record(start: 101, wall: 0.03, cpu: 0.029)
        firings.record(start: 102, wall: 0.004, cpu: 0.000_1) // short: not judged
        #expect(firings.waited == 1)
        #expect(abs(firings.waitedSeconds - 0.283_4) < 1e-9)
    }

    @Test func aLongFiringKeepsThePageStepsOfThe100msBeforeIt() throws {
        var firings = CEFPumpFirings()
        firings.note(tab: "old", event: Self.hide, now: 99.85) // 150 ms before: too old
        firings.note(tab: "a", event: Self.hide, now: 99.95)
        firings.note(tab: "a", event: "focus(false) created=true shown=true", now: 99.96) // changes nothing Chromium owns
        firings.note(tab: "b", event: "host-conceal wasShown=true", now: 100.1) // inside the firing
        firings.note(tab: "late", event: Self.show, now: 100.4) // after it ended
        firings.record(start: 100, wall: 0.297, cpu: 0.013_6)
        let firing = try #require(firings.long.first)
        #expect(firing.before.map(\.tab) == ["a", "b"])
        #expect(firings.causes["conceal+hide"]?.count == 1)
        #expect(firings.causes["conceal+hide"]?.longest == 0.297)
    }

    @Test func aLongFiringAfterNoPageStepHasNoCause() {
        var firings = CEFPumpFirings()
        firings.record(start: 100, wall: 0.05, cpu: 0.001)
        firings.record(start: 200, wall: 0.02, cpu: 0.001)
        #expect(firings.causes["none"]?.count == 2)
        #expect(abs((firings.causes["none"]?.wall ?? 0) - 0.07) < 1e-9)
    }

    /// A parked page view takes its visibility again each time it is laid out: a hide of a hidden page is no hide.
    @Test(arguments: [
        ("visible(false) was=true shown=true", "hide"), ("visible(true) was=false shown=false", "show"),
        ("visible(false) was=false shown=false", "resync"), ("visible(true) was=true shown=true", "resync"),
        ("host-present hidden=true created=true", "present"), ("host-conceal wasShown=false", "conceal"),
        ("attach pendingFocus=false shown=true", "created"), ("chromium-before-close", "closed"),
    ])
    func aPageStepHasAKind(event: String, kind: String) {
        #expect(CEFPumpFirings.kind(of: event) == kind)
    }

    @Test(arguments: ["focus(true) created=true shown=true", "ready-for-keys", "cef-loading true", "grant kept: motion", "chromium-tab-activated"])
    func otherLifecycleEventsAreNotKept(event: String) {
        #expect(CEFPumpFirings.kind(of: event) == nil)
    }

    /// The rings are bounded; the sums by cause are of every long firing since the start.
    @Test func theRingKeepsTheLastLongFiringsAndTheSumsKeepAll() {
        var firings = CEFPumpFirings()
        for index in 0 ..< 200 {
            firings.note(tab: "t\(index)", event: Self.hide, now: Double(index))
            firings.record(start: Double(index) + 0.01, wall: 0.02, cpu: 0.001)
        }
        #expect(firings.long.count == CEFPumpFirings.longKept)
        #expect(firings.long.first?.before.first?.tab == "t\(200 - CEFPumpFirings.longKept)")
        #expect(firings.long.last?.before.first?.tab == "t199")
        #expect(firings.causes["hide"]?.count == 200)
        #expect(firings.waited == 200)
    }

    @Test func theReportIsPlainJSONInMilliseconds() throws {
        var firings = CEFPumpFirings()
        firings.note(tab: "a", event: Self.hide, now: 99.95)
        firings.record(start: 100, wall: 0.297, cpu: 0.013_6)
        firings.record(start: 101, wall: 0.000_2, cpu: 0.000_2)
        let report = firings.report
        #expect(JSONSerialization.isValidJSONObject(report))
        #expect(report["firings"] as? Int == 2)
        #expect(report["long"] as? Int == 1)
        #expect(report["waited"] as? Int == 1)
        #expect(report["waited_ms"] as? Double == 283.4)
        let buckets = try #require(report["buckets"] as? [[String: Any]])
        #expect(buckets.first?["under_ms"] as? Double == 1 && buckets.last?["under_ms"] is NSNull)
        let causes = try #require(report["by_cause"] as? [[String: Any]])
        #expect(causes.first?["cause"] as? String == "hide" && causes.first?["longest_ms"] as? Double == 297)
        let long = try #require((report["long_firings"] as? [[String: Any]])?.first)
        #expect(long["start_uptime_ns"] as? Double == 100e9 && long["wall_ms"] as? Double == 297 && long["cpu_ms"] as? Double == 13.6)
        let before = try #require((long["before"] as? [[String: Any]])?.first)
        #expect(before["ms_before"] as? Double == 50 && before["tab"] as? String == "a" && before["event"] as? String == Self.hide)
    }

    /// `debug.cef` takes the pump's keys from the stats: `pump` always, `pump_firings` when the build keeps a journal.
    @Test func theStatsReportThePumpAndItsJournal() throws {
        var stats = CEFPumpStats()
        stats.workRuns = 3
        #expect(Set(stats.report.keys) == ["pump"])
        #expect((stats.report["pump"] as? [String: Double])?["work_runs"] == 3)
        stats.firings = CEFPumpFirings()
        stats.firings?.record(start: 100, wall: 0.02, cpu: 0.001)
        #expect(Set(stats.report.keys) == ["pump", "pump_firings"])
        #expect((stats.report["pump_firings"] as? [String: Any])?["long"] as? Int == 1)
        #expect(JSONSerialization.isValidJSONObject(stats.report))
    }

    // MARK: - The pump

    /// A running pump whose `CefDoMessageLoopWork` takes `wall` seconds of its clock and none of the thread's CPU, as
    /// a call that waits on another process does.
    private static func pump(wall: TimeInterval) -> (CEFMessagePump, CEFPumpCrossThreadGateTests.Timer, CEFPumpCrossThreadGateTests.Clock) {
        let timer = CEFPumpCrossThreadGateTests.Timer()
        let clock = CEFPumpCrossThreadGateTests.Clock()
        let ledger = WakeupLedger()
        let pump = CEFMessagePump(
            work: { clock.seconds += wall }, safetyNet: .none, timer: timer, clock: { clock.seconds }, ledger: ledger,
            gate: CEFPumpCrossThreadGate(ledger: ledger))
        pump.start()
        return (pump, timer, clock)
    }

    @Test func thePumpTimesEachFiringWallAgainstCPU() throws {
        let (pump, timer, clock) = Self.pump(wall: 0.2)
        timer.fire() // the start's pass
        let firings = try #require(pump.stats.firings)
        #expect(firings.buckets.last?.count == 1)
        let firing = try #require(firings.long.first)
        #expect(firing.start == 100 && abs(firing.wall - 0.2) < 1e-9)
        #expect(firing.cpu >= 0 && firing.cpu < 0.1, "the thread's own CPU time, not the clock's")
        #expect(firings.waited == 1)
        #expect(clock.seconds > 100)
    }

    /// The page steps reach the journal from the lifecycle trace the engine's hosts write to, with the journal's sink
    /// (the input journal) still reading every one.
    @Test func thePumpReadsThePageStepsOfTheLifecycleTrace() throws {
        var journal: [String] = []
        let trace = BrowserLifecycleTrace { tab, event in journal.append("\(tab) \(event)") }
        let (pump, timer, clock) = Self.pump(wall: 0.2)
        timer.fire()
        pump.journalPageSteps(of: trace)
        clock.seconds += 10
        let hiddenAt = clock.seconds
        trace.record(BrowserTabID(rawValue: "tab-1"), Self.hide)
        trace.record(BrowserTabID(rawValue: "tab-1"), "focus(false) created=true shown=true")
        clock.seconds += 0.03
        pump.request(milliseconds: 0)
        timer.fire()
        let firings = try #require(pump.stats.firings)
        #expect(firings.long.count == 2)
        #expect(firings.long.last?.before == [CEFPumpFirings.Note(at: hiddenAt, tab: "tab-1", event: Self.hide)])
        #expect(firings.causes["hide"]?.count == 1 && firings.causes["none"]?.count == 1)
        #expect(journal == ["tab-1 \(Self.hide)", "tab-1 focus(false) created=true shown=true"], "the sink still reads every event")
    }
}
