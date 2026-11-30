@testable import CmuxNextControl
import Foundation
@testable import CmuxNextCompat
import CmuxNextSettings
import Testing

/// cmuxterm-hq#8670 (hang-watch f25371c1bd): on Air-Blue (2026-11-30T13:50Z, nightly b38d70c) the
/// main thread spent 2.08 s in `HostLoad.current()` -> `getloadavg` -> `__sysctl`, called from
/// `heartbeat` -> `stallHost` as a stall ended, on a Mac under memory pressure. The main thread now
/// makes no syscall to end a stall: the watchdog thread reads the host while the stall runs.
@Suite(.serialized, .timeLimit(.minutes(1))) struct MainThreadWatchdogStallEndTests {
    /// Host reads that block as that `__sysctl` did: ending a stall must not wait on them, and the
    /// stall is still judged by what the watchdog thread read while it ran.
    @MainActor
    @Test func theMainThreadEndsAStallWithNoHostRead() {
        let clock = ManualUptime()
        let reads = BlockingHostReads(delay: 0.4)
        let watchdog = MainThreadWatchdog(configuration: .init(threshold: .milliseconds(50), sampleStacks: false, logStalls: false,
                                                               hangAssertThreshold: nil),
                                          uptime: clock.read, readHostLoad: reads.hostLoad, readTaskEvents: reads.taskEvents)
        watchdog.heartbeat(.afterWaiting)
        let beat = watchdog.beatSequence.load(ordering: .acquiring)
        // What the watchdog thread read while the stall ran: a Mac at 30 on 10 cores, and this
        // process at 6 cores between its first sample and its latest check.
        watchdog.stallEvents.withLock {
            $0 = StallReadings(beat: beat, counts: TaskEventCounts(faults: 0, pageIns: 0, processCPUNanos: 0, uptimeNanos: 1_000_000_000),
                               memory: nil, host: HostLoad(one: 30, five: 20, fifteen: 10, cores: 10),
                               latest: TaskEventCounts(faults: 0, pageIns: 0, processCPUNanos: 6_000_000_000, uptimeNanos: 2_000_000_000))
        }
        clock.advance(by: .seconds(3))
        let started = ContinuousClock.now
        watchdog.heartbeat(.beforeWaiting)
        let ending = ContinuousClock.now - started
        let mainThreadReads = reads.onMainThread.load(ordering: .relaxed)
        #expect(mainThreadReads == 0, "the main thread read the host to end a stall")
        #expect(ending < .milliseconds(200), "ending the stall waited \(ending) on the host")
        let record = watchdog.log.records().first
        #expect(record?.duration == .seconds(3))
        #expect(record?.details["verdict"] == JSONValue.string("starved"))
        #expect(record?.details["host_load_1m"] == JSONValue.number(30))
        #expect(record?.details["process_cores"] == JSONValue.number(6))
    }
}

/// Host reads that block like a `__sysctl` under memory pressure, counting those made on the main thread.
private final class BlockingHostReads: Sendable {
    let onMainThread = Atomic<Int>(0)
    private let delay: TimeInterval

    init(delay: TimeInterval) { self.delay = delay }

    var hostLoad: @Sendable () -> HostLoad? {
        { [self] in
            block()
            return HostLoad(one: 1, five: 1, fifteen: 1, cores: 10)
        }
    }

    var taskEvents: @Sendable () -> TaskEventCounts? {
        { [self] in
            block()
            return nil
        }
    }

    private func block() {
        if Thread.isMainThread { onMainThread.add(1, ordering: .relaxed) }
        Thread.sleep(forTimeInterval: delay)
    }
}
