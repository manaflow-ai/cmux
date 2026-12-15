extension AgentTurnState {
    /// Whether a chat in `state` thinks: acpmux says `working` and no detail shows that the turn is over and only
    /// work it started still runs. acpmux reads a chat whose turn ended with a background command or subagent still
    /// running as `working` too (`hub/views.rs` `status_indicator`), and the daemon posts its "finished" all the
    /// same for a command (`agent_chat_notices.rs` `works_below` holds only for subagents), so that chat is
    /// finished and unread, not thinking (https://github.com/manaflow-ai/cmux/issues/74457).
    nonisolated public static func thinks(_ state: AgentTurnState?, detail: AgentChatDetail?) -> Bool {
        guard state == .working else { return false }
        guard let detail, detail.turnStartedAtMs == nil else { return true }
        return detail.commandsRunning == 0 && detail.subagentsRunning == 0
    }
}
