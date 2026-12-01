/// A project-less Cloud start's "Use my GitHub login" carry, ordered against its clone, its chat's open and its first prompt.
///
/// A start that clones a repository carries the login before the clone: the clone reads it first (machine_repo `step.sh`).
/// One that clones nothing (a home chat) carries it beside the approvals, the open, trust, prewarm, hand-off and paint, and
/// only the chat's first prompt waits for it, so the agent's first turn finds it.
/// Before, Swift evaluated `cloneRepository`'s `gitHubLogin:` argument even with nothing to clone: every home chat waited for
/// the whole carry (one sealed `carrier secrets` round trip, bounded at 25 s) before it opened.
@MainActor public struct CloudStartGitHubLogin {
    /// The carry running beside a start that clones nothing; nil for one that clones (it carries before its clone).
    public let beside: CloudStartBeside<Void>?
    private let carry: @MainActor @Sendable () async -> CloudDaemon.GitHubLoginCarry?

    public init(clones: Bool, carry: @escaping @MainActor @Sendable () async -> CloudDaemon.GitHubLoginCarry?) {
        self.carry = carry
        beside = clones ? nil : CloudStartBeside { _ = await carry() }
    }

    /// The clone's folder, cloned after the login is carried; nil at once for a start that clones nothing.
    public func clone(_ run: (CloudDaemon.GitHubLoginCarry?) async throws -> String?) async throws -> String? {
        guard beside == nil else { return nil }
        return try await run(await carry())
    }

    /// What the chat's first prompt waits for; nil when the login was already carried before a clone.
    public var firstPromptHold: (@MainActor @Sendable () async -> Void)? {
        guard let beside else { return nil }
        return { await beside.value }
    }
}
