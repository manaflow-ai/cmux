public import CmuxNextDaemon

extension CloudSetup {
    /// Whether a spare's home warm should run, and the explicit Claude auth choice a default home
    /// chat's `session/new` will send so the warmed Claude matches its `PoolKey.auth`.
    public enum HomeWarmPlan: Equatable, Sendable {
        /// A default home chat carries this Mac's own connection credential, which an uncredentialed
        /// spare warm never matches.
        case skip
        /// Warm the reserved home slot (and personal spares), keying Claude entries by `claudeAuth`.
        case warm(claudeAuth: AgentSessionAttachClient.ClaudeAuth?)
    }

    /// Decides whether and with what Claude auth choice to warm a spare machine's reserved home slot,
    /// from the same snapshot and gateway check a start makes (``launchReadiness(harness:model:account:readyClaude:)``).
    /// When `readyClaude` is nil and neither a personal connection nor team gateway applies, queries
    /// ``readClaudeMachineLogin`` for `machine` so machine-login Claude homes warm with `.own`.
    public func homeChatWarmPlan(machine: String? = nil, readyClaude: Bool? = nil) async -> HomeWarmPlan {
        guard read != nil, let family = Self.family(of: nil) else { return .warm(claudeAuth: nil) }
        let ready: Bool
        if let readyClaude {
            ready = readyClaude
        } else {
            let first = await launchReadiness(harness: family, model: nil, account: nil, readyClaude: false).choice
            if first.connectionID != nil { return .skip }
            if let auth = first.claudeAuth { return .warm(claudeAuth: auth) }
            ready = if let machine { await readClaudeMachineLogin?(machine) == true } else { false }
        }
        let choice = await launchReadiness(harness: family, model: nil, account: nil, readyClaude: ready).choice
        if choice.connectionID != nil { return .skip }
        return .warm(claudeAuth: choice.claudeAuth)
    }
}
