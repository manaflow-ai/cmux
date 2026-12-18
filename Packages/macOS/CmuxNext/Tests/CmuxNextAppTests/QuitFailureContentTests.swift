import CmuxNextAgentPane
import CmuxNextDaemon
import Testing
@testable import CmuxNextApp

/// "Some sessions did not end" says each failed step in plain words. A step's own error went into the
/// dialog as it came: a Retry after the terminal daemon had stopped showed "connect", a socket path under
/// the system's temporary folder and "No such file or directory" (a quit under load, 2026-12-09). The
/// error belongs in the log. "Quit Anyway leaves them running" is shown only when a failed step may have
/// left something running.
@MainActor
@Suite struct QuitFailureContentTests {
    /// A step's own error, as the terminal daemon's client and the agents' end give it.
    static let socketError = "connect /var/folders/zz/T/cmux-tui-501/cmux-app.sock failed: No such file or directory"
    static let agentsError = "acpmux 4242 did not exit"

    @Test func noLineCarriesAStepsOwnError() {
        let failures = [
            EndSessionsFailure(step: .listWorkspaces, message: Self.socketError),
            EndSessionsFailure(step: .closeWorkspace(name: "notes"), message: Self.socketError),
            EndSessionsFailure(step: .shutdownDaemon, message: Self.socketError),
        ] + QuitAgents.failures(for: .failed(Self.agentsError))
        let lines = QuitFailureContent.lines(failures)
        #expect(lines == [QuitStrings.failedListWorkspaces, QuitStrings.failedCloseWorkspace("notes"), QuitStrings.failedShutdown,
                          QuitStrings.failedEndAgentsPlain, QuitStrings.failedKeepRunning])
        for line in lines {
            #expect(!line.contains("/") && !line.contains("acpmux") && !line.contains(".sock"), "a step's own error is in the dialog: \(line)")
        }
        #expect(lines[1].contains("notes"), "the workspace that did not close is named")
    }

    /// The two reasons the app words itself stay in the agents' line.
    @Test func theAgentsLineKeepsTheReasonTheAppWords() {
        #expect(QuitFailureContent.lines(QuitAgents.failures(for: .agentsStillRunning(["a", "b", "c"])))
                    == [QuitStrings.failedEndAgents(QuitStrings.agentsStillRunning(3)), QuitStrings.failedKeepRunning])
        #expect(QuitFailureContent.lines(QuitAgents.failures(for: .shutdownInProgress(pid: 4242)))
                    == [QuitStrings.failedEndAgents(QuitStrings.agentsShutdownInProgress), QuitStrings.failedKeepRunning])
    }

    /// With the terminals ended, a workspace that did not close runs nothing: the dialog does not say Quit
    /// Anyway leaves something running.
    @Test func aWorkspaceThatDidNotCloseLeavesNothingRunning() {
        let lines = QuitFailureContent.lines([EndSessionsFailure(step: .closeWorkspace(name: "notes"), message: Self.socketError),
                                              EndSessionsFailure(step: .listWorkspaces, message: Self.socketError)])
        #expect(lines == [QuitStrings.failedCloseWorkspace("notes"), QuitStrings.failedListWorkspaces])
    }

    @Test func anEndThatProvedItselfShowsNothing() {
        #expect(QuitAgents.failures(for: .ended).isEmpty)
        #expect(QuitAgents.failures(for: .noDaemon).isEmpty)
    }
}
