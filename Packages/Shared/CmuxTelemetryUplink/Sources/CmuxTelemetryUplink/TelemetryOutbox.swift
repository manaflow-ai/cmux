import Foundation

/// Records waiting to be sent, kept on disk so an app kill or an outage never loses them.
///
/// Pure: the clock, the encoder and the file are the caller's. At most ``maxBytes`` (oldest dropped
/// first), nothing older than ``maxAge``, sent in batches of at most ``maxBatchRecords`` records and
/// ``maxBatchBytes`` bytes of request body. A failed send waits out ``backoff`` (5 s, 30 s, 2 min,
/// 10 min, then 30 min).
struct TelemetryOutbox: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var record: TelemetryRecord
        var queuedAt: Date
        /// The record's size on the wire plus its envelope in the file.
        var size: Int
    }

    static let maxBytes = 1_048_576
    static let maxAge: TimeInterval = 7 * 86_400
    static let maxBatchRecords = 100
    static let maxBatchBytes = 64 * 1024
    /// Per entry on disk beyond the record: `{"queued_at":"…","record":…},`.
    static let entryOverhead = 48
    /// Delays before each retry, in seconds; the last repeats (the incident outbox's).
    static let backoff: [TimeInterval] = [5, 30, 120, 600, 1800]

    private(set) var entries: [Entry] = []
    private(set) var bytes = 0
    /// Failed sends in a row; the next wait is `backoff[tries - 1]`.
    private(set) var tries = 0
    private(set) var notBefore: Date?

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    /// Adds records at the end, dropping the oldest while the outbox is over its cap. A record that
    /// alone would not fit in one batch is dropped (the service would refuse it with a 413).
    mutating func append(_ records: [TelemetryRecord], at date: Date, encoder: JSONEncoder) {
        for record in records {
            guard let data = try? encoder.encode(record), data.count <= Self.maxBatchBytes / 2 else { continue }
            add(Entry(record: record, queuedAt: date, size: data.count + Self.entryOverhead))
        }
        trim()
    }

    mutating func add(_ entry: Entry) {
        entries.append(entry)
        bytes += entry.size
    }

    /// Drops the oldest entries until the outbox fits its cap.
    mutating func trim() {
        var drop = 0
        var total = bytes
        while total > Self.maxBytes, drop < entries.count {
            total -= entries[drop].size
            drop += 1
        }
        if drop > 0 { remove(count: drop) }
    }

    /// Drops what was queued more than ``maxAge`` ago.
    mutating func expire(now: Date) {
        guard entries.contains(where: { now.timeIntervalSince($0.queuedAt) > Self.maxAge }) else { return }
        entries.removeAll { now.timeIntervalSince($0.queuedAt) > Self.maxAge }
        bytes = entries.reduce(0) { $0 + $1.size }
    }

    private mutating func remove(count: Int) {
        for entry in entries.prefix(count) { bytes -= entry.size }
        entries.removeFirst(count)
    }

    mutating func removeAll() {
        entries = []
        bytes = 0
        tries = 0
        notBefore = nil
    }

    /// Drops every record of one kind (the session timeline turned off: nothing of it stays to be sent).
    mutating func remove(kind: TelemetryRecord.Kind) {
        entries.removeAll { $0.record.kind == kind }
        bytes = entries.reduce(0) { $0 + $1.size }
    }

    /// Drops the entries with these ids (a sent or refused batch), wherever they now are.
    mutating func remove(ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.record.id) }
        bytes = entries.reduce(0) { $0 + $1.size }
    }

    /// The oldest records that fit one request: at most ``maxBatchRecords`` and, with `overhead`
    /// bytes of envelope (the `client` block), ``maxBatchBytes``.
    func nextBatch(envelopeBytes overhead: Int) -> [TelemetryRecord] {
        var batch: [TelemetryRecord] = []
        var total = overhead
        for entry in entries {
            let size = entry.size - Self.entryOverhead + 1
            if batch.count == Self.maxBatchRecords || total + size > Self.maxBatchBytes { break }
            batch.append(entry.record)
            total += size
        }
        return batch
    }

    /// A send failed: wait the next backoff step.
    mutating func failed(at date: Date) {
        tries += 1
        notBefore = date.addingTimeInterval(Self.backoff[min(tries - 1, Self.backoff.count - 1)])
    }

    /// A send went through (or was refused for good): the backoff starts over.
    mutating func succeeded() {
        tries = 0
        notBefore = nil
    }

    /// A new launch tries at once: the wait was the last launch's.
    mutating func resetBackoff() {
        tries = 0
        notBefore = nil
    }

    // MARK: File

    private struct Stored: Codable {
        struct Item: Codable {
            var queuedAt: Date
            var record: TelemetryRecord
            enum CodingKeys: String, CodingKey { case queuedAt = "queued_at", record }
        }
        var version = 1
        var entries: [Item]
    }

    func encoded(encoder: JSONEncoder) -> Data? {
        try? encoder.encode(Stored(entries: entries.map { Stored.Item(queuedAt: $0.queuedAt, record: $0.record) }))
    }

    /// An outbox read back from its file; what does not decode is dropped (an older or damaged file).
    static func decode(_ data: Data, now: Date, encoder: JSONEncoder, decoder: JSONDecoder) -> TelemetryOutbox {
        var outbox = TelemetryOutbox()
        guard let stored = try? decoder.decode(Stored.self, from: data), stored.version == 1 else { return outbox }
        for item in stored.entries { outbox.append([item.record], at: item.queuedAt, encoder: encoder) }
        outbox.expire(now: now)
        return outbox
    }
}
