public import Foundation

/// An outside Claude Code or Codex chat a new agent tab resumes: acpmux
/// adopts it on `session/new` (`_meta.acpmux.adopt`). The page fails closed
/// when the daemon's reply doesn't name the same `agentSessionId`.
public nonisolated struct AgentPaneAdopt: Codable, Sendable, Equatable {
    /// The acpmux harness the chat belongs to: `claude` or `codex`.
    public var harness: String
    /// The harness's own session id.
    public var agentSessionId: String
    /// View Only: the tab shows the chat and follows the app that runs it without running it,
    /// until Take Over (acpmux `hub/watch.rs`). Absent for a chat the tab runs.
    public var watch: Bool?
    /// The terminal process that runs the conversation now, for a harness only one process may run a
    /// conversation of (Antigravity): acpmux ends it, then loads the chat (`hub/terminal_owner.rs`). Absent
    /// for every other open. The host's own: it never goes to the page (not coded, not in ``reply``), which
    /// could then name any process. The relay writes it into the page's `session/new` beside `adopt`
    /// (``AcpmuxPathPolicy/stampEndsTerminal(_:of:)``).
    public var endsTerminal: EndsTerminal?

    private enum CodingKeys: String, CodingKey { case harness, agentSessionId, watch }

    /// A terminal's agent process as the app saw it (acpmux `adopt.rs` `EndsTerminal`). `seenMs` (ms since 1970)
    /// keeps a request sent again later from ending a process that took the pid since.
    public nonisolated struct EndsTerminal: Codable, Sendable, Equatable {
        public var pid: Int
        public var seenMs: Int
        /// The person agreed that a process the agent started ends with it (acpmux refuses to end such an agent
        /// without it: `terminal.works_below`). Absent means no.
        public var stopsWork: Bool?

        public init(pid: Int, seenAt: Date = Date(), stopsWork: Bool = false) {
            self.pid = pid
            seenMs = Int(seenAt.timeIntervalSince1970 * 1000)
            self.stopsWork = stopsWork ? true : nil
        }

        /// The wire form (`{pid, seenMs, stopsWork?}`).
        public var params: [String: Any] { stopsWork == true ? ["pid": pid, "seenMs": seenMs, "stopsWork": true] : ["pid": pid, "seenMs": seenMs] }
    }

    public init(harness: String, agentSessionId: String, watch: Bool? = nil, endsTerminal: EndsTerminal? = nil) {
        self.harness = harness
        self.agentSessionId = agentSessionId
        self.watch = watch
        self.endsTerminal = endsTerminal
    }

    var reply: [String: Any] {
        var reply: [String: Any] = ["harness": harness, "agentSessionId": agentSessionId]
        if watch == true { reply["watch"] = true }
        return reply
    }
}
