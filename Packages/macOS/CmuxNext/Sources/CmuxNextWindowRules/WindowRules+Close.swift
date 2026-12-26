public import CmuxNextDaemon

/// What a close asks first and whether it earns an undo toast (cmux-window-rules `close`).
extension WindowRules {
    /// Whether a close earns the undo toast.
    public nonisolated enum Toast: Decodable, Equatable, Sendable {
        case show
        case skip

        private enum CodingKeys: String, CodingKey { case decision }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .decision) {
            case "show": self = .show
            case "skip": self = .skip
            // Transitional: the FFI pinned before cmux-window-rules dropped `AskTerminals` answers it for exactly
            // the tabs the new rule closes with no toast (one tab, none working). Remove after the re-pin.
            case "askTerminals": self = .skip
            case let other: throw DecodingError.dataCorruptedError(forKey: .decision, in: container, debugDescription: "toast \(other)")
            }
        }
    }

    /// What closing `tabs` reads first, or nil when it never asks (no live terminal, both warnings off).
    /// `answered` is false when the FFI does not answer.
    public func closeReads(_ tabs: [ClosingTab], _ warnings: Warnings) -> (reads: Reads?, answered: Bool) {
        struct Request: Encodable { var tabs: [ClosingTab], warnTab: Bool, warnAgent: Bool }
        struct Reply: Decodable { var reads: Reads? }
        guard let reply = call("window_close_reads", Request(tabs: tabs, warnTab: warnings.warnTab, warnAgent: warnings.warnAgent), as: Reply.self) else {
            return (nil, false)
        }
        return (reply.reads, true)
    }

    /// The close's question from `reads`' agents and the terminals' answers, or nil to close at once.
    /// `unansweredAsks`: a terminal that gave no answer asks by its title (a person's close).
    public func closeWarning(agents: [String?], answers: [TerminalAnswer], unansweredAsks: Bool, _ warnings: Warnings) -> (warning: Warning?, answered: Bool) {
        struct Request: Encodable { var agents: [String?], answers: [TerminalAnswer], unansweredAsks: Bool, warnTab: Bool, warnAgent: Bool }
        struct Reply: Decodable { var warning: Warning? }
        let request = Request(agents: agents, answers: answers, unansweredAsks: unansweredAsks, warnTab: warnings.warnTab, warnAgent: warnings.warnAgent)
        guard let reply = call("window_close_warning", request, as: Reply.self) else { return (nil, false) }
        return (reply.warning, true)
    }

    /// `closeReads`, failing closed: when the FFI does not answer, every live terminal is read, so a close
    /// with a warning setting on never goes through silently.
    public func closeReadsFailingClosed(_ tabs: [ClosingTab], _ warnings: Warnings) -> Reads? {
        let asked = closeReads(tabs, warnings)
        if asked.answered { return asked.reads }
        guard warnings.warnTab || warnings.warnAgent else { return nil }
        let live = tabs.enumerated().filter { $0.element.kind == "pty" && !$0.element.dead }
        guard !live.isEmpty else { return nil }
        // As the rule reads them: a working agent is its own question; only the program warning reads the rest.
        let agents = live.filter(\.element.agentAtWork).map(\.element.agent)
        let others = warnings.warnTab ? live.filter { !$0.element.agentAtWork }.map(\.offset) : []
        return Reads(agents: agents, others: others)
    }

    /// `closeWarning`, failing closed: when the FFI does not answer, a working agent asks (with
    /// `warnAgent`), else the close asks by `titles` (the terminals it read, with `warnTab`) instead of
    /// closing at once.
    public func closeWarningFailingClosed(agents: [String?], answers: [TerminalAnswer], unansweredAsks: Bool,
                                          _ warnings: Warnings, titles: [String]) -> Warning? {
        let decided = closeWarning(agents: agents, answers: answers, unansweredAsks: unansweredAsks, warnings)
        if decided.answered { return decided.warning }
        // Each warning still obeys its own setting.
        if warnings.warnAgent, let agent = agents.first { return .agent(agent) }
        return warnings.warnTab && !titles.isEmpty ? .programs([], unanswered: titles) : nil
    }
}

extension WindowRules {
    /// `closeChat`, with the same rule in Swift while the pinned app FFI does not answer `window_close_chat` yet
    /// (it answers once the FFI is re-pinned after cmux-window-rules `close::chat_close` merges; remove the mirror then).
    /// It never ends a session the rule would keep: only `end` ends, only a person's close asks.
    public func closeChatFailingClosed(_ chats: [ClosingChat], setting: ChatSessionClose, warnAgent: Bool, user: Bool) -> ChatClose {
        if let decided = closeChat(chats, setting: setting, warnAgent: warnAgent, user: user) { return decided }
        let live = chats.filter(\.session)
        guard !live.isEmpty else { return .keep }
        let working = live.first(where: \.atWork)
        let agent = working?.agent.flatMap { $0.isEmpty ? nil : $0.prefix(1).uppercased() + $0.dropFirst() }
        switch (setting, user) {
        case (.keep, _), (.ask, false): return .keep
        case (.end, false): return .end
        case (.end, true): return warnAgent && working != nil ? .confirmEnd(agent) : .end
        case (.ask, true): return .choose(count: live.count, working: working != nil, agent: agent)
        }
    }
}

extension WindowRules.ClosingTab {
    @MainActor public init(_ tab: TabModel, page: Bool = false, newTabPage: Bool = false, unsentDraft: Bool = false,
                    agentAtWork: Bool, statusWorking: Bool = false) {
        kind = switch tab.kind {
        case .pty: "pty"
        case .browser: "browser"
        default: "other"
        }
        dead = tab.dead
        url = tab.url
        agent = tab.agent?.agent
        self.page = page
        self.newTabPage = newTabPage
        self.unsentDraft = unsentDraft
        self.agentAtWork = agentAtWork
        self.statusWorking = statusWorking
    }
}

extension WindowRules.Reads {
    /// Whether the close's question is known before the daemon's read: an agent at work in a closing terminal (with
    /// `warnAgent`; `agents` lists them whatever the setting says), or a read terminal known to run a program in front
    /// (`close::runs_known_program`). Such a close keeps its tabs in place through the read and the question, and they
    /// leave only on Close (a tab that left, then came back with the question, read as closed). A shell at its prompt
    /// or without integration is not known: only the read can tell, so that close still takes its tabs out in the
    /// key's turn (SL-3, #31875).
    /// The rule is Rust's (cmux-window-rules `close::known_to_ask`); nil from the FFI is not known, as a shell at its
    /// prompt: the read still asks.
    @MainActor public func knownToAsk(_ tabs: [TabModel], _ warnings: WindowRules.Warnings) -> Bool {
        struct Facts: Encodable { var reads: WindowRules.Reads; var tabs: [ProgramFacts]; var warnTab, warnAgent: Bool }
        struct Reply: Decodable { var ask: Bool }
        let facts = Facts(reads: self, tabs: tabs.map(ProgramFacts.init), warnTab: warnings.warnTab, warnAgent: warnings.warnAgent)
        return WindowRules().call("window_close_known_to_ask", facts, as: Reply.self)?.ask ?? false
    }
    /// What `close::runs_known_program` reads of a terminal: its shell's running command (OSC 133 C: quiet as
    /// `commandSinceMs`, interactive as `inUseSinceMs`: htop and vim are `in_use`) and prompt, its agent (hooks; `done`
    /// at its session's end) and OSC 7501 `programStatus`.
    struct ProgramFacts: Encodable {
        var commandSinceMs, inUseSinceMs, promptSinceMs: UInt64?
        var agentDone: Bool?
        var programStatus: Bool

        @MainActor init(_ tab: TabModel) {
            (commandSinceMs, inUseSinceMs, promptSinceMs) = (tab.commandSinceMs, tab.inUseSinceMs, tab.promptSinceMs)
            agentDone = tab.agent.map { $0.state == .done }
            programStatus = !tab.programStatus.isEmpty
        }
    }
}
