import CmuxNextDaemon

/// Which remote terminals a machine was asked to name (`set-terminal-keep` answers with the public
/// id an attach needs), and which it could not name yet. A machine that has just restarted takes its
/// terminals over one by one and names each when it is done, so an answer without a name holds only
/// until that machine's terminals change.
nonisolated struct RemoteTerminalAsks {
    enum Answer: Equatable {
        case named
        /// The machine's terminals changed while it answered: the answer may be old already.
        case askAgain
        /// `tell`: the person should hear of it, once for each terminal.
        case unnamed(tell: Bool)
    }

    private enum State { case asking(changed: Bool), unnamed }

    private var states: [String: [TerminalID: State]] = [:]
    private var told: Set<RemoteTerminalRef> = []

    /// Whether to ask now: not while an ask runs, nor after one that found no name.
    mutating func begin(_ ref: RemoteTerminalRef) -> Bool {
        guard states[ref.sessionID]?[ref.terminalID] == nil else { return false }
        states[ref.sessionID, default: [:]][ref.terminalID] = .asking(changed: false)
        return true
    }

    /// `settled`: false when the name may still come: the connection went away first, or the machine
    /// is still taking the terminal over.
    mutating func finish(_ ref: RemoteTerminalRef, named: Bool, settled: Bool = true) -> Answer {
        if named {
            self.named(ref)
            return .named
        }
        if case .asking(changed: true) = states[ref.sessionID]?[ref.terminalID] {
            clear(ref)
            return .askAgain
        }
        states[ref.sessionID, default: [:]][ref.terminalID] = .unnamed
        return .unnamed(tell: settled && told.insert(ref).inserted)
    }

    mutating func named(_ ref: RemoteTerminalRef) {
        clear(ref)
        told.remove(ref)
    }

    /// The session's terminals changed, or it connected again: every terminal without a name may be
    /// asked for again. Returns those.
    mutating func terminalsChanged(on session: String) -> Set<TerminalID> {
        var again: Set<TerminalID> = []
        for (terminal, state) in states[session] ?? [:] {
            switch state {
            case .asking: states[session]?[terminal] = .asking(changed: true)
            case .unnamed:
                states[session]?[terminal] = nil
                again.insert(terminal)
            }
        }
        if states[session]?.isEmpty == true { states[session] = nil }
        return again
    }

    /// Whether a change of the session's terminals matters to any ask.
    func follows(_ session: String) -> Bool { states[session] != nil }

    private mutating func clear(_ ref: RemoteTerminalRef) {
        states[ref.sessionID]?[ref.terminalID] = nil
        if states[ref.sessionID]?.isEmpty == true { states[ref.sessionID] = nil }
    }
}
