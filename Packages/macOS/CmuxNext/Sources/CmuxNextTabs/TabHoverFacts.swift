public import Foundation

/// What a tab's hover card says about the tab beyond its title (Leo 2026-10-14, like a
/// browser's tab preview): what kind of tab it is, what it is doing and since when, the
/// agent's model and the git branch. The App fills it from daemon and
/// acpmux records; the card's memory comes from its live sample.
public struct TabHoverFacts: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case other, terminal, browser, agentChat
    }

    /// What the tab is doing, as its card words it. `done`: a subagent pane's subagent finished
    /// (`SubagentTabFacts`).
    public enum Activity: Hashable, Sendable {
        case working, needsInput, idle, failed, running, done
    }

    public var kind: Kind = .other
    public var activity: Activity?
    /// When `activity` began; the card says how long it has held.
    public var since: Date?
    /// The agent's model ("Opus 5.5").
    public var model: String?
    /// The git branch of the tab's folder.
    public var branch: String?
    /// When a plain shell at its prompt last printed (Leo 2026-10-21), or its prompt's start before
    /// any output is known; nil while it runs a command, for an agent and for a shell the daemon
    /// reports no prompt for.
    public var lastOutput: Date?
    /// The name an agent chat's session had before its current one (acpmux `formerNames`' newest): the card's
    /// title reads "Mango — fka claude-sr2-coord" (Leo: "BUT WHO IS MANGO?"). Nil for a tab the person named.
    public var formerName: String?
    /// An agent chat's latest words, readable on its card instead of a thumbnail of its page (Leo 2026-11-27, the
    /// tab card with a chat thumbnail too small to read: "this hover preview is a bit stuff"): the running turn's
    /// prompt while it works, else the chat's last message. Nil for other tabs and a chat with neither.
    public var latest: String?
    /// A page whose renderer stopped answering (`BrowserTabState.isUnresponsive`): its card says so first and offers
    /// Reload (CMUX-2256).
    public var unresponsive = false
    /// The page is an AI chat site answering (CMUX-2267, the browser's chat busy script).
    public var answering = false

    public init(kind: Kind = .other, activity: Activity? = nil, since: Date? = nil, model: String? = nil,
                branch: String? = nil, lastOutput: Date? = nil) {
        self.kind = kind
        self.activity = activity
        self.since = since
        self.model = model
        self.branch = branch
        self.lastOutput = lastOutput
    }
}
