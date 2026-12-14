import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileResources

@Suite struct ResourceWindowAggregatorTests {
    let origin = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ uptime: Double, footprint: Double = 100, avail: Double? = nil, thermal: ThermalLevel = .nominal,
                        lowPower: Bool = false, disk: Double? = nil, warnings: Int = 0, cpu: Double? = nil) -> ResourceSample {
        ResourceSample(uptimeS: uptime, footprintMB: footprint, availMB: avail, thermal: thermal, lowPower: lowPower,
                       diskFreeMB: disk, memoryWarnings: warnings, cpuTimeS: cpu)
    }

    private func background(_ aggregator: inout ResourceWindowAggregator, _ sample: ResourceSample, _ now: Date) -> TelemetryRecord? {
        aggregator.enterBackground(sample, now: now)
    }

    private func tick(_ aggregator: inout ResourceWindowAggregator, _ sample: ResourceSample, _ now: Date) -> TelemetryRecord? {
        aggregator.tick(sample, now: now)
    }

    /// Ticks every 30 s from 30 to `seconds`; returns what each tick emitted.
    private func run(_ aggregator: inout ResourceWindowAggregator, to seconds: Int, footprint: (Int) -> Double = { _ in 100 }) -> [TelemetryRecord] {
        var emitted: [TelemetryRecord] = []
        for second in stride(from: 30, through: seconds, by: 30) {
            if let record = aggregator.tick(sample(Double(second), footprint: footprint(second)), now: origin + Double(second)) { emitted.append(record) }
        }
        return emitted
    }

    @Test func aWindowRollsOverAfterFiveMinutesOfForeground() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0))
        let emitted = run(&aggregator, to: 600)
        #expect(emitted.count == 2)
        let first = try #require(emitted.first)
        #expect(first.kind == .resourceWindow)
        #expect(first.number("foreground_ms") == 300_000)
        #expect(first.windowMs == 300_000)
        #expect(first.at == origin + 300)
    }

    @Test func noRecordBeforeTheWindowIsFull() {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0))
        #expect(run(&aggregator, to: 270).isEmpty)
    }

    @Test func footprintMaxAndMedianAreReadFromTheSamples() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, footprint: 100))
        // Samples 100 at entry, then 110...200 at the ten ticks: eleven values, the sixth is the median.
        let emitted = run(&aggregator, to: 300) { 100 + Double($0 / 30) * 10 }
        let record = try #require(emitted.first)
        #expect(record.number("footprint_mb_max") == 200)
        #expect(record.number("footprint_mb_p50") == 150)
    }

    @Test func evenSampleCountsUseTheLowerMiddle() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, footprint: 10))
        let record = try #require(background(&aggregator, sample(20, footprint: 20), origin + 20))
        #expect(record.number("footprint_mb_p50") == 10)
        #expect(record.number("footprint_mb_max") == 20)
    }

    @Test func availabilityTakesTheMinimumAndIsOmittedWhenNeverRead() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, avail: 900))
        _ = tick(&aggregator, sample(30, avail: 350.55), origin + 30)
        _ = tick(&aggregator, sample(60, avail: 700), origin + 60)
        let record = try #require(background(&aggregator, sample(90), origin + 90))
        #expect(record.number("avail_mb_min") == 350.6)

        var blind = ResourceWindowAggregator()
        blind.enterForeground(sample(0))
        let none = try #require(background(&blind, sample(20), origin + 20))
        #expect(none.fields["avail_mb_min"] == nil)
    }

    @Test func thermalIsTheWorstAndLowPowerIsAnyAndDiskIsTheLast() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, thermal: .nominal, lowPower: false, disk: 5_000))
        _ = tick(&aggregator, sample(30, thermal: .serious, lowPower: true, disk: 4_900), origin + 30)
        _ = tick(&aggregator, sample(60, thermal: .fair, lowPower: false, disk: 4_800.4), origin + 60)
        let record = try #require(background(&aggregator, sample(90, thermal: .nominal, disk: nil), origin + 90))
        #expect(record.code("thermal_worst") == "serious")
        #expect(record.flag("low_power") == true)
        #expect(record.number("disk_free_mb") == 4_800)
    }

    @Test func memoryWarningsAreTheDeltaSinceTheLastRecord() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, warnings: 4))
        var emitted: [TelemetryRecord] = []
        for second in stride(from: 30, through: 600, by: 30) {
            let warnings = second < 300 ? 4 : (second < 330 ? 6 : 7)
            if let record = tick(&aggregator, sample(Double(second), warnings: warnings), origin + Double(second)) { emitted.append(record) }
        }
        #expect(emitted.count == 2)
        #expect(emitted[0].number("mem_warnings") == 2)
        #expect(emitted[1].number("mem_warnings") == 1)
    }

    @Test func cpuIsCpuTimeOverForegroundTime() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, cpu: 10))
        _ = tick(&aggregator, sample(30, cpu: 13), origin + 30)
        _ = tick(&aggregator, sample(60, cpu: 16), origin + 60)
        let record = try #require(background(&aggregator, sample(90, cpu: 19), origin + 90))
        #expect(record.number("cpu_pct_avg") == 10)
    }

    @Test func cpuSpentInTheBackgroundIsNotCounted() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, cpu: 0))
        _ = background(&aggregator, sample(5, cpu: 1), origin + 5)
        // The background hour burns 100 s of CPU; the next foreground stretch starts its own delta.
        aggregator.enterForeground(sample(3_605, cpu: 101))
        let record = try #require(background(&aggregator, sample(3_625, cpu: 103), origin + 3_625))
        #expect(record.number("foreground_ms") == 25_000)
        // 1 s over 5 s, then 2 s over 20 s: 3 s over 25 s.
        #expect(record.number("cpu_pct_avg") == 12)
    }

    @Test func cpuIsCappedAtTheCatalogMaximum() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, cpu: 0))
        let record = try #require(background(&aggregator, sample(20, cpu: 4_000), origin + 20))
        #expect(record.number("cpu_pct_avg") == 1_000)
    }

    @Test func aShortForegroundDoesNotEmitButTheNextOneContinuesTheWindow() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0))
        #expect(background(&aggregator, sample(4), origin + 4) == nil)
        aggregator.enterForeground(sample(500))
        let record = try #require(background(&aggregator, sample(512), origin + 512))
        #expect(record.number("foreground_ms") == 16_000)
    }

    @Test func aShortForegroundWithAMemoryWarningStillEmits() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0, warnings: 0))
        let record = try #require(background(&aggregator, sample(3, warnings: 1), origin + 3))
        #expect(record.number("mem_warnings") == 1)
    }

    @Test func backgroundEntryAfterAFullWindowStartsAFreshOne() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0))
        #expect(run(&aggregator, to: 300).count == 1)
        let record = try #require(background(&aggregator, sample(340), origin + 340))
        #expect(record.number("foreground_ms") == 40_000)
    }

    @Test func ticksAndBackgroundOutsideAForegroundDoNothing() {
        var aggregator = ResourceWindowAggregator()
        #expect(tick(&aggregator, sample(30), origin) == nil)
        #expect(background(&aggregator, sample(30), origin) == nil)
        #expect(aggregator.isForeground == false)
    }

    @Test func aSecondEnterForegroundIsIgnored() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(0))
        aggregator.enterForeground(sample(100))
        let record = try #require(background(&aggregator, sample(20), origin + 20))
        #expect(record.number("foreground_ms") == 20_000)
    }

    @Test func aMonotonicGlitchNeverMakesNegativeTime() throws {
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(sample(100))
        _ = tick(&aggregator, sample(50), origin)
        let record = try #require(background(&aggregator, sample(120), origin + 20))
        #expect(record.number("foreground_ms") == 70_000)
    }
}

@MainActor @Suite struct ResourceSamplerTests {
    final class Harness {
        var uptime = 0.0
        var submitted: [TelemetryRecord] = []
        var beats: [Bool] = []
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        var probes = 0
    }

    private func make(_ harness: Harness, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3_600)) }) -> ResourceSampler {
        ResourceSampler(
            probe: { harness.probes += 1; return ResourceSample(uptimeS: harness.uptime, footprintMB: 100) },
            now: { harness.clock },
            submit: { harness.submitted.append($0) },
            heartbeat: { harness.beats.append($0) },
            sleep: sleep
        )
    }

    @Test func theSamplerRunsOnlyBetweenForegroundAndBackground() {
        let harness = Harness()
        let sampler = make(harness)
        #expect(sampler.isSampling == false)
        sampler.tick()
        #expect(harness.probes == 0)
        sampler.foregroundBegan()
        #expect(sampler.isSampling)
        sampler.backgroundBegan()
        #expect(sampler.isSampling == false)
        let probesAtBackground = harness.probes
        sampler.tick()
        #expect(harness.probes == probesAtBackground)
    }

    @Test func foregroundTwiceSamplesOnce() {
        let harness = Harness()
        let sampler = make(harness)
        sampler.foregroundBegan()
        sampler.foregroundBegan()
        #expect(harness.probes == 1)
        sampler.backgroundBegan()
    }

    @Test func tickingEmitsAtFiveMinutesAndBackgroundFlushesTheRest() {
        let harness = Harness()
        let sampler = make(harness)
        sampler.foregroundBegan()
        for _ in 1...10 {
            harness.uptime += 30
            harness.clock += 30
            sampler.tick()
        }
        #expect(harness.submitted.count == 1)
        harness.uptime += 45
        sampler.backgroundBegan()
        #expect(harness.submitted.count == 2)
        #expect(harness.submitted.last?.number("foreground_ms") == 45_000)
    }

    @Test func theSentinelIsToldOnEveryTickAndTransition() {
        let harness = Harness()
        let sampler = make(harness)
        sampler.foregroundBegan()
        harness.uptime = 30
        sampler.tick()
        sampler.backgroundBegan()
        #expect(harness.beats == [true, true, false])
    }

    @Test func theLoopTicksOnItsIntervalAndStopsInTheBackground() async {
        let harness = Harness()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let waits = SleepLog()
        let sampler = make(harness) { duration in
            await waits.record(duration)
            for await _ in gate { return }
            throw CancellationError()
        }
        sampler.foregroundBegan()
        for _ in 0..<3 {
            let before = harness.probes
            harness.uptime += 30
            release.yield()
            var spins = 0
            while harness.probes == before, spins < 10_000 { await Task.yield(); spins += 1 }
            #expect(harness.probes == before + 1)
        }
        #expect(await waits.all.allSatisfy { $0 == ResourceSampler.interval })
        sampler.backgroundBegan()
        let afterBackground = harness.probes
        release.yield()
        for _ in 0..<200 { await Task.yield() }
        #expect(harness.probes == afterBackground)
        #expect(sampler.isSampling == false)
    }
}

actor SleepLog {
    private(set) var all: [Duration] = []
    func record(_ duration: Duration) { all.append(duration) }
}
