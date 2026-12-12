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
        let everyCounter = LatencyRecorder.Counters(bytes: 1, timeoutCount: 1, freezeCount: 1, freezeMs: 1, droppedFrames: 1,
                                                    decodedFpsP50: 30, bitrateKbpsP50: 1_000, inputCount: 1, outputCount: 1,
                                                    droppedBytes: 1, maxQueueBytes: 1)
        recorder.record(surface: .streamQuality, op: "gui", context: .init(streamKind: .gui), counters: everyCounter)
        recorder.record(surface: .terminalEcho, op: "keystroke", ms: 20)
        recorder.record(surface: .terminalEcho, op: "keystroke", counters: everyCounter)
        let everyLinkCount = LatencyRecorder.LinkQuality(probeCount: 1, probeLateCount: 1, probeLaneCount: 1, repairOnCount: 1,
                                                        repairRebuiltCount: 1, heldMs: 1, heldBytes: 1, peakUpBytes: 1, peakDownBytes: 1,
                                                        dropCount: 1, dropBusyCount: 1, dropProbeCount: 1)
        recorder.record(surface: .linkQuality, op: "link", context: .init(transport: .wireguard, path: .relay),
                        counters: .init(link: everyLinkCount))
        recorder.flush()
        #expect(sink.records.count > 20)
        let link = try #require(sink.records.first { $0.code("surface") == "link_quality" && $0.number("probe_count") != nil })
        #expect(Set(link.fields.keys).isSuperset(of: everyLinkCount.fields.map(\.0)), "every link count has a key")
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

    // MARK: Counters beside the histogram

    @Test func countersAddUpKeepTheNewestP50AndTheLargestMaximum() throws {
        let context = LatencyRecorder.Context(streamKind: .browser)
        recorder.record(surface: .streamQuality, op: "browser", context: context,
                        counters: .init(freezeCount: 1, freezeMs: 400, droppedFrames: 2, decodedFpsP50: 30, bitrateKbpsP50: 900, maxQueueBytes: 10))
        recorder.record(surface: .streamQuality, op: "browser", context: context,
                        counters: .init(freezeCount: 2, freezeMs: 100, droppedFrames: 3, decodedFpsP50: 60, bitrateKbpsP50: 1_200, maxQueueBytes: 4))
        recorder.flush()
        let record = try #require(sink.records.first)
        #expect(sink.records.count == 1)
        #expect(record.code("surface") == "stream_quality")
        #expect(record.code("stream_kind") == "browser")
        #expect(record.number("freeze_count") == 3)
        #expect(record.number("freeze_ms") == 500)
        #expect(record.number("dropped_frames") == 5)
        #expect(record.number("decoded_fps_p50") == 60)
        #expect(record.number("bitrate_kbps_p50") == 1_200)
        #expect(record.number("max_queue_bytes") == 10)
        // Counters alone are not samples: no histogram, no counts.
        #expect(record.histogram("latency_ms") == nil)
        #expect(record.number("count") == nil)
    }

    @Test func countersShareTheWindowOfTheSamplesAndTimeoutsWithoutDurationsCount() throws {
        recorder.record(surface: .terminalEcho, op: "keystroke", ms: 30)
        recorder.record(surface: .terminalEcho, op: "keystroke", ms: 50)
        recorder.record(surface: .terminalEcho, op: "keystroke", counters: .init(timeoutCount: 2, inputCount: 5, outputCount: 4))
        recorder.record(surface: .upload, op: "attachment", ms: 800)
        recorder.record(surface: .upload, op: "attachment", counters: .init(bytes: 2_000))
        recorder.flush()
        let echo = try #require(sink.records.first { $0.code("surface") == "terminal_echo" })
        #expect(echo.number("count") == 4)
        #expect(echo.number("ok_count") == 2)
        #expect(echo.number("timeout_count") == 2)
        #expect(echo.number("input_count") == 5)
        #expect(echo.histogram("latency_ms")?.count == 2)
        let upload = try #require(sink.records.first { $0.code("surface") == "upload" })
        #expect(upload.number("bytes") == 2_000)
        #expect(upload.number("count") == 1)
    }

    @Test func aLinksCountsAddUpKeepTheLargestPeakAndStayWithinTheCatalogsMaximum() throws {
        let catalog = try Catalog.load("latency_window")
        let context = LatencyRecorder.Context(transport: .wireguard, path: .turn)
        recorder.record(surface: .linkQuality, op: "link", context: context,
                        counters: .init(link: .init(probeCount: 4, probeLateCount: 1, heldMs: 900, heldBytes: 4_096, peakUpBytes: 70_000, peakDownBytes: 9)))
        recorder.record(surface: .linkQuality, op: "link", context: context,
                        counters: .init(link: .init(probeCount: 2, heldMs: 100, heldBytes: 1_024, peakUpBytes: 50_000, peakDownBytes: 80_000, dropCount: 1)))
        // Another path is another record.
        recorder.record(surface: .linkQuality, op: "link", context: .init(transport: .wireguard, path: .direct),
                        counters: .init(link: .init(probeCount: .infinity, heldMs: 1e12, heldBytes: 1e18, dropBusyCount: 2e9)))
        recorder.flush()
        #expect(sink.records.count == 2)
        let turn = try #require(sink.records.first { $0.code("path") == "turn" })
        #expect(turn.number("probe_count") == 6)
        #expect(turn.number("probe_late_count") == 1)
        #expect(turn.number("held_ms") == 1_000)
        #expect(turn.number("held_bytes") == 5_120)
        #expect(turn.number("peak_up_bytes") == 70_000)
        #expect(turn.number("peak_down_bytes") == 80_000)
        #expect(turn.number("drop_count") == 1)
        // Zero says nothing, so it is not sent; counts alone are not samples.
        #expect(turn.number("probe_lane_count") == nil)
        #expect(turn.number("repair_on_count") == nil)
        #expect(turn.number("count") == nil)
        #expect(turn.histogram("latency_ms") == nil)
        let direct = try #require(sink.records.first { $0.code("path") == "direct" })
        #expect(direct.number("probe_count") == 1_000_000)
        #expect(direct.number("held_ms") == 86_400_000)
        #expect(direct.number("held_bytes") == 1_000_000_000_000)
        #expect(direct.number("drop_busy_count") == 1_000_000)
        for record in sink.records { #expect(catalog.violations(record).isEmpty, "\(catalog.violations(record))") }
        // The clamps are the catalog's own numbers.
        struct Maxima: Decodable { struct Field: Decodable { var max: Double? }; var fields: [String: Field] }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let maxima = try JSONDecoder().decode(Maxima.self, from: Data(contentsOf: url.appending(path: "cmux-next-ios/contract/telemetry/latency_window.json"))).fields
        #expect(maxima["probe_count"]?.max == LatencyRecorder.LinkQuality.maxCount)
        #expect(maxima["held_ms"]?.max == LatencyRecorder.LinkQuality.maxMs)
        #expect(maxima["held_bytes"]?.max == LatencyRecorder.LinkQuality.maxBytes)
        for (key, _) in LatencyRecorder.LinkQuality().fields { #expect(maxima[key]?.max != nil, "\(key) has a max in the catalog") }
    }

    @Test func aLinksCountsAreNotRecordedWhileInTheBackground() {
        clock.enterBackground()
        recorder.record(surface: .linkQuality, op: "link", counters: .init(link: .init(probeCount: 3, dropCount: 1)))
        recorder.flush()
        #expect(sink.records.isEmpty)
    }

    @Test func decodedFpsIsCappedAtTheCatalogsMaximum() throws {
        recorder.record(surface: .streamQuality, op: "gui", counters: .init(decodedFpsP50: 500))
        recorder.flush()
        #expect(sink.records.first?.number("decoded_fps_p50") == 240)
    }

    @Test func countersAreNotRecordedWhileInTheBackground() {
        clock.enterBackground()
        recorder.record(surface: .upload, op: "attachment", counters: .init(bytes: 10))
        recorder.flush()
        #expect(sink.records.isEmpty)
    }

    // MARK: A duration that is meaningful across a suspension

    @Test func aWallClockDurationAcrossASuspensionIsKeptAndTaggedWithTheStateNow() throws {
        time.advance(10)
        clock.enterBackground()
        time.advance(60)
        clock.enterForeground()
        // The ordinary path drops it: it began before the app last came to the front.
        recorder.record(surface: .pushOpen, op: "notification", ms: 45_000)
        #expect(recorder.droppedSuspendedCount == 1)
        recorder.recordAcrossSuspension(surface: .pushOpen, op: "notification", ms: 45_000)
        #expect(recorder.droppedSuspendedCount == 1)
        recorder.flush()
        let record = try #require(sink.records.first)
        #expect(record.flag("app_foreground") == true)
        #expect(record.histogram("latency_ms")?.max == 45_000)
    }

    @Test func aWallClockDurationEndingInTheBackgroundIsTaggedNotForeground() throws {
        time.advance(10)
        clock.enterBackground()
        recorder.recordAcrossSuspension(surface: .pushOpen, op: "notification", ms: 30_000)
        recorder.flush()
        #expect(sink.records.first?.flag("app_foreground") == false)
    }

    /// Recording must not allocate once a key exists: one block per call would add 200,000 to the
    /// malloc zone's live block count over 200,000 samples. The count is the whole process's, and
    /// Swift Testing runs the other suites on other threads meanwhile: they added 6,551 blocks on a
    /// fleet Mac (cmux31, 2026-12-09), so the bound is a tenth of one per call, not a few thousand.
    @Test func recordDoesNotAllocatePerCallAfterWarmup() {
        let context = LatencyRecorder.Context(transport: .wireguard, path: .direct, network: .wifi)
        for _ in 0..<100 { recorder.record(surface: .linkRTT, op: "probe", ms: 12, context: context) }
        let before = Self.liveBlocks()
        for index in 0..<200_000 {
            recorder.record(surface: .linkRTT, op: "probe", ms: Double(index % 700), context: context)
        }
        let after = Self.liveBlocks()
        #expect(after - before < 20_000, "blocks grew by \(after - before)")
    }

    static func liveBlocks() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.blocks_in_use)
    }
}
