import Foundation

/// The Live Activity of one Mac's agents ("Agents on <Mac>"): the Lock Screen banner and
/// the Dynamic Island.
///
/// One activity per Mac, never per session: the service updates it by push
/// (PROTOCOL.md "Live Activities"), and a sealed push tells the service only the Mac,
/// the kind and the event id. The app enriches the state with agent names, steps and
/// progress whenever it runs.
public struct MacActivityAttributes: Codable, Sendable, Hashable {
    /// The Mac's device id: what the service keys the activity's push token by.
    public var macID: String
    public var macName: String

    public init(macID: String, macName: String) {
        self.macID = macID
        self.macName = macName
    }

    /// What the activity shows now. A push from the service replaces all of it, so every
    /// field it does not know is optional and the views draw without it.
    public struct ContentState: Codable, Sendable, Hashable {
        public var phase: SurfacePhase
        /// One short line: "Claude needs you", "3 agents working", "Codex finished".
        public var headline: String
        /// The focused agent's step, question or last reply (nil with previews off, and
        /// in a push from the service).
        public var detail: String?
        /// The focused agent ("Claude"), when known.
        public var agent: String?
        /// Its workspace.
        public var workspace: String?
        /// The focused agent's session, for a tap that opens it.
        public var sessionID: String?
        /// When the focused turn started: the island's timer counts from it.
        public var startedAt: Date?
        /// 0...1 when known.
        public var progress: Double?
        /// Agents working on this Mac (nil when the service sent the state).
        public var working: Int?
        /// Asks waiting on this Mac.
        public var waiting: Int
        /// The ask the buttons answer.
        public var ask: ActivityAsk?
        public var updatedAt: Date

        public init(phase: SurfacePhase, headline: String, detail: String? = nil, agent: String? = nil, workspace: String? = nil,
                    sessionID: String? = nil, startedAt: Date? = nil, progress: Double? = nil, working: Int? = nil,
                    waiting: Int = 0, ask: ActivityAsk? = nil, updatedAt: Date) {
            self.phase = phase
            self.headline = headline
            self.detail = detail
            self.agent = agent
            self.workspace = workspace
            self.sessionID = sessionID
            self.startedAt = startedAt
            self.progress = progress.map { min(max($0, 0), 1) }
            self.working = working
            self.waiting = max(0, waiting)
            self.ask = ask
            self.updatedAt = updatedAt
        }

        enum CodingKeys: String, CodingKey {
            case phase, headline, detail, agent, workspace, sessionID, startedAt, progress, working, waiting, ask, updatedAt
        }

        /// Lenient: the service writes this JSON, and an unknown phase or a missing field must
        /// never make iOS drop the update.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            phase = (try? c.decodeIfPresent(SurfacePhase.self, forKey: .phase)) ?? .working
            headline = (try? c.decodeIfPresent(String.self, forKey: .headline)) ?? ""
            detail = try? c.decodeIfPresent(String.self, forKey: .detail)
            agent = try? c.decodeIfPresent(String.self, forKey: .agent)
            workspace = try? c.decodeIfPresent(String.self, forKey: .workspace)
            sessionID = try? c.decodeIfPresent(String.self, forKey: .sessionID)
            startedAt = Self.date(c, .startedAt)
            progress = (try? c.decodeIfPresent(Double.self, forKey: .progress)).flatMap { $0.map { min(max($0, 0), 1) } }
            working = try? c.decodeIfPresent(Int.self, forKey: .working)
            waiting = max(0, (try? c.decodeIfPresent(Int.self, forKey: .waiting)) ?? 0)
            ask = try? c.decodeIfPresent(ActivityAsk.self, forKey: .ask)
            updatedAt = Self.date(c, .updatedAt) ?? Date(timeIntervalSince1970: 0)
        }

        /// ActivityKit decodes dates as seconds since 2001 (Foundation's default); the
        /// service writes Unix seconds and says so with a value above 1.5e9 that a 2001-based
        /// date of this decade never reaches.
        private static func date(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Date? {
            guard let raw = try? c.decodeIfPresent(Double.self, forKey: key) else { return nil }
            return raw > 1_500_000_000 ? Date(timeIntervalSince1970: raw) : Date(timeIntervalSinceReferenceDate: raw)
        }
    }
}

/// The ask an activity's buttons answer (`SurfaceAction` by its event id).
public struct ActivityAsk: Codable, Sendable, Hashable {
    public var eventID: String
    public var kind: SurfaceAsk.Kind
    /// Option labels for a question (at most `maxButtons`); empty when the app has not seen
    /// the question (the island then offers Answer, which opens it).
    public var options: [String]
    public var allowsAlways: Bool

    /// The Lock Screen fits three buttons in a row beside nothing else.
    public static let maxButtons = 3

    public init(eventID: String, kind: SurfaceAsk.Kind, options: [String] = [], allowsAlways: Bool = false) {
        self.eventID = eventID
        self.kind = kind
        self.options = Array(options.prefix(Self.maxButtons))
        self.allowsAlways = allowsAlways
    }

    enum CodingKeys: String, CodingKey { case eventID, kind, options, allowsAlways }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventID = try c.decode(String.self, forKey: .eventID)
        kind = (try? c.decodeIfPresent(SurfaceAsk.Kind.self, forKey: .kind)) ?? .question
        options = Array(((try? c.decodeIfPresent([String].self, forKey: .options)) ?? []).prefix(Self.maxButtons))
        allowsAlways = (try? c.decodeIfPresent(Bool.self, forKey: .allowsAlways)) ?? false
    }
}

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

extension MacActivityAttributes: ActivityAttributes {}
#endif
