import CmuxNextDaemon
import Testing

/// What a failed step of Quit's end choice means for the quit that shows it: whether Quit Anyway leaves
/// something running, which is also whether a Retry has anything left to ask (`QuitStepsRetryTests`).
struct EndSessionsFailureTests {
    static let unread = EndSessionsFailure(step: .listWorkspaces, message: "not connected")
    static let unclosed = EndSessionsFailure(step: .closeWorkspace(name: "notes"), message: "refused")
    static let terminals = EndSessionsFailure(step: .shutdownDaemon, message: "timed out")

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
