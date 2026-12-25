public import Foundation

/// One tab's command timing fields read by ``KeepAwakeCommandEntry/from(_:)`` so `CmuxNextKeepAwake` does not depend on `CmuxNextDaemon`.
public nonisolated struct KeepAwakeTabCommandSnapshot: Equatable, Sendable {
    public var commandSinceMs: UInt64?
    public var commandSeenAt: Date?
    public var lastOutputMs: UInt64?
    public var lastOutputSeenAt: Date?
    public var hasAgent: Bool
    public var isTerminal: Bool

    public init(commandSinceMs: UInt64?, commandSeenAt: Date?, lastOutputMs: UInt64?,
                lastOutputSeenAt: Date?, hasAgent: Bool, isTerminal: Bool) {
        self.commandSinceMs = commandSinceMs
        self.commandSeenAt = commandSeenAt
        self.lastOutputMs = lastOutputMs
        self.lastOutputSeenAt = lastOutputSeenAt
        self.hasAgent = hasAgent
        self.isTerminal = isTerminal
    }
}

/// One running command entry passed to the Rust `keep_awake_plan` rule.
public nonisolated struct KeepAwakeCommandEntry: Encodable, Equatable, Sendable {
    public var sinceMs: UInt64
    public var outputMs: UInt64?
    public var agent: Bool
    public var terminal: Bool

    public init(sinceMs: UInt64, outputMs: UInt64? = nil, agent: Bool, terminal: Bool) {
        self.sinceMs = sinceMs; self.outputMs = outputMs; self.agent = agent; self.terminal = terminal
    }

    public static func from(_ tab: KeepAwakeTabCommandSnapshot) -> Self? {
        guard var since = tab.commandSinceMs else { return nil }
        if let seen = tab.commandSeenAt { since = min(since, Self.ms(seen)) }
        var output = tab.lastOutputMs
        if let at = output, let seen = tab.lastOutputSeenAt { output = min(at, Self.ms(seen)) }
        return Self(sinceMs: since, outputMs: output, agent: tab.hasAgent, terminal: tab.isTerminal)
    }

    static func ms(_ date: Date) -> UInt64 {
        UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    enum CodingKeys: String, CodingKey {
        case sinceMs = "since_ms", outputMs = "output_ms", agent, terminal
    }
}

/// What one workspace's tabs add to the keep-awake hold.
public nonisolated struct KeepAwakeWorkspaceWork: Equatable, Sendable {
    public var agentsWorking: Bool
    public var commands: [KeepAwakeCommandEntry]

    public init(agentsWorking: Bool, commands: [KeepAwakeCommandEntry] = []) {
        self.agentsWorking = agentsWorking
        self.commands = commands
    }
}
