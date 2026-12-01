import Foundation

/// A Chief turn's failure line, read back out of the message the turn posted.
///
/// optchat-chief ends a failed turn's message with `(turn failed on claude: fetch failed)`
/// (`ended_turn_text` in `brain/turns.rs`), after whatever the turn said first. Every bridge
/// (iMessage too) and the auto-resume reader read that text, so it stays the message; Home draws
/// its tail as a card in plain words instead (``HomeTurnFailureRowProvider``), with the raw line
/// kept whole for Details and Copy error (Lawrence 2026-11-07: "we need better error messages in
/// the chat ui itself").
struct HomeTurnFailure: Equatable, Sendable {
    /// What the turn said before it failed (empty when it said nothing).
    let lead: String
    /// The card's sentence: what happened, in plain words.
    let title: String
    /// The failure line as optchat-chief wrote it, without its parentheses.
    let detail: String
    /// The agent is signed out or its sign-in expired: the card offers Sign in / Sign in again.
    /// Kept apart from `title`, which is a localized sentence and must not be compared to decide behavior.
    let signedOut: Bool
    /// The agent's sign-in expired (as opposed to never signed in): the card says sign-in expired
    /// and offers "Sign in again".
    let expired: Bool

    /// The failure at the end of `text`, or nil when `text` does not end with one.
    init?(text: String) {
        let tail = #/(?s)(?:\A|\n\n)\((turn failed(?: on [^:\n()]+(?: \(fallback for [^)\n]+\))?)?): (.+)\)\s*\z/#
        guard let match = text.firstMatch(of: tail) else { return nil }
        lead = String(text.prefix(upTo: match.range.lowerBound)).trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(match.output.2)
        detail = "\(match.output.1): \(error)"
        expired = Self.isExpired(error)
        signedOut = expired || Self.isSignedOut(error)
        title = Self.title(error)
    }

    /// The agent a failure line names (`turn failed on codex: …` → "codex",
    /// `turn failed on claude-sr: …` → "claude"), else "claude", the Chief's default agent:
    /// what Sign in signs in.
    static func agent(_ detail: String) -> String {
        guard let match = detail.firstMatch(of: #/\Aturn failed on ([A-Za-z0-9_-]+)/#) else { return "claude" }
        let name = String(match.output.1).lowercased()
        if name.hasPrefix("claude") { return "claude" }
        if name.hasPrefix("codex") { return "codex" }
        if name.hasPrefix("gemini") { return "gemini" }
        return name
    }

    /// An expired sign-in or OAuth session that could not be refreshed. Usage limits and
    /// transport outages win over it.
    static func isExpired(_ error: String) -> Bool {
        let text = error.lowercased()
        if isLimit(text) || isTransportOutage(text) { return false }
        return [
            "oauth session expired", "oauth session has expired", "expired oauth session",
            "oauth token expired", "oauth token has expired", "token expired", "token is expired",
            "token has expired", "credential expired", "credential has expired",
            "login expired", "sign-in expired", "session expired and could not be refreshed",
            "access token could not be refreshed", "oauth token revoked", "token has been revoked",
            "auth.expired",
        ].contains { text.contains($0) }
    }

    /// A sign-in error: acpmux's own words ("Claude is not signed in here. This agent found no
    /// sign-in …", claude_auth.rs), which replace Claude's "Not logged in" and arrive cut before it,
    /// or Claude Code's raw auth failures ("Failed to authenticate: OAuth session expired …").
    /// A usage limit or transport outage wins over it, so those are not signed out.
    static func isSignedOut(_ error: String) -> Bool {
        let text = error.lowercased()
        if isLimit(text) || isTransportOutage(text) { return false }
        if isExpired(error) { return true }
        return [
            "not logged in", "not signed in", "log in", "/login", "unauthorized",
            "invalid api key", "authentication", "failed to authenticate",
            "oauth", "auth.signed_out", "agent.sign_in_required",
        ].contains { text.contains($0) }
    }

    private static func isLimit(_ text: String) -> Bool {
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        return has("quota", "credit balance", "usage limit", "rate limit")
            || (text.contains("limit") && has("hit your", "reached your", "weekly", "monthly", "resets"))
    }

    private static func isNetwork(_ text: String) -> Bool {
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        return has("fetch failed", "econn", "enotfound", "etimedout", "network", "timed out", "socket hang up", "connection")
    }

    private static func isTransportOutage(_ text: String) -> Bool {
        isNetwork(text) || text.firstMatch(of: #/\b(?:502|503|504)\b/#) != nil
    }

    /// The sentence for a harness error: a usage limit, an expired sign-in, a sign-in, the network,
    /// the model service, else the general one. The raw error says the rest under Details.
    private static func title(_ error: String) -> String {
        let text = error.lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if isLimit(text) { return CmuxStrings.turnFailureLimit }
        if isExpired(error) { return CmuxStrings.turnFailureExpired }
        if isSignedOut(error) { return CmuxStrings.turnFailureSignedOut }
        if isNetwork(text) { return CmuxStrings.turnFailureNetwork }
        if has("internal error", "internal server error", "overloaded", "api error", "service unavailable", "bad gateway") {
            return CmuxStrings.turnFailureService
        }
        return CmuxStrings.turnFailureGeneric
    }
}
