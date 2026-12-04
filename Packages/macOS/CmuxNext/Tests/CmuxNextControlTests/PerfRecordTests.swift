@testable import CmuxNextControl
import CmuxNextSettings
@testable import CmuxNextSignposts
import Foundation
import Testing

/// `perf.record` (`cmux app perf doctor --record`) names where the main thread went over one window with
/// no dSYM step: each signpost's share of the window, and the window's stalls of 100 ms or more with
/// their stacks symbolicated in-process. Each test uses its own tally and log, never the app's.
struct PerfRecordTests {
    private let tally = SignpostTally()
    private let log = HangLog()
    private var record: PerfRecord { PerfRecord(tally: tally, log: log) }

    @Test func reportsSpanSharesAndOnlyTheWindowsStallsOver100msSlowestFirst() throws {
        let record = record
        log.append(startUptimeNanos: 1, duration: .milliseconds(400), addresses: []) // before the window
        _ = try record.handle(["action": "start"])
        let stall = Signposter(category: .stall, mirror: SignpostMetricKitMirror(), tally: tally)
        let rows = stall.begin(.stallSidebarRows, "kind=reload")
        stall.end(.stallSidebarRows, rows)
        log.append(startUptimeNanos: 2, duration: .milliseconds(60), addresses: []) // under the floor
        log.append(startUptimeNanos: 3, duration: .milliseconds(150), addresses: [], details: ["verdict": "ours"])
        log.append(startUptimeNanos: 4, duration: .milliseconds(900), addresses: [])
        log.append(startUptimeNanos: 5, duration: .milliseconds(500), addresses: [], kind: .busy) // not a stall

        let report = try record.handle(["action": "stop"])
        #expect(report["recording"] == false)
        #expect((report["window_ms"]?.doubleValue ?? -1) >= 0)
        guard case let .array(spans)? = report["spans"] else { Issue.record("no spans"); return }
        #expect(spans.first?["name"] == "stall.sidebar_rows")
        #expect(spans.first?["count"] == 1)
        #expect(spans.first?["share_pct"]?.doubleValue != nil)
        #expect(report["stalls_over_100ms"] == 2)
        guard case let .array(stalls)? = report["stalls"] else { Issue.record("no stalls"); return }
        #expect(stalls.map { $0["duration_ms"]?.doubleValue } == [900, 150])
        #expect(stalls[1]["verdict"] == "ours")
        #expect(stalls[0]["frames"] == .array([]))
    }

    @Test func mainTaskOwnersComeBackAsDetail() throws {
        let record = record
        _ = try record.handle(["action": "start"])
        let stall = Signposter(category: .stall, mirror: SignpostMetricKitMirror(), tally: tally)
        let task = stall.begin(.stallMainTask, taskClass: "visible", owner: "Sidebar.rows")
        stall.end(.stallMainTask, task)
        let report = try record.handle([:])
        #expect(report["recording"] == true)
        guard case let .array(spans)? = report["spans"] else { Issue.record("no spans"); return }
        #expect(spans.first?["name"] == "stall.main_task")
        #expect(spans.first?["detail"] == "owner=Sidebar.rows")
        record.stop()
        #expect(!tally.isOn)
    }

    @Test func beforeAnyStartNothingIsListedAndABadActionIsRefused() throws {
        let record = record
        log.append(startUptimeNanos: 1, duration: .milliseconds(400), addresses: [])
        let report = try record.handle([:])
        #expect(report["stalls_over_100ms"] == 0)
        #expect(report["window_ms"] == 0)
        #expect(throws: ControlError.self) { try record.handle(["action": "rewind"]) }
    }

    @Test func aStackIsSymbolicatedInProcess() {
        // This function's own return address resolves to a name with no dSYM.
        let addresses = Thread.callStackReturnAddresses.prefix(4).map { UInt(truncating: $0) }
        let json = PerfRecord.stallJSON(HangRecord(sequence: 1, startUptimeNanos: 1, duration: .milliseconds(120), cpu: .milliseconds(110),
                                                  addresses: addresses))
        guard case let .array(frames)? = json["frames"] else { Issue.record("no frames"); return }
        #expect(frames.count == addresses.count)
        #expect(frames.allSatisfy { ($0.stringValue ?? "").isEmpty == false })
    }
}
