/// What a new tab or pane opens and where, tab moves, numbers, duplicates, restarts and icons
/// (cmux-window-rules `tabs`). Each refusal comes back as a key the app maps to its text.
extension WindowRules {
    // MARK: New tab kind

    /// What a new tab opens (`kind`), and the selected tab's own kind (`sameKind`); nil when the FFI does not answer.
    public func newTabKind(_ facts: NewTabFacts) -> (kind: NewTabKind, sameKind: NewTabKind)? {
        struct Reply: Decodable { var kind: NewTabKind, sameKind: NewTabKind }
        guard let reply = call("window_tabs_new_tab_kind", facts, as: Reply.self) else { return nil }
        // Re-pin bridge (cmux#48416): the pinned app FFI predates `tabs::new_tab_kind`'s `terminal_first`, so a
        // terminal-first person's Cmd-T is answered here the way that rule does. Delete once the FFI re-pin lands.
        if facts.terminalFirst, facts.user, facts.followsSetting, reply.kind == .page { return (.terminal, reply.sameKind) }
        return (reply.kind, reply.sameKind)
    }

    /// What a person's new tab with nothing beside it opens: a new or empty workspace's first tab (Cmd-N, the sidebar's +
    /// and double-click, New Window, Cmd-T in an empty workspace, the empty-workspace repair). The same rule as Cmd-T on a
    /// pane (a person's run that follows the setting), so `tabs.newTabTemplate` `terminal` gives each a terminal; the New
    /// Tab page needs a pane that hosts agent tabs.
    public func personsFirstTab(canHostAgent: Bool, terminalFirst: Bool) -> NewTabKind {
        newTabKind(NewTabFacts(selectedKind: nil, engine: nil, localBrowser: false, agent: false, newTabPage: false, user: true,
                               followsSetting: true, canHostAgent: canHostAgent, terminalFirst: terminalFirst))?.kind ?? .terminal
    }

    // MARK: Browser

    /// `refuse` (with `reason`: `notABrowserTab`, `proxiedTabStaysInChromium`, `chromiumUnavailable`), `same` or `reopen`.
    public nonisolated struct Reopen: Decodable, Equatable, Sendable {
        public var decision: String
        public var reason: String?
    }

    // MARK: Terminal as Chat

    /// A chat's session handed to a new terminal, until that terminal's hooks report it: `tab` nil
    /// while the chat's run stops. Over at `deadline` (seconds since 1970), reported or not. `machine`
    /// is the machine the terminal tab was made on, so it is looked up there only (a fork keeps its ids).
    public nonisolated struct HandOff: Codable, Equatable, Sendable {
        public var deadline: Double
        public var tab: String?
        public var machine: String?

        public init(deadline: Double, tab: String? = nil, machine: String? = nil) {
            self.deadline = deadline
            self.tab = tab
            self.machine = machine
        }
    }

    // MARK: Duplicate, numbers, moves

    /// `refuse`, `split` on `edge` (`left`, `right`, `top`, `bottom`), or `columnAfterDock`.
    public nonisolated struct MoveToSplit: Decodable, Equatable, Sendable {
        public var decision: String
        public var edge: String?
    }

    // MARK: Restart, icons, identifiers

    /// Why a tab cannot restart (`notATerminal`, `tabNotDead`), nil when it can; `answered` false when the FFI does not answer.
    public func restartRefusal(pty: Bool, dead: Bool, failed: Bool) -> (refusal: String?, answered: Bool) {
        struct Request: Encodable { var pty: Bool, dead: Bool, failed: Bool }
        struct Reply: Decodable { var refusal: String? }
        guard let reply = call("window_tabs_restart", Request(pty: pty, dead: dead, failed: failed), as: Reply.self) else { return (nil, false) }
        return (reply.refusal, true)
    }
}
