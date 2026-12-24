public import Foundation

/// One observation the phone sends to cmux's telemetry store (Axiom), through ``TelemetryUplink``.
///
/// A record is a kind, an end time and a flat map of fields. Every field is a fixed word, a
/// number, a flag or a ``LogHistogram``: free text is never part of a record for everyone (the
/// service refuses it). The service accepts only the keys the catalog in
/// `cmux-next-ios/docs/OBSERVABILITY.md` lists for the kind.
public struct TelemetryRecord: Sendable, Equatable, Codable {
    /// What a record describes. Each kind has its own field catalog in OBSERVABILITY.md.
    public enum Kind: String, Sendable, Equatable, Codable, CaseIterable {
        /// Connection ledger for one Mac link over a window: time up, time down by cause.
        case connectionWindow = "connection_window"
        /// A latency or throughput histogram for one surface over a window.
        case latencyWindow = "latency_window"
        /// Memory, thermal, power, disk, hang and memory-warning counters over a window.
        case resourceWindow = "resource_window"
        /// Why the previous run of the app ended (MetricKit exit reason or the unclean-exit sentinel).
        case appExit = "app_exit"
        /// MetricKit's daily aggregates (CPU time, disk writes, peak memory, launch histogram).
        case metricKitDaily = "metrickit_daily"
        /// Foreground seconds and session counts per feature.
        case usageWindow = "usage_window"
        /// One launch or foreground: time to usable, by population.
        case launch
        /// One raw connectivity step worth keeping on its own (every failure; successes sampled).
        case linkEvent = "link_event"
        /// One read of a Mac's whole Workspaces list: its time to first and last row, bytes and capabilities.
        case workspaceListFetch = "workspace_list_fetch"
        /// One step of the verbose session timeline (``SessionTimeline``): verified manaflow.ai accounts only.
        case timelineEvent = "timeline_event"
    }

    /// A field value: a fixed word, a number, a flag or a histogram. No free text.
    public enum Field: Sendable, Equatable, Codable {
        case code(String)
        case number(Double)
        case flag(Bool)
        case histogram(LogHistogram)

        /// A code from another component, kept only when it is one short snake_case word,
        /// else `other`, so text that arrives where a code was expected never leaves the phone.
        public static func safeCode(_ raw: String) -> Field {
            let isWord = (1...40).contains(raw.utf8.count) && raw.utf8.allSatisfy { byte in
                (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x5F || byte == 0x2D
            }
            return .code(isWord ? raw : "other")
        }

        private enum Tagged: String, CodingKey { case code, histogram }

        public init(from decoder: any Decoder) throws {
            if let tagged = try? decoder.container(keyedBy: Tagged.self) {
                if let code = try tagged.decodeIfPresent(String.self, forKey: .code) {
                    self = .code(code)
                    return
                }
                self = .histogram(try tagged.decode(LogHistogram.self, forKey: .histogram))
                return
            }
            let single = try decoder.singleValueContainer()
            if let flag = try? single.decode(Bool.self) {
                self = .flag(flag)
            } else {
                self = .number(try single.decode(Double.self))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            switch self {
            case .code(let value):
                var container = encoder.container(keyedBy: Tagged.self)
                try container.encode(value, forKey: .code)
            case .histogram(let value):
                var container = encoder.container(keyedBy: Tagged.self)
                try container.encode(value, forKey: .histogram)
            case .number(let value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            case .flag(let value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            }
        }
    }

    /// Unique per record; the service dedupes on it, so a retried upload never counts twice.
    public var id: UUID
    public var kind: Kind
    /// When the observation ended (a window's end, an event's time).
    public var at: Date
    /// The window's length in milliseconds, for the kinds that cover one.
    public var windowMs: Int?
    public var fields: [String: Field]

    /// The wire and outbox names (OBSERVABILITY.md "Wire"): `window_ms`, the rest as declared.
    enum CodingKeys: String, CodingKey {
        case id, kind, at
        case windowMs = "window_ms"
        case fields
    }

    public init(id: UUID = UUID(), kind: Kind, at: Date = Date(), windowMs: Int? = nil, fields: [String: Field] = [:]) {
        self.id = id
        self.kind = kind
        self.at = at
        self.windowMs = windowMs
        self.fields = fields
    }
}
