import Darwin
import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct LatencyRecorderTests {
    let time = ScriptedClock()
    let sink = Sink()
    let clock: ForegroundClock
    let recorder: LatencyRecorder

    init() {
        clock = time.foregroundClock()
        recorder = LatencyRecorder(clock: clock, submit: sink.submit)
    }

    private func minutes(_ value: Double) { time.advance(value * 60) }

    @Test func eachKeyGetsItsOwnHistogram() throws {
        recorder.record(surface: .dial, op: "signaling", ms: 40, context: .init(transport: .webrtc))
        recorder.record(surface: .dial, op: "signaling", ms: 300, context: .init(transport: .webrtc))
        recorder.record(surface: .dial, op: "signaling", ms: 60, context: .init(transport: .wireguard))
        recorder.record(surface: .dial, op: "ice", ms: 9, context: .init(transport: .webrtc))
        recorder.record(surface: .linkRTT, op: "probe", ms: 31)
        recorder.flush()

        let records = sink.records
        #expect(records.count == 4)
        let webrtcSignaling = try #require(records.first { $0.code("op") == "signaling" && $0.code("transport") == "webrtc" })
        let histogram = try #require(webrtcSignaling.histogram("latency_ms"))
        #expect(histogram.count == 2)
        #expect(histogram.quantile(0.5) == 50)
        #expect(histogram.max == 300)
        #expect(webrtcSignaling.number("count") == 2)
        #expect(records.allSatisfy { $0.kind == .latencyWindow })
        #expect(Set(records.compactMap { $0.code("surface") }) == ["dial", "link_rtt"])
    }

    @Test func outcomesAreCountedAndOnlyOkEntersTheHistogram() throws {
        recorder.record(surface: .rpc, op: "list", ms: 12, outcome: .ok)
        recorder.record(surface: .rpc, op: "list", ms: 25, outcome: .ok)
        recorder.record(surface: .rpc, op: "list", ms: 4_000, outcome: .fail)
        recorder.record(surface: .rpc, op: "list", ms: 30_000, outcome: .timeout)
        recorder.record(surface: .rpc, op: "list", ms: 31_000, outcome: .timeout)
        recorder.flush()

        let record = try #require(sink.records.first)
        #expect(record.number("count") == 5)
        #expect(record.number("ok_count") == 2)
        #expect(record.number("fail_count") == 1)
        #expect(record.number("timeout_count") == 2)
        #expect(record.histogram("latency_ms")?.count == 2)
        #expect(record.histogram("latency_ms")?.max == 25)
    }

    @Test func aKeyWithOnlyFailuresIsStillSent() throws {
        recorder.record(surface: .dial, op: "total", ms: 900, outcome: .fail)
        recorder.flush()
        let record = try #require(sink.records.first)
        #expect(record.number("fail_count") == 1)
        #expect(record.histogram("latency_ms")?.isEmpty == true)
    }

    @Test func invalidSamplesAreIgnoredAndAnEmptyRecorderSendsNothing() {
        recorder.record(surface: .dial, op: "x", ms: -1)
        recorder.record(surface: .dial, op: "x", ms: .nan)
        recorder.record(surface: .dial, op: "x", ms: .infinity)
        recorder.flush()
        #expect(sink.records.isEmpty)
    }

    @Test func aWindowClosesAfterFifteenMinutesOfForegroundTime() throws {
        recorder.record(surface: .linkRTT, op: "probe", ms: 30)
        minutes(14)
        recorder.record(surface: .linkRTT, op: "probe", ms: 31)
        #expect(sink.records.isEmpty)
        minutes(1.01)
        recorder.record(surface: .linkRTT, op: "probe", ms: 32)
        let first = try #require(sink.take().first)
        #expect(first.number("count") == 3)
        #expect(first.windowMs.map { (900_000...910_000).contains($0) } == true)

        // The next window starts with the next sample.
        minutes(5)
        recorder.record(surface: .linkRTT, op: "probe", ms: 33)
        #expect(sink.records.isEmpty)
        recorder.flush()
        #expect(try #require(sink.records.first).number("count") == 1)
    }

    @Test func enteringTheBackgroundFlushesAndBackgroundTimeIsNotWindowTime() throws {
        recorder.record(surface: .ttu, op: "usable", ms: 800, context: .init(population: .cold))
        minutes(10)
        clock.enterBackground()
        #expect(sink.records.count == 1)
        #expect(sink.records.first?.windowMs.map { (599_000...601_000).contains($0) } == true)

        // Two hours away, then ten minutes in front: still inside one 15-minute foreground window.
        minutes(120)
        clock.enterForeground()
        minutes(10)
        recorder.record(surface: .ttu, op: "usable", ms: 20, context: .init(population: .foreground))
        #expect(sink.records.count == 1)
    }

    @Test func aSampleThatSpansASuspensionIsDropped() {
        clock.enterBackground()
        minutes(60)
        clock.enterForeground()
        time.advance(2)
        // Began ten minutes ago: before the app came back.
        recorder.record(surface: .dial, op: "total", ms: 600_000)
        // Began a second ago: after it came back.
        recorder.record(surface: .dial, op: "total", ms: 1_000)
        recorder.flush()
        #expect(recorder.droppedSuspendedCount == 1)
        #expect(sink.records.count == 1)
        #expect(sink.records.first?.histogram("latency_ms")?.count == 1)
    }

    @Test func aSampleStartedInFrontAndEndedInTheBackgroundIsDropped() {
        time.advance(5)
        clock.enterBackground()
        // Started 3 s before the app left the front.
        recorder.record(surface: .rpc, op: "list", ms: 3_000)
        #expect(recorder.droppedSuspendedCount == 1)
    }

    @Test func aSampleWhollyInTheBackgroundIsTaggedNotMixed() throws {
        recorder.record(surface: .rpc, op: "list", ms: 10)
        clock.enterBackground()
        _ = sink.take()
        minutes(1)
        recorder.record(surface: .rpc, op: "list", ms: 20)
        time.advance(10)
        clock.enterForeground()
        recorder.record(surface: .rpc, op: "list", ms: 11)
        recorder.flush()

        let records = sink.records
        #expect(records.count == 2)
        let inFront = try #require(records.first { $0.flag("app_foreground") == true })
        let away = try #require(records.first { $0.flag("app_foreground") == false })
        #expect(inFront.histogram("latency_ms")?.count == 1)
        #expect(away.histogram("latency_ms")?.count == 1)
        #expect(inFront.histogram("latency_ms")?.max == 11)
        #expect(away.histogram("latency_ms")?.max == 20)
    }

    @Test func sinceMeasuresOnTheRecordersClock() throws {
        let start = recorder.now()
        time.advance(0.25)
        recorder.record(surface: .dial, op: "ice", since: start)
        recorder.flush()
        let histogram = try #require(sink.records.first?.histogram("latency_ms"))
        #expect(histogram.quantile(0.5) == 500)
    }

    @Test func theCurrentNetworkFillsAMissingOneButNeverReplacesAGivenOne() throws {
        recorder.network = .cellular
        recorder.record(surface: .linkRTT, op: "probe", ms: 40)
        recorder.record(surface: .linkRTT, op: "probe", ms: 40, context: .init(network: .wifi))
        recorder.flush()
        let networks = Set(sink.records.compactMap { $0.code("network") })
        #expect(networks == ["cellular", "wifi"])
    }

    @Test func opsThatAreNotOneWordAreSentAsOther() throws {
        recorder.record(surface: .rpc, op: "list /Users/someone/secret", ms: 3)
        recorder.flush()
        #expect(sink.records.first?.code("op") == "other")
    }

    @Test func everyEmittedKeyAndCodeIsInTheCatalog() throws {
        let catalog = try Catalog.load("latency_window")
        for surface in LatencyRecorder.Surface.allCases {
            for transport in LatencyRecorder.Transport.allCases {
                recorder.record(surface: surface, op: "step", ms: 5, outcome: .ok,
                                context: .init(transport: transport, path: .turnTLS, network: .wifi, population: .reconnect, streamKind: .gui))
            }
        }
        for path in LatencyRecorder.Path.allCases {
            recorder.record(surface: .dial, op: "step", ms: 5, context: .init(path: path))
        }
        for network in LatencyRecorder.Network.allCases {
            recorder.record(surface: .dial, op: "step", ms: 5, context: .init(network: network))
        }
        for population in LatencyRecorder.Population.allCases {
            recorder.record(surface: .ttu, op: "usable", ms: 5, context: .init(population: population))
        }
        recorder.flush()
        #expect(sink.records.count > 20)
        for record in sink.records {
            #expect(catalog.violations(record).isEmpty, "\(catalog.violations(record))")
        }
        // The surface vocabulary is the catalog's, no more and no less.
        let surfaces = Set(try #require(catalog.fields["surface"]?.values))
        #expect(Set(LatencyRecorder.Surface.allCases.map(\.rawValue)) == surfaces)
        #expect(Set(LatencyRecorder.Transport.allCases.map(\.rawValue)) == Set(try #require(catalog.fields["transport"]?.values)))
        #expect(Set(LatencyRecorder.Path.allCases.map(\.rawValue)) == Set(try #require(catalog.fields["path"]?.values)))
        #expect(Set(LatencyRecorder.Network.allCases.map(\.rawValue)) == Set(try #require(catalog.fields["network"]?.values)))
        #expect(Set(LatencyRecorder.Population.allCases.map(\.rawValue)) == Set(try #require(catalog.fields["population"]?.values)))
        #expect(Set(LatencyRecorder.StreamKind.allCases.map(\.rawValue)) == Set(try #require(catalog.fields["stream_kind"]?.values)))
    }

    /// Recording must not allocate once a key exists: the malloc zone's live block count after
    /// 200,000 samples is within a few hundred of before (other test threads add noise), where one
    /// block per call would add 200,000.
    @Test func recordDoesNotAllocatePerCallAfterWarmup() {
        let context = LatencyRecorder.Context(transport: .wireguard, path: .direct, network: .wifi)
        for _ in 0..<100 { recorder.record(surface: .linkRTT, op: "probe", ms: 12, context: context) }
        let before = Self.liveBlocks()
        for index in 0..<200_000 {
            recorder.record(surface: .linkRTT, op: "probe", ms: Double(index % 700), context: context)
        }
        let after = Self.liveBlocks()
        #expect(after - before < 5_000, "blocks grew by \(after - before)")
    }

    static func liveBlocks() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.blocks_in_use)
    }
}
