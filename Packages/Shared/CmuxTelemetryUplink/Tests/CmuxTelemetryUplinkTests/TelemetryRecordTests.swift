import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct TelemetryRecordTests {
    @Test func recordRoundTripsEveryFieldKind() throws {
        var histogram = LogHistogram()
        histogram.record(3)
        histogram.record(40_000)
        let record = TelemetryRecord(kind: .latencyWindow, at: Date(timeIntervalSince1970: 1_700_000_000), windowMs: 60_000, fields: [
            "surface": .code("terminal"), "count": .number(2), "foreground": .flag(true), "rtt": .histogram(histogram),
        ])
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(TelemetryRecord.self, from: data) == record)
    }

    @Test func safeCodeKeepsWordsAndReplacesText() {
        #expect(TelemetryRecord.Field.safeCode("dial_failed") == .code("dial_failed"))
        #expect(TelemetryRecord.Field.safeCode("could not connect to 10.0.0.2") == .code("other"))
        #expect(TelemetryRecord.Field.safeCode("") == .code("other"))
    }

    @Test func histogramBucketsMergeAndReadQuantiles() {
        var first = LogHistogram()
        for value in [1.0, 4, 4, 90] { first.record(value) }
        var second = LogHistogram()
        second.record(50_000)
        second.record(-1)
        second.record(.nan)
        first.merge(second)
        #expect(first.count == 5)
        #expect(first.quantile(0.5) == 5)
        #expect(first.quantile(1) == 50_000)
        #expect(LogHistogram().quantile(0.5) == nil)
    }

    @Test func uplinkHoldsAtMostTheMemoryLimit() {
        let uplink = TelemetryUplink()
        for _ in 0..<(TelemetryUplink.memoryLimit + 10) { uplink.submit(TelemetryRecord(kind: .launch)) }
        #expect(uplink.drain().count == TelemetryUplink.memoryLimit)
        #expect(uplink.drain().isEmpty)
    }
}
