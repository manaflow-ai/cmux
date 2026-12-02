import CmuxNextCompat
import CmuxNextSettings

/// Named counters any code in the app bumps with one relaxed atomic, drained into each `perf.counters` window as
/// `named` (Leo, 2026-11-30: "also my computer is lagging lik shit"). Each lag source the lag-0530 lanes chase has
/// a slot whose id, unit and kind are fixed here, so a lane fills values and never changes the schema. The daemon
/// keeps its own (`cmux-tui/crates/acpmux/src/perf_slots.rs`, `gauges.perfSlots` in `daemon status`).
///
/// ```swift
/// slots.sidebarReplyMicros.add(elapsedMicros) // `slots`: `MainThreadWatchdog.perf.slots`, injected
/// ```
public final class PerfSlots: Sendable {
    /// How a slot's window value is made: a count or a sum is the window's delta; a max is the largest value
    /// bumped in the window (read and reset at each window's end).
    public enum Kind: String, Sendable { case count, sum, max }

    public final class Slot: Sendable {
        public let id: String
        public let unit: String
        public let kind: Kind
        private let value = Atomic<UInt64>(0)

        init(_ id: String, _ unit: String, _ kind: Kind) {
            self.id = id
            self.unit = unit
            self.kind = kind
        }

        /// Adds `n` (a count or a sum). One relaxed atomic; a u64 of microseconds wraps after 584,000 years.
        public func add(_ n: UInt64 = 1) {
            value.wrappingAdd(n, ordering: .relaxed)
        }

        /// Raises a max slot to `n` for this window. One relaxed atomic.
        public func max(_ n: UInt64) {
            var current = value.load(ordering: .relaxed)
            while n > current {
                let swap = value.compareExchange(expected: current, desired: n, ordering: .relaxed)
                if swap.exchanged { return }
                current = swap.original
            }
        }

        /// The cumulative value (count, sum), or the window's max, reset.
        func read() -> UInt64 {
            kind == .max ? value.exchange(0, ordering: .relaxed) : value.load(ordering: .relaxed)
        }
    }

    /// The app makes one (``PerfCounters/slots``, which the watchdog's counters own) and hands it to the code
    /// that bumps it; a test makes its own.
    public init() {}

    // 4 (lag-app-linetransport): reader threads running, lines decoded and their decode time.
    public let lineReaders = Slot("app.line_transport.readers_max", "threads", .max)
    public let linesDecoded = Slot("app.line_transport.lines", "lines", .count)
    public let lineDecodeMicros = Slot("app.line_transport.decode_us", "us", .sum)
    // 5 (lag-app-hang-recorder): hang episodes written and skipped; the queue's CPU is in `processes`/threads.
    public let hangEpisodesWritten = Slot("app.hang_episodes.written", "count", .count)
    public let hangEpisodesSkipped = Slot("app.hang_episodes.skipped", "count", .count)
    public let hangEpisodeQueueMicros = Slot("app.hang_episodes.queue_us", "us", .sum)
    // 6 (lag-sidebar-reply-cache): SidebarLayout's RustReplyCache.reply per reload, by how it answered.
    public let sidebarReplies = Slot("app.sidebar_reply.reloads", "count", .count)
    public let sidebarReplyMicros = Slot("app.sidebar_reply.us", "us", .sum)
    public let sidebarReplyHashHits = Slot("app.sidebar_reply.hash_hits", "count", .count)
    public let sidebarReplyVersionHits = Slot("app.sidebar_reply.version_hits", "count", .count)

    /// Every slot; ids are the schema: add one, never rename one.
    public var all: [Slot] {
        [lineReaders, linesDecoded, lineDecodeMicros, hangEpisodesWritten, hangEpisodesSkipped, hangEpisodeQueueMicros,
         sidebarReplies, sidebarReplyMicros, sidebarReplyHashHits, sidebarReplyVersionHits]
    }

    /// Each slot's reading for a window edge (resets max slots).
    func read() -> [String: Reading] {
        Dictionary(all.map { ($0.id, Reading(kind: $0.kind, unit: $0.unit, value: $0.read())) }, uniquingKeysWith: { a, _ in a })
    }

    struct Reading: Sendable, Equatable {
        var kind: Kind
        var unit: String
        var value: UInt64
    }

    /// One slot's value for a window (`perf.counters`' `named`).
    public struct Value: Sendable, Equatable {
        public var unit: String
        public var kind: Kind
        public var value: UInt64

        var json: JSONValue {
            ["unit": .string(unit), "kind": .string(kind.rawValue), "value": JSONValue(Int(clamping: value))]
        }
    }

    /// The window between two readings: a count or a sum is the difference (from zero when it went down), a max
    /// the newer reading. Every slot appears, zero included, so a reader sees the schema in each window.
    static func delta(from last: [String: Reading], to now: [String: Reading]) -> [String: Value] {
        var out: [String: Value] = [:]
        for (id, reading) in now {
            let before = last[id]?.value ?? 0
            let value = reading.kind == .max || reading.value < before ? reading.value : reading.value - before
            out.updateValue(Value(unit: reading.unit, kind: reading.kind, value: value), forKey: id)
        }
        return out
    }
}
