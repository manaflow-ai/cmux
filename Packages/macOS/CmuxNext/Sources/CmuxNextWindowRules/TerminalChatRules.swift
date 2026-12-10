import Foundation

/// Toggle Terminal and Chat's rules of a hand-off that read only what the app passes in (the handler is the app's
/// `TerminalChatHandler`). The route itself is Rust's (cmux-window-rules `tabs::terminal_chat_toggle`), and these go
/// there with the next change of its wire types.
public nonisolated struct TerminalChatRules {
    public nonisolated init() {}
    /// acpmux's reason for an agent it did not end because it still runs a process it started (`hub/terminal_owner.rs`).
    public static let worksBelow = "terminal.works_below"
    /// acpmux's reason for a take over by a chat that already runs its conversation (`hub/watch.rs`).
    public static let notWatching = "watch.not_watching"

    /// What a take over's answer means for the tabs.
    public enum Taken: Equatable, Sendable {
        /// The chat runs the conversation and its tab takes the terminal's place.
        case inPlace
        /// The chat shows beside the terminal, which stays and reads as itself.
        case beside
        /// The terminal's agent runs a process it started: the person is asked first.
        case asks
        /// acpmux refused: nothing changes, and the person is told why.
        case refused
    }

    /// acpmux's reason for a process it did not end because it is no agent (`hub/terminal_owner.rs`).
    public static let notAgent = "terminal.not_agent"

    /// The outcome of a take over. `answered`: acpmux said the chat has the conversation. `shown`: the chat's tab
    /// came already, because its run was held before the call (`wasHeld`) and is free now (only the answer was lost).
    /// - `reason` ``notWatching``: the chat ran its conversation already (the terminal's agent ended by itself
    ///   first). The terminal goes only when it runs no program (`over`): one that runs a program the person
    ///   started there (an editor, a second agent) stays, with the chat beside it. Before, the chat's tab took its
    ///   cell and the program ended with the tab, with no question.
    /// - `reason` ``notAgent`` for a chat that was not held: the same, where only one process runs a conversation
    ///   (acpmux looks at the program in front there, and it is no agent: nothing to end, nothing to take).
    /// - `reason` ``worksBelow``: a chat that can follow the terminal (`follows`) shows beside it and ends nothing.
    public static func taken(answered: Bool, shown: Bool, reason: String?, wasHeld: Bool, over: Bool, follows: Bool) -> Taken {
        if answered || shown { return .inPlace }
        switch reason {
        case .some(notWatching): return over ? .inPlace : .beside
        case .some(notAgent) where !wasHeld: return .beside
        case .some(worksBelow): return follows ? .beside : .asks
        default: return .refused
        }
    }

    /// Whether the chat's tab can close when Switch to Terminal shows terminal `first`: the conversation has one tab.
    /// A chat that a terminal holds (`held`) gives its place back to that terminal. So does the chat that follows
    /// (`watches`) the terminal its own hand-off opened (`holder`: it came back beside it for a turn), once that
    /// terminal's daemon says that a program runs there (the caller's read): a terminal can keep the report of a
    /// conversation after its agent ended (an app restart keeps the record), and the chat's tab closed onto that
    /// bare shell. A chat that runs its conversation itself stays.
    public static func closesChat(held: Bool, watches: Bool, shows first: String?, holder: String?) -> Bool {
        held || (watches && first != nil && first == holder)
    }

    /// The terminals that report a chat's session, the one its last hand-off opened (`holder`) first. Another terminal
    /// can keep the report of the session after its agent is over (a terminal restored after a restart keeps its agent's
    /// record, and no fact of the tab says that its agent is gone), so it must not show, or be asked for the
    /// conversation, before the terminal that runs it.
    public static func holderFirst(_ reporting: [String], holder: String?) -> [String] {
        guard let holder, reporting.contains(holder) else { return reporting }
        return [holder] + reporting.filter { $0 != holder }
    }

    /// Whether the resume line typed into a terminal ran to its end: `last` is the terminal's last finished command
    /// now, `before` the one it had when the line was typed. The line becomes the agent, so it ends only when the
    /// resume was refused or the agent is over. A shell that still reads its start files has finished nothing.
    public static func lineEnded<Command: Equatable>(last: Command?, before: Command?) -> Bool { last != nil && last != before }

    /// Whether a hand-off to a terminal waits for the chat, so the chat's tab stays until the terminal holds the
    /// conversation: the chat works (`busy`: a turn, or background work, which keeps a chat working with no turn
    /// open) and the person did not agree to stop that work. Work stopped by agreement (`stops`) is waited for by
    /// nothing, as for an idle chat: the terminal takes the chat's cell at once, unless a turn is open (`turn`)
    /// (measured 2026-12-04: beside the chat it showed as a second tab, with a shell's title, for 1.07 s).
    public static func waits(busy: Bool, backgroundWork: Bool, stops: Bool, turn: Bool) -> Bool { stops ? turn : busy || backgroundWork }

    /// Whether the agent a terminal ran is over, so Switch to Chat may close the terminal the person started it in:
    /// its shell is gone (`dead`), or its agent no longer reports (`reports`), or reports that it is done (`done`).
    public static func agentOver(dead: Bool, reports: Bool, done: Bool) -> Bool { dead || !reports || done }
}
