import CmuxNextCompat

/// Named counters any code in the app bumps with one relaxed atomic, drained into each `perf.counters` window as
/// `named` (Leo, 2026-11-30: "also my computer is lagging lik shit"). Each lag source the lag-0530 lanes chase has
/// a slot whose id, unit and kind are fixed here, so a lane fills values and never changes the schema. The daemon
/// keeps its own (`cmux-tui/crates/acpmux/src/perf_slots.rs`, `gauges.perfSlots` in `daemon status`).
///
/// ```swift
/// PerfSlots.shared.sidebarReplyMicros.add(elapsedMicros)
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

        /// Adds `n` (a count or a sum), saturating. One relaxed atomic loop.
        public func add(_ n: UInt64 = 1) {
            var current = value.load(ordering: .relaxed)
            while true {
                let (sum, overflow) = current.addingReportingOverflow(n)
                let swap = value.compareExchange(expected: current, desired: overflow ? .max : sum, ordering: .relaxed)
                if swap.exchanged { return }
                current = swap.original
            }
        }

        /// Raises a max slot to `n` for this window.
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

    public static let shared = PerfSlots()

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
}
