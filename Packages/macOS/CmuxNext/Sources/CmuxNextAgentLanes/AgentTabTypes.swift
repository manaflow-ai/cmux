public import CmuxNextDaemon

/// A store-committed agent chat tab: its tab id and surface.
public struct AgentTabCreated: Sendable, Equatable {
    public var key: String
    public var surface: SurfaceID

    public init(key: String, surface: SurfaceID) {
        self.key = key
        self.surface = surface
    }
}

/// What the store answered a session bind.
public enum AgentSessionBindOutcome: Equatable {
    case taken
    case conflict
    case failed
}
