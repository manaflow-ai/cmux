import Foundation

/// How the phone's content caches answer: per store, reads that hit (memory or disk), reads that
/// missed and why, writes made and writes dropped, and time-to-first-content (TTFC): how long a
/// screen's first-content read took, from the open mark (`markOpen`) when one was set, else from
/// the read's start. Leo, 2026-11-30: "it doesnt load the necessary recent stuff nor serve properly
/// cached stuff fast enough". Cumulative for the process; `snapshot()` is the `ios-cache/v1` record
/// a bench writes (`CMUX_CACHE_METRICS_OUT`) and NOW reads.
///
/// Counting is one lock and a few integer adds per read, never I/O.
public final class CacheMetrics: @unchecked Sendable {
    public static let shared = CacheMetrics()
    public static let schema = "ios-cache/v1"

    public enum Store: String, CaseIterable, Codable, Sendable {
        case agentTranscript = "agent_transcript"
        case terminalFrame = "terminal_frame"
        case lastKnownList = "last_known_list"
        case liveSnapshot = "live_snapshot"
    }

    public enum Tier: String, Codable, Sendable { case memory, disk }

    /// Why a read found nothing to draw.
    public enum Miss: String, Codable, Sendable {
        /// Nothing was ever kept for the key.
        case absent
        /// A file is there but does not decode, is another format or another head's.
        case unreadable
        /// Protected data not readable yet (before first unlock), or an I/O error.
        case ioError = "io_error"
        /// Known empty this run (a cached negative).
        case knownAbsent = "known_absent"
    }

    public struct StoreCounts: Codable, Equatable, Sendable {
        public var hitsMemory = 0
        public var hitsDisk = 0
        public var misses: [String: Int] = [:]
        public var writes = 0
        public var writesDropped = 0
        public var hitRate: Double? {
            let hits = hitsMemory + hitsDisk, total = hits + misses.values.reduce(0, +)
            return total == 0 ? nil : Double(hits) / Double(total)
        }

        enum CodingKeys: String, CodingKey {
            case hitsMemory = "hits_memory", hitsDisk = "hits_disk", misses, writes, writesDropped = "writes_dropped"
        }
    }

    public struct TTFC: Codable, Equatable, Sendable {
        public var samples = 0
        public var fromCache = 0
        public var p50Ms: Double?
        public var p95Ms: Double?
        public var maxMs: Double?

        enum CodingKeys: String, CodingKey {
            case samples, fromCache = "from_cache", p50Ms = "p50_ms", p95Ms = "p95_ms", maxMs = "max_ms"
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public var schema = CacheMetrics.schema
        public var stores: [String: StoreCounts]
        public var hitRate: [String: Double]
        public var ttfc: [String: TTFC]

        enum CodingKeys: String, CodingKey { case schema, stores, hitRate = "hit_rate", ttfc }
    }

    /// TTFC samples kept per surface (newest).
    static let sampleLimit = 512

    private let lock = NSLock()
    private var counts: [Store: StoreCounts] = [:]
    private var opens: [String: UInt64] = [:]
    private var samples: [String: [Double]] = [:]
    private var cachedFirst: [String: Int] = [:]

    public init() {}

    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    public func hit(_ store: Store, _ tier: Tier) {
        lock.withLock {
            switch tier {
            case .memory: counts[store, default: .init()].hitsMemory += 1
            case .disk: counts[store, default: .init()].hitsDisk += 1
            }
        }
    }

    public func miss(_ store: Store, _ why: Miss) {
        lock.withLock { counts[store, default: .init()].misses[why.rawValue, default: 0] += 1 }
    }

    public func wrote(_ store: Store) {
        lock.withLock { counts[store, default: .init()].writes += 1 }
    }

    /// A write that never reached the disk (a stale frame, an encode or I/O failure).
    public func writeDropped(_ store: Store) {
        lock.withLock { counts[store, default: .init()].writesDropped += 1 }
    }

    /// The user opened `surface` now (a launch, a chat, a terminal, a reconnect): its next
    /// `firstContent` measures from here.
    public func markOpen(_ surface: String, at time: UInt64 = CacheMetrics.now()) {
        lock.withLock { opens[surface] = time }
    }

    /// `surface` drew its first content (`cached`: from a cache, not the network). Measures from
    /// its open mark, else from `readStarted`; the mark is used once.
    public func firstContent(_ surface: String, readStarted: UInt64, cached: Bool, at time: UInt64 = CacheMetrics.now()) {
        lock.withLock {
            let start = opens.removeValue(forKey: surface) ?? readStarted
            let ms = Double(time &- min(start, time)) / 1_000_000
            var list = samples[surface, default: []]
            list.append(ms)
            if list.count > Self.sampleLimit { list.removeFirst(list.count - Self.sampleLimit) }
            samples[surface] = list
            if cached { cachedFirst[surface, default: 0] += 1 }
        }
    }

    public func counts(_ store: Store) -> StoreCounts { lock.withLock { counts[store] ?? .init() } }

    public func snapshot() -> Snapshot {
        lock.withLock {
            var stores: [String: StoreCounts] = [:]
            var rates: [String: Double] = [:]
            for store in Store.allCases {
                let c = counts[store] ?? .init()
                stores[store.rawValue] = c
                if let rate = c.hitRate { rates[store.rawValue] = rate }
            }
            var ttfc: [String: TTFC] = [:]
            for (surface, list) in samples {
                let sorted = list.sorted()
                ttfc[surface] = TTFC(samples: sorted.count, fromCache: cachedFirst[surface] ?? 0,
                                     p50Ms: Self.percentile(sorted, 0.5), p95Ms: Self.percentile(sorted, 0.95), maxMs: sorted.last)
            }
            return Snapshot(stores: stores, hitRate: rates, ttfc: ttfc)
        }
    }

    /// The `ios-cache/v1` record as one JSON object.
    public func json() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(snapshot())) ?? Data("{}".utf8)
    }

    /// Writes `json()` to `CMUX_CACHE_METRICS_OUT` when set (benches, the reconnect harness).
    @discardableResult
    public func writeIfRequested(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let path = environment["CMUX_CACHE_METRICS_OUT"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return (try? json().write(to: url, options: .atomic)) == nil ? nil : url
    }

    public func reset() {
        lock.withLock {
            counts = [:]
            opens = [:]
            samples = [:]
            cachedFirst = [:]
        }
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((p * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }
}
