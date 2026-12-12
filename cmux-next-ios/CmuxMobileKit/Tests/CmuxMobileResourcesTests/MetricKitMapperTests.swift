import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileResources

@Suite struct MetricKitMapperTests {
    @Test func everyFieldMapsToItsCatalogKey() throws {
        let records = MetricKitMapper.records(for: Fixtures.fullSnapshot)
        let daily = try #require(records.first { $0.kind == .metricKitDaily })
        #expect(daily.at == Fixtures.end)
        #expect(daily.windowMs == 86_400_000)
        #expect(daily.number("cpu_time_s") == 412.35)
        #expect(daily.number("disk_writes_mb") == 83.13)
        #expect(daily.number("peak_memory_mb") == 612.5)
        #expect(daily.number("avg_suspended_memory_mb") == 96.04)
        #expect(daily.number("hitch_ratio_ms_per_s") == 3.46)
        #expect(daily.number("cellular_up_mb") == 1.5)
        #expect(daily.number("cellular_down_mb") == 12.25)
        #expect(daily.number("wifi_up_mb") == 20)
        #expect(daily.number("wifi_down_mb") == 150.75)
        #expect(daily.number("foreground_s") == 5400)
        #expect(daily.number("background_s") == 121)
        #expect(daily.number("cpu_exceptions") == 2)
        #expect(daily.number("disk_write_exceptions") == 1)
        guard case .histogram(let launch) = daily.fields["launch_ms"], case .histogram(let hang) = daily.fields["hang_ms"] else {
            Issue.record("launch_ms and hang_ms are histograms")
            return
        }
        #expect(launch.count == 6)
        #expect(launch.quantile(0.5) == 100)
        #expect(launch.max == 900)
        #expect(hang.count == 4)
        #expect(hang.max == 250)
    }

    @Test func dailyExitCountsSumForegroundAndBackgroundByReason() throws {
        let daily = try #require(MetricKitMapper.records(for: Fixtures.fullSnapshot).first { $0.kind == .metricKitDaily })
        #expect(daily.number("exits_normal") == 27)
        #expect(daily.number("exits_watchdog") == 1)
        #expect(daily.number("exits_memory_limit") == 1)
        #expect(daily.number("exits_jetsam") == 5)
        #expect(daily.number("exits_bad_access") == 0)
        #expect(daily.number("exits_abnormal") == 2)
        #expect(daily.number("exits_illegal_instruction") == 0)
        #expect(daily.number("exits_background_timeout") == 2)
        #expect(daily.number("exits_cpu_limit") == 1)
        #expect(daily.number("exits_locked_file") == 1)
    }

    @Test func eachExitReasonThatHappenedIsItsOwnAppExit() {
        let exits = MetricKitMapper.records(for: Fixtures.fullSnapshot).filter { $0.kind == .appExit }
        let seen = Set(exits.map { "\($0.code("reason") ?? "?"):\($0.flag("was_foreground") == true ? "fg" : "bg"):\(Int($0.number("count") ?? -1))" })
        #expect(seen == [
            "memory_limit:fg:1", "abnormal:fg:2", "watchdog:fg:1",
            "cpu_limit:bg:1", "jetsam:bg:5", "locked_file:bg:1", "background_timeout:bg:2",
        ])
        #expect(exits.allSatisfy { $0.code("source") == "metrickit" && $0.at == Fixtures.end && $0.windowMs == 86_400_000 })
        // Normal exits are in the daily counts, not records of their own.
        #expect(!exits.contains { $0.code("reason") == "clean" })
    }

    @Test func missingFieldsAreLeftOutNotZeroed() throws {
        let snapshot = MetricKitSnapshot(source: .metrics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end, cpuTimeS: 10)
        let records = MetricKitMapper.records(for: snapshot)
        #expect(records.count == 1)
        let daily = try #require(records.first)
        #expect(Set(daily.fields.keys) == ["cpu_time_s"])
    }

    @Test func emptyPayloadYieldsNoRecords() {
        let snapshot = MetricKitSnapshot(source: .metrics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end)
        #expect(MetricKitMapper.records(for: snapshot).isEmpty)
    }

    @Test func nonsenseNumbersAndEmptyHistogramsAreDropped() {
        let snapshot = MetricKitSnapshot(
            source: .metrics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end,
            cpuTimeS: .nan, diskWritesMB: -4, peakMemoryMB: .infinity,
            launchMs: [MetricKitHistogramBucket(startMs: 0, endMs: 100, count: 0)]
        )
        #expect(MetricKitMapper.records(for: snapshot).isEmpty)
    }

    @Test func diagnosticPayloadCarriesOnlyTheExceptionCounts() throws {
        let snapshot = MetricKitSnapshot(source: .diagnostics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end, cpuExceptions: 3, diskWriteExceptions: 0)
        let records = MetricKitMapper.records(for: snapshot)
        let daily = try #require(records.first)
        #expect(records.count == 1)
        #expect(Set(daily.fields.keys) == ["cpu_exceptions"])
        #expect(daily.number("cpu_exceptions") == 3)
    }

    @Test func infiniteBucketUsesItsStart() throws {
        let histogram = try #require(MetricKitMapper.histogram([MetricKitHistogramBucket(startMs: 40_000, endMs: .infinity, count: 2)]))
        #expect(histogram.max == 40_000)
    }

    @Test func aCorruptBucketCountDoesNotSpinTheLoop() throws {
        let histogram = try #require(MetricKitMapper.histogram([MetricKitHistogramBucket(startMs: 0, endMs: 10, count: Int.max)]))
        #expect(histogram.count == MetricKitMapper.bucketCountCap)
    }

    @Test func exitRecordsNeverCarryTextOrStacks() {
        for record in MetricKitMapper.records(for: Fixtures.fullSnapshot) {
            for field in record.fields.values {
                if case .code(let value) = field { #expect(TelemetryRecord.Field.safeCode(value) == .code(value)) }
            }
        }
    }
}

@Suite struct MetricKitIngestTests {
    @Test func aRedeliveredPayloadIsSubmittedOnce() async {
        let uplink = RecordingUplink()
        let ingest = MetricKitIngest(store: MemoryStateStore(), uplink: uplink)
        let first = await ingest.ingest(Fixtures.fullSnapshot)
        let again = await ingest.ingest(Fixtures.fullSnapshot)
        #expect(first == uplink.records.count)
        #expect(first > 1)
        #expect(again == 0)
    }

    @Test func redeliveryAfterARelaunchIsRecognised() async {
        let store = MemoryStateStore()
        let uplink = RecordingUplink()
        await MetricKitIngest(store: store, uplink: uplink).ingest(Fixtures.fullSnapshot)
        let count = uplink.records.count
        let relaunched = MetricKitIngest(store: store, uplink: uplink)
        #expect(await relaunched.ingest(Fixtures.fullSnapshot) == 0)
        #expect(uplink.records.count == count)
    }

    @Test func aMetricAndADiagnosticPayloadOfTheSameRangeAreBothKept() async {
        let uplink = RecordingUplink()
        let ingest = MetricKitIngest(store: MemoryStateStore(), uplink: uplink)
        await ingest.ingest(MetricKitSnapshot(source: .metrics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end, cpuTimeS: 1))
        let diagnostic = await ingest.ingest(MetricKitSnapshot(source: .diagnostics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end, cpuExceptions: 1))
        #expect(diagnostic == 1)
    }

    @Test func aNewRangeIsNotADuplicate() async {
        let uplink = RecordingUplink()
        let ingest = MetricKitIngest(store: MemoryStateStore(), uplink: uplink)
        await ingest.ingest(MetricKitSnapshot(source: .metrics, timeBegin: Fixtures.begin, timeEnd: Fixtures.end, cpuTimeS: 1))
        let next = await ingest.ingest(MetricKitSnapshot(source: .metrics, timeBegin: Fixtures.end, timeEnd: Fixtures.end + 86_400, cpuTimeS: 1))
        #expect(next == 1)
    }

    @Test func onlyTheLastSixtyFourRangesAreRemembered() async {
        let store = MemoryStateStore()
        let ingest = MetricKitIngest(store: store, uplink: RecordingUplink())
        for day in 0..<80 {
            let begin = Fixtures.begin + Double(day) * 86_400
            await ingest.ingest(MetricKitSnapshot(source: .metrics, timeBegin: begin, timeEnd: begin + 86_400, cpuTimeS: 1))
        }
        #expect(store.load([String].self, key: MetricKitIngest.storeKey)?.count == MetricKitIngest.remembered)
    }
}
