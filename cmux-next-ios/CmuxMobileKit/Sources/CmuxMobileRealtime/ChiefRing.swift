public import Foundation

/// An agent that waits on the person: what Chief calls about.
public struct ChiefRingAsk: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case question, permission }

    /// One wait of one agent.
    public let id: String
    public var kind: Kind
    public var agent: String
    public var workspace: String
    /// The Mac it runs on.
    public var mac: String

    public init(id: String, kind: Kind, agent: String, workspace: String, mac: String = "") {
        self.id = id
        self.kind = kind
        self.agent = agent
        self.workspace = workspace
        self.mac = mac
    }

    /// What Chief's voice is told when the person answers.
    public var reason: String {
        let what = kind == .question ? "has a question" : "needs permission to go on"
        return "\(agent) in the workspace \"\(workspace)\" \(what)"
    }
}

/// When Chief calls the person: a new wait, while the app is not in front, at most once per wait
/// and once per ``cooldown``, never over another call.
public struct ChiefRingRules: Sendable {
    public static let cooldown: TimeInterval = 5 * 60

    private var known: Set<String>?
    private var knownMacs: Set<String> = []
    private var lastRing: Date?

    public init() {}

    /// The wait to ring about now, or nil. Waits already open when watching began, or
    /// when their Mac's agents first loaded, never ring. `macs`: the Macs whose agents are loaded.
    public mutating func next(waiting: [ChiefRingAsk], macs: Set<String> = [""], isEnabled: Bool, appIsActive: Bool, isOnCall: Bool, now: Date) -> ChiefRingAsk? {
        let ids = Set(waiting.map(\.id))
        let loaded = knownMacs
        defer {
            known = ids
            knownMacs = macs
        }
        guard let known else { return nil }
        guard isEnabled, !appIsActive, !isOnCall else { return nil }
        if let lastRing, now.timeIntervalSince(lastRing) < Self.cooldown { return nil }
        guard let ask = waiting.first(where: { !known.contains($0.id) && loaded.contains($0.mac) }) else { return nil }
        lastRing = now
        return ask
    }
}

/// A VoIP push from the service (PROTOCOL.md, `cmuxCall`): ids only, never an agent's words.
public struct ChiefRingPush: Sendable, Equatable {
    public let eventID: String
    public let kind: ChiefRingAsk.Kind
    public let macID: String
    public let sessionID: String?
    public let workspaceID: String?

    public init?(payload: [AnyHashable: Any]) {
        guard let call = payload["cmuxCall"] as? [String: Any], call["v"] as? Int == 1,
              let event = call["eventId"] as? String, let mac = call["mac"] as? String,
              let kind = (call["kind"] as? String).flatMap(ChiefRingAsk.Kind.init(rawValue:)) else { return nil }
        eventID = event
        self.kind = kind
        macID = mac
        sessionID = call["sessionId"] as? String
        workspaceID = call["workspaceId"] as? String
    }
}
