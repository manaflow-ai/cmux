import Foundation

// The Live Activity (Lock Screen and Dynamic Island) reads one shape and acts through one
// enum (`SurfaceAction`). The app builds the snapshot from its own store; the plan turns it
// into one activity per Mac. Foundation only: the widget extension and the Linux tests link
// it without the app's modules. Another glanceable surface (a widget, CarPlay, Siri) can
// read the same snapshot and send the same actions.

/// What an agent (or a Chief task) is doing, as a glance shows it.
public enum SurfacePhase: String, Codable, Sendable, CaseIterable, Comparable {
    /// Working on a turn.
    case working
    /// Waits on the person: a question or a permission.
    case needsYou
    /// Its turn ended.
    case done
    /// Its turn ended with an error.
    case failed
    /// Nothing to show (no turn yet, or the turn is old).
    case idle

    /// How much it wants the person's eyes: the Dynamic Island shows the highest.
    public var urgency: Int {
        switch self {
        case .needsYou: 4
        case .failed: 3
        case .working: 2
        case .done: 1
        case .idle: 0
        }
    }

    public static func < (lhs: SurfacePhase, rhs: SurfacePhase) -> Bool { lhs.urgency < rhs.urgency }
}

/// One agent session (or Chief task) on a Mac.
public struct SurfaceAgent: Codable, Sendable, Hashable, Identifiable {
    /// `mac|session`: unique across Macs.
    public var id: String
    public var macID: String
    public var sessionID: String
    /// "Claude", "Codex", "Chief".
    public var name: String
    /// Its workspace or place, when known.
    public var workspace: String?
    public var phase: SurfacePhase
    /// One line: the current step, the question or the last reply.
    public var detail: String?
    /// When the current turn started (a timer counts from it).
    public var startedAt: Date?
    public var updatedAt: Date
    /// 0...1 when the agent reports it.
    public var progress: Double?
    /// True for a Chief task rather than an agent chat.
    public var isChief: Bool

    public init(macID: String, sessionID: String, name: String, workspace: String? = nil, phase: SurfacePhase,
                detail: String? = nil, startedAt: Date? = nil, updatedAt: Date, progress: Double? = nil, isChief: Bool = false) {
        self.id = Self.id(mac: macID, session: sessionID)
        self.macID = macID
        self.sessionID = sessionID
        self.name = name
        self.workspace = workspace
        self.phase = phase
        self.detail = detail
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.progress = progress.map { min(max($0, 0), 1) }
        self.isChief = isChief
    }

    public static func id(mac: String, session: String) -> String { "\(mac)|\(session)" }
}

/// A question or permission an agent waits on, answerable from a glance.
public struct SurfaceAsk: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case question, permission }

    /// The push's `eventId`: the delivered notification it came with is what an answer
    /// is built from (the trust gate reads it), never this copy.
    public var id: String { eventID }
    public var eventID: String
    public var macID: String
    public var macName: String?
    public var sessionID: String?
    public var kind: Kind
    public var agent: String?
    /// "Run `npm test`?" / the question.
    public var prompt: String
    /// Single-choice option labels (at most `maxOptions`), empty for a permission.
    public var options: [String]
    /// The permission offers a lasting grant.
    public var allowsAlways: Bool
    /// A free-text answer is possible (a question with "Other", or a reply).
    public var allowsText: Bool
    public var postedAt: Date

    public static let maxOptions = 4

    public init(eventID: String, macID: String, macName: String? = nil, sessionID: String? = nil, kind: Kind,
                agent: String? = nil, prompt: String, options: [String] = [], allowsAlways: Bool = false,
                allowsText: Bool = false, postedAt: Date) {
        self.eventID = eventID
        self.macID = macID
        self.macName = macName
        self.sessionID = sessionID
        self.kind = kind
        self.agent = agent
        self.prompt = prompt
        self.options = Array(options.prefix(Self.maxOptions))
        self.allowsAlways = allowsAlways
        self.allowsText = allowsText
        self.postedAt = postedAt
    }
}

/// One Mac the person's agents run on.
public struct SurfaceMac: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var online: Bool

    public init(id: String, name: String, online: Bool) {
        self.id = id
        self.name = name
        self.online = online
    }
}

/// Whether the snapshot can be trusted to be current.
public enum SurfaceConnection: Codable, Sendable, Hashable {
    case live
    /// No Mac link; the snapshot is the last one seen.
    case offline
    case signedOut
    /// The app could not read its state; the message says why.
    case error(String)
}

/// Everything the glanceable surfaces show, built by the app.
public struct SurfaceSnapshot: Codable, Sendable, Hashable {
    public static let schema = 1

    public var schema: Int
    public var generatedAt: Date
    public var connection: SurfaceConnection
    /// False when the person turned Show previews off: surfaces show no agent text.
    public var previews: Bool
    public var macs: [SurfaceMac]
    public var agents: [SurfaceAgent]
    public var asks: [SurfaceAsk]

    public init(generatedAt: Date, connection: SurfaceConnection = .live, previews: Bool = true, macs: [SurfaceMac] = [],
                agents: [SurfaceAgent] = [], asks: [SurfaceAsk] = []) {
        self.schema = Self.schema
        self.generatedAt = generatedAt
        self.connection = connection
        self.previews = previews
        self.macs = macs
        self.agents = agents
        self.asks = asks
    }

    public static func empty(_ connection: SurfaceConnection, at date: Date) -> SurfaceSnapshot {
        SurfaceSnapshot(generatedAt: date, connection: connection)
    }

    /// Agents that want the person first, then the newest.
    public var agentsByUrgency: [SurfaceAgent] {
        agents.sorted { ($0.phase.urgency, $0.updatedAt, $0.id) > ($1.phase.urgency, $1.updatedAt, $1.id) }
    }

    /// Asks, oldest first (the one waiting longest).
    public var asksOldestFirst: [SurfaceAsk] {
        asks.sorted { ($0.postedAt, $0.eventID) < ($1.postedAt, $1.eventID) }
    }

    public func agents(onMac mac: String) -> [SurfaceAgent] { agents.filter { $0.macID == mac } }
    public func asks(onMac mac: String) -> [SurfaceAsk] { asks.filter { $0.macID == mac } }
    public func mac(_ id: String) -> SurfaceMac? { macs.first { $0.id == id } }

    /// The number that a complication or a compact island shows: asks waiting, else agents working.
    public var badge: SurfaceBadge {
        if !asks.isEmpty { return SurfaceBadge(phase: .needsYou, count: asks.count) }
        let failed = agents.filter { $0.phase == .failed }.count
        let working = agents.filter { $0.phase == .working }.count
        if working > 0 { return SurfaceBadge(phase: .working, count: working) }
        if failed > 0 { return SurfaceBadge(phase: .failed, count: failed) }
        if agents.contains(where: { $0.phase == .done }) { return SurfaceBadge(phase: .done, count: 0) }
        return SurfaceBadge(phase: .idle, count: 0)
    }

    /// The same snapshot without agent text (Show previews off).
    public func redacted() -> SurfaceSnapshot {
        guard previews else {
            var copy = self
            copy.agents = agents.map { var a = $0; a.detail = nil; return a }
            copy.asks = asks.map { var a = $0; a.prompt = ""; a.options = []; return a }
            return copy
        }
        return self
    }
}

/// What a badge shows: the phase that decides its color and symbol, and a count.
public struct SurfaceBadge: Codable, Sendable, Hashable {
    public var phase: SurfacePhase
    public var count: Int

    public init(phase: SurfacePhase, count: Int) {
        self.phase = phase
        self.count = count
    }
}
