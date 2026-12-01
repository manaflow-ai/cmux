@testable import CmuxNextControl
import CmuxNextCompat
import CmuxNextSettings
import CmuxNextSignposts
import Testing

/// The perf counters' ring keeps each window's deltas (main-thread CPU and gaps, passes, per-process CPU and
/// footprint), drops the oldest past its capacity, and answers `perf.counters` after a sequence.
struct PerfCountersTests {
    /// Sources a test steps by hand.
    final class Fake: Sendable {
        struct Values: Sendable {
            var now: UInt64 = 0
            var mainCPU: UInt64 = 0
            var gapMax: UInt64 = 0
            var gaps: (UInt64, UInt64) = (0, 0)
            var wakes: UInt64 = 0
            var stalls: (UInt64, UInt64) = (0, 0)
            var passes: [SignpostName: SignpostTally.Entry] = [:]
            var processes: [PerfCounters.Process] = []
        }

        let values = Mutex(Values())

        var sources: PerfCounters.Sources {
            PerfCounters.Sources(
                now: { self.values.withLock { $0.now } }, mainCPUNanos: { self.values.withLock { $0.mainCPU } },
                takeGapMaxNanos: { self.values.withLock { v in defer { v.gapMax = 0 }; return v.gapMax } },
                gapCounts: { self.values.withLock { ($0.gaps.0, $0.gaps.1) } }, mainWakes: { self.values.withLock { $0.wakes } },
                stalls: { self.values.withLock { ($0.stalls.0, $0.stalls.1) } }, passes: { self.values.withLock { $0.passes } })
        }

        func counters(window: Duration = PerfCounters.defaultWindow, capacity: Int = PerfCounters.capacity) -> PerfCounters {
            let counters = PerfCounters(sources: sources, window: window, capacity: capacity)
            counters.setProcessSource { self.values.withLock { $0.processes } }
            return counters
        }
    }

    private static func app(cpu: UInt64, footprint: UInt64) -> PerfCounters.Process {
        PerfCounters.Process(pid: 7, kind: "app", name: "cmux NEXT", cpuNanos: cpu, wakeups: cpu / 1_000, footprintBytes: footprint)
    }

    @Test func firstReadIsTheBaseAndTheNextAWindow() throws {
        let fake = Fake()
        let counters = fake.counters()
        fake.values.withLock { $0.processes = [Self.app(cpu: 1_000_000, footprint: 100)] }
        counters.sample()
        #expect(counters.samples().isEmpty)
        fake.values.withLock { v in
            v.now = 10_000_000_000
            v.mainCPU = 2_500_000_000
            v.gapMax = 120_000_000
            v.gaps = (3, 9)
            v.wakes = 400
            v.stalls = (1, 120_000_000)
            v.passes = [.stallSidebarRows: SignpostTally.Entry(count: 50, totalNanos: 900_000_000, maxNanos: 80_000_000)]
            v.processes = [Self.app(cpu: 3_000_000, footprint: 200)]
        }
        counters.sample()
        let sample = try #require(counters.samples().first)
        #expect(sample.sequence == 1)
        #expect(sample.wallNanos == 10_000_000_000)
        #expect(sample.mainCPUNanos == 2_500_000_000)
        #expect(sample.longestGapNanos == 120_000_000)
        #expect(sample.gapsOver60Hz == 3 && sample.gapsOver120Hz == 9)
        #expect(sample.stalls == 1 && sample.stallNanos == 120_000_000)
        #expect(sample.passes["stall.sidebar_rows"] == .init(count: 50, totalNanos: 900_000_000, maxNanos: 80_000_000))
        #expect(sample.processes.first?.cpuNanos == 2_000_000)
        #expect(sample.processes.first?.footprintBytes == 200)
    }

    @Test func passesDiffAgainstThePreviousWindow() throws {
        let fake = Fake()
        let counters = fake.counters()
        fake.values.withLock { $0.passes = [.stallSidebarRows: .init(count: 10, totalNanos: 100, maxNanos: 9)] }
        counters.sample()
        fake.values.withLock { $0.passes = [.stallSidebarRows: .init(count: 10, totalNanos: 100, maxNanos: 0)] }
        counters.sample()
        fake.values.withLock { $0.passes = [.stallSidebarRows: .init(count: 13, totalNanos: 160, maxNanos: 30)] }
        counters.sample()
        let samples = counters.samples()
        #expect(samples.count == 2)
        #expect(samples[0].passes.isEmpty)
        #expect(samples[1].passes["stall.sidebar_rows"] == .init(count: 3, totalNanos: 60, maxNanos: 30))
    }

    @Test func ringDropsTheOldestAndAnswersAfterASequence() throws {
        let fake = Fake()
        let counters = fake.counters(capacity: 3)
        for step in 0...5 {
            fake.values.withLock { $0.now = UInt64(step) * 10 }
            counters.sample()
        }
        #expect(counters.samples().map(\.sequence) == [3, 4, 5])
        #expect(counters.samples(after: 4).map(\.sequence) == [5])
        let reply = try counters.json(["since": .number(3)])
        guard case .object(let object) = reply, case .array(let samples)? = object["samples"] else {
            Issue.record("perf.counters answered \(reply)")
            return
        }
        #expect(samples.count == 2)
        #expect(throws: ControlError.self) { try counters.json(["since": .number(-1)]) }
    }

    /// A wake opens a window; a wake during it opens the next at its end; a window with no wake closes the run,
    /// so an idle app takes no deadline from the counters.
    @Test func wakesOpenWindowsAndIdleClosesThem() async throws {
        let fake = Fake()
        let counters = fake.counters(window: .milliseconds(40))
        counters.noteAwake() // opens: the base read
        counters.noteAwake() // during the first window: a second opens at its end
        let deadline = ContinuousClock.now + .seconds(5)
        while counters.samples().count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        // The first window, then the second (no wake during it): the run ends there.
        #expect(counters.samples().map(\.sequence) == [1, 2])
        counters.noteAwake() // a new run after the idle stretch
        while counters.samples().count < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(Array(counters.samples().map(\.sequence).prefix(3)) == [1, 2, 3])
    }

    /// The watchdog's gaps land in the counters: the longest since the last read (and it starts over), and the
    /// gaps a 120 Hz and a 60 Hz display missed, which no read resets.
    @Test func gapsFromTheWatchdogFeedTheWindow() throws {
        let watchdog = MainThreadWatchdog() // never started: only its counters are read
        let counters = watchdog.perf
        counters.noteGap(5_000_000)
        counters.noteGap(20_000_000)
        counters.noteGap(10_000_000)
        #expect(counters.gapsOver120Hz.load(ordering: .relaxed) == 2)
        #expect(counters.gapsOver60Hz.load(ordering: .relaxed) == 1)
        let sources = PerfCounters.Sources(watchdog: watchdog, counters: counters, tally: SignpostTally())
        #expect(sources.takeGapMaxNanos() == 20_000_000)
        #expect(sources.takeGapMaxNanos() == 0)
        #expect(sources.gapCounts() == (over60Hz: 1, over120Hz: 2))
    }

    @Test func durationsBecomeWholeNanosecondsWithoutTrapping() {
        #expect(PerfCounters.nanos(.milliseconds(1_500)) == 1_500_000_000)
        #expect(PerfCounters.nanos(.nanoseconds(7)) == 7)
        #expect(PerfCounters.nanos(.seconds(-1)) == 0)
        #expect(PerfCounters.nanos(.seconds(Int64.max)) == .max)
    }
}
