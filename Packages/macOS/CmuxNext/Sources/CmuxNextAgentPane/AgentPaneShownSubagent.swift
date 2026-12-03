/// The subagent a subagent's pane shows (webviews subagents/subagentPanes.ts), with the chat it belongs
/// to. The tab opens on it (a `subagent:` reveal), and its page keeps it current (`chat.subagentShown`:
/// another of the chat's subagents in place, or the chat). A page built again for the tab (a crash, a
/// reload, a live web swap) gets it with its handshake (`subagentPane`), so it never comes back as the
/// chat. The reveal itself is handed to the first page only.
public nonisolated struct AgentPaneShownSubagent: Sendable, Equatable {
    /// The chat the subagent belongs to.
    public var session: String
    /// The subagent's id, as its page names it (or a workflow agent's pane id).
    public var subagent: String

    /// The `revealTurn` prefix of a subagent's pane (webviews `SUBAGENT_REVEAL`).
    public static let revealPrefix = "subagent:"

    /// Subagent `subagent` of chat `session`; nil without either.
    public init?(subagent: String?, session: String?) {
        guard let subagent, !subagent.isEmpty, let session, !session.isEmpty else { return nil }
        (self.session, self.subagent) = (session, subagent)
    }

    /// The subagent a `subagent:<id>` reveal opens the pane on; nil for any other reveal (a turn, a message).
    public init?(reveal: String?, session: String?) {
        guard let reveal, reveal.hasPrefix(Self.revealPrefix) else { return nil }
        self.init(subagent: String(reveal.dropFirst(Self.revealPrefix.count)), session: session)
    }

    /// The subagent, while the tab shows chat `session`; nil once it shows another chat.
    public func subagent(of session: String?) -> String? {
        session == self.session ? subagent : nil
    }
}
