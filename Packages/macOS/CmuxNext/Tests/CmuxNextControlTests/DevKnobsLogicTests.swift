#if DEBUG
@testable import CmuxNextControl
import Testing

/// The dev knobs' Swift decisions (DevKnobsLogic.swift): which helper processes restart, what the network
/// shaping does to a request, and the frame time overlay's numbers.
@Suite struct DevKnobsLogicTests {
    /// A seeded generator, so a run of decisions is the same every time.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func anUnchangedProcessKeepsRunning() {
        let load = ["/bin/cmux", "dev", "load", "--cpu-threads", "8"]
        let diff = DevKnobsProcessDiff(running: ["load": load], planned: [("load", load)])
        #expect(diff.stop.isEmpty)
        #expect(diff.start.isEmpty)
    }

    @Test func aChangedArgvRestartsOnlyThatProcess() {
        let agents = ["/bin/cmux", "app", "perf", "sim", "--scale", "1"]
        let diff = DevKnobsProcessDiff(running: ["load": ["/bin/cmux", "dev", "load", "--cpu-threads", "8"], "agents": agents],
                                       planned: [("load", ["/bin/cmux", "dev", "load", "--cpu-threads", "4"]), ("agents", agents)])
        #expect(diff.stop == ["load"])
        #expect(diff.start.map(\.id) == ["load"])
        #expect(diff.start.first?.argv.last == "4")
    }

    @Test func aRemovedProcessStopsAndANewOneStarts() {
        let diff = DevKnobsProcessDiff(running: ["load": ["/bin/cmux", "dev", "load"]],
                                       planned: [("agents", ["/bin/cmux", "app", "perf", "sim"])])
        #expect(diff.stop == ["load"])
        #expect(diff.start.map(\.id) == ["agents"])
    }

    @Test func offlineFailsEveryRequestAtOnce() {
        var random = SplitMix(state: 1)
        let shape = DevNetworkShape(offline: true, latencyMs: 800, lossPct: 50)
        for _ in 0..<20 { #expect(shape.decide(using: &random) == .offline) }
    }

    @Test func noKnobPassesWithNoDelayAndIsInactive() {
        var random = SplitMix(state: 7)
        let shape = DevNetworkShape()
        #expect(!shape.isActive)
        #expect(shape.decide(using: &random) == .pass(delayMs: 0))
        #expect(DevNetworkShape(logLevel: "debug").isActive, "a log level alone claims requests, to log them")
    }

    @Test func latencyAndJitterStayInRangeAndLossDropsAboutItsShare() {
        var random = SplitMix(state: 42)
        let shape = DevNetworkShape(latencyMs: 800, jitterMs: 400, lossPct: 15)
        var drops = 0
        let runs = 4_000
        for _ in 0..<runs {
            switch shape.decide(using: &random) {
            case .offline: Issue.record("not offline")
            case .drop(let delay):
                drops += 1
                #expect((800...1_200).contains(delay))
            case .pass(let delay):
                #expect((800...1_200).contains(delay))
            }
        }
        let share = Double(drops) / Double(runs)
        #expect(share > 0.12 && share < 0.18, "dropped \(share)")
    }

    @Test func valuesOutOfRangeAreClamped() {
        let shape = DevNetworkShape(latencyMs: -5, jitterMs: -1, lossPct: 250)
        #expect(shape.latencyMs == 0 && shape.jitterMs == 0 && shape.lossPct == 100)
    }

    @Test func frameStatsGiveFPSAndPercentiles() {
        var stats = DevFrameStats()
        #expect(stats.summary == nil)
        for _ in 0..<95 { stats.add(10) }
        for _ in 0..<5 { stats.add(50) }
        stats.add(.nan)
        stats.add(-1)
        let summary = try? #require(stats.summary)
        #expect(stats.count == 100)
        #expect(summary?.p50 == 10)
        #expect(summary?.p95 == 10)
        #expect(abs((summary?.fps ?? 0) - 1_000 / 12) < 0.001)
    }

    @Test func frameStatsKeepOnlyTheLastWindow() {
        var stats = DevFrameStats()
        for _ in 0..<DevFrameStats.capacity { stats.add(100) }
        for _ in 0..<DevFrameStats.capacity { stats.add(16) }
        #expect(stats.count == DevFrameStats.capacity)
        #expect(stats.summary?.p95 == 16)
    }
}
#endif
