import Foundation

/// Wire records owned by acpmux. The phone presents them; selection and cleanup run on the Mac.
public struct AgentRaceTarget: Codable, Equatable, Hashable, Sendable {
    public var harness: String
    public var model: String?
    public var effort: String?

    public init(harness: String, model: String? = nil, effort: String? = nil) {
        self.harness = harness
        self.model = model
        self.effort = effort
    }
}

public struct AgentRaceCandidate: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var target: AgentRaceTarget
    public var sessionId: String?
    public var state: String
    public var cwd: String?
    public var reply: String?
    public var error: String?
}

public struct AgentModelRace: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var parent: String
    public var prompt: String
    public var state: String
    public var candidates: [AgentRaceCandidate]
    public var reviewerSessionId: String?
    public var winnerId: String?
    public var reason: String?
    public var createdAt: Double
    public var updatedAt: Double
    public var cleanupPending: Bool? = nil

    public var isActive: Bool { state == "running" || state == "reviewing" }
    public var needsCleanupRetry: Bool { state == "cancelled" && cleanupPending == true }
    /// Failed reviews and incomplete cancellation may leave child sessions to stop.
    public var canCancel: Bool { isActive || state == "failed" || needsCleanupRetry }
    public var winner: AgentRaceCandidate? { candidates.first { $0.id == winnerId } }
}

public enum AgentRaceEvent: Sendable {
    case changed(AgentModelRace)
    /// Reconnected or missed records: reconcile from the server, without a polling timer.
    case refresh
}
