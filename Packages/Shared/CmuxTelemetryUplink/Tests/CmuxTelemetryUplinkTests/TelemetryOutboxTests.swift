import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct TelemetryOutboxTests {
    private let encoder = TelemetryWire.encoder()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func filler(_ index: Int, bytes: Int = 0) -> TelemetryRecord {
        record(.linkEvent, fields: ["name": .code("n\(index)"), "pad": .code(String(repeating: "x", count: bytes))])
    }

    @Test func capDropsTheOldestFirst() {
        var outbox = TelemetryOutbox()
        let records = (0..<6_000).map { filler($0, bytes: 100) }
        outbox.append(records, at: start, encoder: encoder)
        #expect(outbox.bytes <= TelemetryOutbox.maxBytes)
        #expect(outbox.count < records.count)
        // What stayed is the newest run, in order.
        #expect(outbox.entries.last?.record.id == records.last?.id)
        let kept = outbox.entries.map(\.record.id)
        #expect(kept == records.suffix(kept.count).map(\.id))
    }

    @Test func recordsOlderThanSevenDaysAreDropped() {
        var outbox = TelemetryOutbox()
        outbox.append([filler(1)], at: start, encoder: encoder)
        outbox.append([filler(2)], at: start.addingTimeInterval(6 * 86_400), encoder: encoder)
        outbox.expire(now: start.addingTimeInterval(7 * 86_400 + 1))
        #expect(outbox.count == 1)
        #expect(outbox.entries.first?.record.fields["name"] == .code("n2"))
        outbox.expire(now: start.addingTimeInterval(14 * 86_400))
        #expect(outbox.isEmpty)
        #expect(outbox.bytes == 0)
    }

    @Test func aBatchHoldsAtMostOneHundredRecords() throws {
        var outbox = TelemetryOutbox()
        outbox.append((0..<250).map { filler($0) }, at: start, encoder: encoder)
        let batch = outbox.nextBatch(envelopeBytes: 600)
        #expect(batch.count == 100)
        #expect(batch.first?.id == outbox.entries.first?.record.id)
    }

    @Test func aBatchBodyIsAtMostSixtyFourKilobytes() throws {
        var outbox = TelemetryOutbox()
        outbox.append((0..<40).map { filler($0, bytes: 5_000) }, at: start, encoder: encoder)
        let client = Rig.client()
        let batch = outbox.nextBatch(envelopeBytes: 600)
        #expect(batch.count > 1 && batch.count < 40)
        let body = try encoder.encode(TelemetryWire.Body(client: client, records: batch))
        #expect(body.count <= TelemetryOutbox.maxBatchBytes)
    }

    @Test func aRecordTooBigForABatchIsDroppedAtTheDoor() {
        var outbox = TelemetryOutbox()
        outbox.append([filler(1, bytes: 40_000), filler(2)], at: start, encoder: encoder)
        #expect(outbox.count == 1)
    }

    @Test func backoffWalksFiveThirtyTwoMinutesTenMinutesThirtyMinutes() {
        var outbox = TelemetryOutbox()
        let waits = (0..<7).map { _ -> TimeInterval in
            outbox.failed(at: start)
            return outbox.notBefore!.timeIntervalSince(start)
        }
        #expect(waits == [5, 30, 120, 600, 1800, 1800, 1800])
        outbox.succeeded()
        #expect(outbox.notBefore == nil && outbox.tries == 0)
    }

    @Test func fileRoundTripKeepsRecordsAndQueueTimes() throws {
        var outbox = TelemetryOutbox()
        outbox.append([filler(1)], at: start, encoder: encoder)
        outbox.append([filler(2)], at: start.addingTimeInterval(60), encoder: encoder)
        let data = try #require(outbox.encoded(encoder: encoder))
        let back = TelemetryOutbox.decode(data, now: start.addingTimeInterval(120), encoder: encoder, decoder: TelemetryWire.decoder())
        #expect(back.entries.map(\.record) == outbox.entries.map(\.record))
        #expect(back.entries.map(\.queuedAt) == outbox.entries.map(\.queuedAt))
        #expect(TelemetryOutbox.decode(Data("garbage".utf8), now: start, encoder: encoder, decoder: TelemetryWire.decoder()).isEmpty)
    }

    @Test func recordWireShapeMatchesTheDocument() throws {
        var histogram = LogHistogram()
        histogram.record(12)
        let sample = TelemetryRecord(kind: .connectionWindow, at: start, windowMs: 900_000, fields: [
            "up_ms": .number(812_000), "transport": .code("wireguard"), "ttu_ms": .histogram(histogram), "mac_asleep": .flag(false),
        ])
        let json = try #require(try JSONSerialization.jsonObject(with: encoder.encode(sample)) as? [String: Any])
        #expect(Set(json.keys) == ["id", "kind", "at", "window_ms", "fields"])
        #expect(json["kind"] as? String == "connection_window")
        #expect(json["at"] as? String == "2027-01-15T08:00:00.000Z")
        let fields = try #require(json["fields"] as? [String: Any])
        #expect(fields["up_ms"] as? Double == 812_000)
        #expect((fields["transport"] as? [String: Any])?["code"] as? String == "wireguard")
        #expect(((fields["ttu_ms"] as? [String: Any])?["histogram"] as? [String: Any])?["version"] as? Int == 1)
    }
}
