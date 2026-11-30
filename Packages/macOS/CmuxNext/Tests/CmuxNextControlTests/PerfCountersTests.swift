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
                stalls: { self.values.withLock { ($0.stalls.0, $0.stalls.1) } }, passes: { self.values.withLock { $0.passes } },
                processes: { self.values.withLock { $0.processes } })
        }
    }

    private static func app(cpu: UInt64, footprint: UInt64) -> PerfCounters.Process {
        PerfCounters.Process(pid: 7, kind: "app", name: "cmux NEXT", cpuNanos: cpu, wakeups: cpu / 1_000, footprintBytes: footprint)
    }

    @Test func firstReadIsTheBaseAndTheNextAWindow() throws {
        let fake = Fake()
        let counters = PerfCounters(sources: fake.sources)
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
        let counters = PerfCounters(sources: fake.sources)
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
        let counters = PerfCounters(sources: fake.sources, capacity: 3)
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

    @Test func timerSamplesOffTheMainThreadAndStops() async throws {
        let fake = Fake()
        let counters = PerfCounters(sources: fake.sources)
        counters.start()
        counters.start() // no second timer
        try await Task.sleep(for: .milliseconds(200))
        counters.stop()
        // The first fire (at start) is the base: no window yet, and no crash on stop.
        #expect(counters.samples().isEmpty)
    }
}
