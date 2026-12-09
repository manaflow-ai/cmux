import CmuxNextDaemon
import Testing

/// What a failed step of Quit's end choice means for the quit that shows it: whether the daemon stopped
/// anyway (nothing is left for a Retry to ask, and nobody answers one) and whether Quit Anyway leaves
/// something running.
struct EndSessionsFailureTests {
    static let unread = EndSessionsFailure(step: .listWorkspaces, message: "not connected")
    static let unclosed = EndSessionsFailure(step: .closeWorkspace(name: "notes"), message: "refused")
    static let terminals = EndSessionsFailure(step: .shutdownDaemon, message: "timed out")

    /// End Everything closes the workspaces first and stops the daemon whatever they answered.
    @Test func aWorkspaceThatDidNotCloseLeavesTheDaemonStopped() {
        #expect(EndedSessions(endedTerminals: 3, keptLayout: false).daemonStopped)
        #expect(EndedSessions(endedTerminals: 3, keptLayout: false, failures: [Self.unclosed]).daemonStopped)
        #expect(EndedSessions(endedTerminals: 3, keptLayout: false, failures: [Self.unread]).daemonStopped)
    }

    @Test func aShutdownThatFailedLeavesTheDaemonToAskAgain() {
        #expect(!EndedSessions(endedTerminals: 0, keptLayout: false, failures: [Self.terminals]).daemonStopped)
        #expect(!EndedSessions(endedTerminals: 0, keptLayout: false, failures: [Self.unclosed, Self.terminals]).daemonStopped)
    }

    /// "Quit Anyway leaves them running" is true of terminals and agents that did not end, never of a
    /// workspace that was not read or did not close: its terminals ended with the rest.
    @Test func onlyTerminalsAndAgentsCanBeLeftRunning() {
        #expect(!Self.unread.mayLeaveRunning)
        #expect(!Self.unclosed.mayLeaveRunning)
        #expect(Self.terminals.mayLeaveRunning)
        #expect(EndSessionsFailure(step: .unsupported, message: "terminal-reap-v1").mayLeaveRunning)
        #expect(EndSessionsFailure(step: .endAgents, message: "").mayLeaveRunning)
    }
}
