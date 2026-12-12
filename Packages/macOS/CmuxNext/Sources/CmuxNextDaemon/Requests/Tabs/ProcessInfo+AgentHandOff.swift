public import Foundation

/// What Toggle Terminal and Chat reads of a terminal's processes (`process-info`, its daemon's read) before it hands
/// a conversation over: whether the terminal is at its shell, still waits for the hand-off, or runs an agent to end.
extension TerminalProcessInfoRequest {
    /// Whether a terminal sits at its own shell, by its daemon's read of it (`info`): a foreground process is known and
    /// it is the shell. An unknown one is not: the resume line is never typed into a program.
    public nonisolated static func atShell(_ info: Response?) -> Bool {
        guard let info, info.foregroundPid != nil, info.foregroundExecutable?.isEmpty == false else { return false }
        return info.runningProgram == nil
    }

    /// Whether `acpmux resume-here` is the program in front of a terminal (`info`, its daemon's read): the hand-off
    /// still waits there (for the chat's turn, or for acpmux), and no agent runs the conversation in it yet.
    public nonisolated static func runsResume(_ info: Response?, acpmux: URL) -> Bool {
        guard let running = info?.foregroundExecutable, !running.isEmpty else { return false }
        let name = { (path: String) in (path as NSString).lastPathComponent }
        return [acpmux.path, acpmux.resolvingSymlinksInPath().path].map(name).contains(name(running))
    }

    /// Whether the terminal of a hand-off no longer runs it, by its daemon's read of it (`info`), for a chat that is
    /// not held. Until the chat is held the terminal runs `acpmux resume-here` (it waits for the chat's turn), and
    /// the harness starts only after that. So any other program in front, the shell too, says that the hand-off is
    /// over. No answer says nothing: the hand-off stays.
    public nonisolated static func handOffEnded(_ info: Response?, acpmux: URL) -> Bool {
        guard let running = info?.foregroundExecutable, !running.isEmpty else { return false }
        return !runsResume(info, acpmux: acpmux)
    }

    /// Whether a terminal's agent is over, so a switch has no process to end: the daemon reports it done and the
    /// terminal is back at its own shell (`running`, the daemon's foreground program, is none). Both, never one alone:
    /// a suspended agent leaves the shell in front, and a done report can be older than an agent started since.
    public nonisolated static func agentEnded(_ state: AgentState?, running: String?) -> Bool { state == .done && running == nil }

    /// Whether a terminal runs no agent that a switch has to end, by its daemon's read of it (`info`): its chat opens
    /// as any other. Its agent reported its end and the shell is back (``agentEnded(_:running:)``), or it reports no
    /// agent (the hand-off's own terminal after its agent quit), or its shell is known to be in front whatever its
    /// agent last reported: a terminal restored after a relaunch keeps the report of an agent that is gone, and the
    /// process in front (its shell) is none acpmux ends (`terminal.not_agent`: Switch to Chat was a dead end there).
    /// acpmux still ends the agent it recorded at the hand-off, if that one runs (`endsOwner`: a suspended one).
    public nonisolated static func runsNoAgent(_ info: Response?, reported state: AgentState?, reports: Bool) -> Bool {
        agentEnded(state, running: info?.runningProgram) || (!reports && info?.runningProgram == nil) || atShell(info)
    }
}
