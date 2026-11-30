public import Foundation

/// `cmux doctor --json` (schema `cmux.doctor/1`) as the Diagnostics page reads it (Leo, 2026-11-30: "have
/// good tools (hell even have cmux doctor or some shit) output useful logs and timing measurements and be
/// able to see where our frames and cpu/ram go"). The report is the CLI's (Rust, cmux-tui `cli/doctor`):
/// this type only decodes it, and leniently: every field is optional, a wrong-typed field reads as
/// missing, and a section the CLI could not read (`sources`) is simply empty, so a newer or older CLI
/// never blanks the page.
public nonisolated struct DoctorReport: Sendable, Equatable {
    public struct Build: Sendable, Equatable {
        public var version: String?
        public var build: String?
        public var commit: String?
        public var channel: String?
    }

    /// A catalog pass (signpost) by its main-thread time.
    public struct Pass: Sendable, Equatable {
        public var name: String
        public var count: Int?
        public var totalMs: Double?
        public var maxMs: Double?
        /// Its share of the main thread's busy time, 0...1.
        public var share: Double?
    }

    public struct Stall: Sendable, Equatable {
        public var durationMs: Double?
        public var verdict: String?
        public var taskOwner: String?
        /// Symbol names, innermost first.
        public var frames: [String]
    }

    public struct Stalls: Sendable, Equatable {
        public var count: Int?
        public var over100ms: Int?
        public var over250ms: Int?
        public var maxMs: Double?
        public var mainThreadBusyShare: Double?
        public var worst: [Stall]
    }

    public struct Frames: Sendable, Equatable {
        public var surface: String
        public var count: Int?
        public var over8_3ms: Int?
        public var over16_7ms: Int?
        public var p50Ms: Double?
        public var p95Ms: Double?
        public var maxMs: Double?
    }

    /// A process of this app (the app's `perf.counters`: the app, its helpers and the daemon).
    public struct Process: Sendable, Equatable {
        public var pid: Int?
        public var kind: String?
        public var name: String?
        public var cpuPercent: Double?
        public var cpuMs: Double?
        public var wakeups: Int?
        /// Its memory footprint (`footprint_mb`; an older report's `rss_mb`).
        public var memoryMB: Double?
    }

    public struct Cache: Sendable, Equatable {
        public var name: String
        public var hits: Int?
        public var misses: Int?
        public var entries: Int?
        /// 0...1; computed from hits and misses when the report leaves it out.
        public var hitRate: Double?
    }

    public var schema: String?
    public var generatedAt: String?
    public var build: Build
    /// `windows`, `workspaces`, `chats`, `machines`, `terminals`, `pages`... in the report's order.
    public var counts: [(name: String, value: Int)]
    public var passes: [Pass]
    public var stalls: Stalls
    public var frames: [Frames]
    public var processes: [Process]
    public var caches: [Cache]
    /// Each source the CLI read: `ok`, `missing` or `error: ...`, by method.
    public var sources: [(name: String, state: String)]

    public static func == (lhs: DoctorReport, rhs: DoctorReport) -> Bool {
        lhs.schema == rhs.schema && lhs.generatedAt == rhs.generatedAt && lhs.build == rhs.build
            && lhs.counts.map(\.name) == rhs.counts.map(\.name) && lhs.counts.map(\.value) == rhs.counts.map(\.value)
            && lhs.passes == rhs.passes && lhs.stalls == rhs.stalls && lhs.frames == rhs.frames
            && lhs.processes == rhs.processes && lhs.caches == rhs.caches
            && lhs.sources.map(\.name) == rhs.sources.map(\.name) && lhs.sources.map(\.state) == rhs.sources.map(\.state)
    }

    /// The report in `data`, or nil when it is not a JSON object. The CLI's error envelope
    /// (`{"ok": false, "error": {...}}`) is not a report either.
    public static func decode(_ data: Data) -> DoctorReport? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if object["ok"] as? Bool == false, object["error"] != nil { return nil }
        return DoctorReport(object)
    }

    init(_ o: [String: Any]) {
        schema = o["schema"] as? String
        generatedAt = o["generated_at"] as? String
        let b = o["build"] as? [String: Any] ?? [:]
        build = Build(version: Self.text(b["version"]), build: Self.text(b["build"]), commit: Self.text(b["commit"]),
                      channel: Self.text(b["channel"]))
        counts = Self.orderedPairs(o["counts"], keyOrder: Self.countOrder).compactMap { key, value in
            Self.int(value).map { (key, $0) }
        }
        passes = Self.objects(o["passes"]).compactMap { p in
            guard let name = p["name"] as? String else { return nil }
            return Pass(name: name, count: Self.int(p["count"]), totalMs: Self.double(p["total_ms"]),
                        maxMs: Self.double(p["max_ms"]), share: Self.double(p["share"]))
        }
        let s = o["stalls"] as? [String: Any] ?? [:]
        stalls = Stalls(
            count: Self.int(s["count"]), over100ms: Self.int(s["over_100ms"]), over250ms: Self.int(s["over_250ms"]),
            maxMs: Self.double(s["max_ms"]), mainThreadBusyShare: Self.double(s["main_thread_busy_share"]),
            worst: Self.objects(s["worst"]).map { w in
                Stall(durationMs: Self.double(w["duration_ms"]), verdict: w["verdict"] as? String, taskOwner: w["task_owner"] as? String,
                      frames: (w["frames"] as? [Any] ?? []).compactMap(Self.frameName))
            })
        frames = Self.objects(o["frames"]).compactMap { f in
            guard let surface = f["surface"] as? String else { return nil }
            return Frames(surface: surface, count: Self.int(f["count"]), over8_3ms: Self.int(f["over_8_3ms"]),
                          over16_7ms: Self.int(f["over_16_7ms"]), p50Ms: Self.double(f["p50_ms"]),
                          p95Ms: Self.double(f["p95_ms"]), maxMs: Self.double(f["max_ms"]))
        }
        processes = Self.objects(o["processes"]).map { p in
            Process(pid: Self.int(p["pid"]), kind: p["kind"] as? String, name: p["name"] as? String,
                    cpuPercent: Self.double(p["cpu_percent"]), cpuMs: Self.double(p["cpu_ms"]) ?? Self.double(p["cpu_s"]).map { $0 * 1000 },
                    wakeups: Self.int(p["wakeups"]), memoryMB: Self.double(p["footprint_mb"]) ?? Self.double(p["rss_mb"]))
        }
        caches = Self.objects(o["caches"]).compactMap { c in
            guard let name = c["name"] as? String else { return nil }
            let hits = Self.int(c["hits"]), misses = Self.int(c["misses"])
            var rate = Self.double(c["hit_rate"])
            if rate == nil, let hits, let misses, hits + misses > 0 { rate = Double(hits) / Double(hits + misses) }
            return Cache(name: name, hits: hits, misses: misses, entries: Self.int(c["entries"]), hitRate: rate)
        }
        sources = Self.orderedPairs(o["sources"], keyOrder: []).compactMap { key, value in
            (value as? String).map { (key, $0) }
        }
    }

    /// The order counts show in; others follow by name.
    static let countOrder = ["windows", "workspaces", "chats", "machines", "terminals", "pages"]

    private static func orderedPairs(_ value: Any?, keyOrder: [String]) -> [(String, Any)] {
        guard let object = value as? [String: Any] else { return [] }
        return object.keys.sorted { a, b in
            let ia = keyOrder.firstIndex(of: a) ?? Int.max, ib = keyOrder.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }.map { ($0, object[$0] as Any) }
    }

    private static func objects(_ value: Any?) -> [[String: Any]] { (value as? [Any] ?? []).compactMap { $0 as? [String: Any] } }

    /// A frame as a string, or an object's `symbol` (else `image+offset`).
    private static func frameName(_ value: Any) -> String? {
        if let text = value as? String { return text }
        guard let object = value as? [String: Any] else { return nil }
        if let symbol = object["symbol"] as? String { return symbol }
        guard let image = object["image"] as? String else { return nil }
        return int(object["image_offset"]).map { "\(image)+0x\(String($0, radix: 16))" } ?? image
    }

    private static func text(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber, !isBool(number) { return number.stringValue }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBool(number) else { return nil }
        return Int(exactly: number.doubleValue.rounded(.towardZero)) // nil when it does not fit (NaN, huge)
    }

    private static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, !isBool(number), number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}
