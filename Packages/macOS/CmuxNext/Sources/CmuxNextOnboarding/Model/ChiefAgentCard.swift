/// Whether Chief's chat shows the Set Up card's Chief form ("Chief needs Claude Code to answer"), as values:
/// ``FirstRunSetup`` reads what Claude Code lacks from acpmux, Home names this Chief's engine, and this decides.
/// A ChatGPT subscriber whose Chief runs on Codex was told Chief needs Claude Code, and Hide brought it back on
/// the next launch (cmux#84215): the card now asks only for a Chief that answers through the person's own Claude
/// Code, and Hide keeps it away, across launches, for as long as Claude Code lacks the same thing.
public nonisolated struct ChiefAgentCard {
    public nonisolated init() {}
    /// What the person's own Claude Code lacks before Chief can answer through it: the state the card asks
    /// about, and the state Hide puts away (saved by its raw value).
    public nonisolated enum Need: String, Sendable, Equatable, CaseIterable {
        /// Not installed, and cmux can install it.
        case install
        /// Its sign-in check says signed out or expired.
        case signIn
        /// A login opened here waits to be confirmed.
        case confirm
    }

    /// The agent a Chief on the brain's own default answers through (optchat-chief `host::DEFAULT_HARNESS`).
    public static let agentID = "claude"

    /// Whether a Chief on `harness` answers through the person's own Claude Code: the brain's default (nil: no
    /// engine saved in engine.json or on its record) or `claude` itself. Codex, Gemini, a Claude route
    /// (`claude-cr`, `claude-sr2`) and every other engine answer without it.
    public static func runsOnClaudeCode(harness: String?) -> Bool {
        guard let harness, !harness.isEmpty else { return true }
        return harness == agentID
    }

    /// The Chief form's state, or nil for no card. `need`: what Claude Code lacks (nil: nothing, or no evidence);
    /// `usesRoute`: acpmux lists a configured Claude route Chief answers through instead; `harness`: this
    /// Chief's engine (``runsOnClaudeCode(harness:)``); `cloud`: a Cloud Chief, whose brain runs on its server, not
    /// on this Mac's Claude Code; `hidden`: the state the person hid the card in (saved across launches).
    public static func shown(need: Need?, usesRoute: Bool, harness: String?, cloud: Bool, hidden: Need?) -> Need? {
        guard let need, !cloud, !usesRoute, runsOnClaudeCode(harness: harness) else { return nil }
        return need == hidden ? nil : need
    }
}
