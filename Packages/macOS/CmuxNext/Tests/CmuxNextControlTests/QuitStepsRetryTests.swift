import CmuxNextControl
import CmuxNextDaemon
import CmuxNextWakeupsTestSupport
import Testing

/// "Some sessions did not end": Retry runs again the steps that failed and never one that ended. A quit
/// whose terminals had ended and whose agents were reported as still running asked the stopped terminal
/// daemon again on Retry, and its answer (nobody at the socket) came back as "The terminals did not end"
/// of terminals that had ended; no Retry could pass it (a quit under load, 2026-12-09).
@MainActor
@Suite struct QuitStepsRetryTests {
    /// What one quit asked of its two end steps and what it showed.
    @MainActor final class Asks {
        /// Each ask of the agents step in order: whether it was a Retry (``QuitAttempts``, as the app counts them).
        var agents: [Bool] = []
        var sessions = 0
        var shown: [[EndSessionsFailure]] = []
    }

    static let agentsFailed = EndSessionsFailure(step: .endAgents, message: "Agents still running: 3.")
    static let terminalsFailed = EndSessionsFailure(step: .shutdownDaemon, message: "timed out")
    static let workspaceNotClosed = EndSessionsFailure(step: .closeWorkspace(name: "notes"), message: "refused")
    static let workspacesNotRead = EndSessionsFailure(step: .listWorkspaces, message: "not connected")

    /// A quit whose steps answer in turn: `agents[n]` and `sessions[n]` are the nth ask's failures (the last
    /// one repeats), and the dialog is answered with `answers` in order, then Quit Anyway.
    static func quit(_ asks: Asks, agents: [[EndSessionsFailure]], sessions: [[EndSessionsFailure]],
                     answers: [QuitFailureAnswer]) -> QuitSteps {
        QuitSteps(
            prepareWindows: {},
            endLocalSessions: {
                defer { asks.sessions += 1 }
                return sessions[min(asks.sessions, sessions.count - 1)]
            },
            confirmFailures: { failures in
                defer { asks.shown.append(failures) }
                return asks.shown.count < answers.count ? answers[asks.shown.count] : .quitAnyway
            },
            endLocalAgents: { [attempts = QuitAttempts()] in
                defer { asks.agents.append(attempts.isRetry()) }
                return agents[min(asks.agents.count, agents.count - 1)]
            },
            stopBrowserEngines: {},
            limiter: QuitStepLimiter(mark: { _ in }, clock: ManualClock()),
            timeLeft: { nil }
        )
    }

    @Test func aRetryNeverAsksTheTerminalsThatEnded() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[Self.agentsFailed], []], sessions: [[]], answers: [.retry]).run(ends: true)
        #expect(asks.agents == [false, true], "the agents step is asked again, as a Retry")
        #expect(asks.sessions == 1, "the terminals had ended: a Retry asked their stopped daemon again")
        #expect(asks.shown == [[Self.agentsFailed]])
    }

    @Test func aRetryNeverAsksTheAgentsThatEnded() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[]], sessions: [[Self.terminalsFailed], []], answers: [.retry]).run(ends: true)
        #expect(asks.agents == [false])
        #expect(asks.sessions == 2)
        #expect(asks.shown == [[Self.terminalsFailed]])
    }

    /// Both failed; the agents end on the first Retry and the terminals on the second, so the second dialog
    /// names the terminals only and the second Retry asks them only.
    @Test func eachRetryAsksOnlyWhatStillFails() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[Self.agentsFailed], []], sessions: [[Self.terminalsFailed], [Self.terminalsFailed], []],
                        answers: [.retry, .retry]).run(ends: true)
        #expect(asks.agents == [false, true])
        #expect(asks.sessions == 3)
        #expect(asks.shown == [[Self.agentsFailed, Self.terminalsFailed], [Self.terminalsFailed]])
    }

    /// End Everything: a workspace did not close (or none could be read), the terminals ended and their daemon
    /// stopped after them. It is shown once; a Retry asks the stopped daemon nothing and the quit goes on.
    @Test func aRetryNeverAsksTheTerminalsWhoseDaemonStopped() async {
        for failure in [Self.workspaceNotClosed, Self.workspacesNotRead] {
            let asks = Asks()
            await Self.quit(asks, agents: [[]], sessions: [[failure]], answers: [.retry]).run(ends: true)
            #expect(asks.sessions == 1, "the daemon stopped: a second ask finds nobody and fails for what had ended")
            #expect(asks.shown == [[failure]], "shown once, and the Retry ends the dialog")
            #expect(asks.agents == [false])
        }
    }

    /// The same beside agents that still run: the second dialog names the agents only.
    @Test func aWorkspaceThatDidNotCloseIsShownOnceBesideAgentsThatStillRun() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[Self.agentsFailed]], sessions: [[Self.workspaceNotClosed]], answers: [.retry]).run(ends: true)
        #expect(asks.agents == [false, true])
        #expect(asks.sessions == 1)
        #expect(asks.shown == [[Self.agentsFailed, Self.workspaceNotClosed], [Self.agentsFailed]])
    }

    /// A terminals stop that failed is asked again, with or without a workspace that did not close before it;
    /// so is a daemon that cannot end sessions (it was asked nothing and still runs).
    @Test func aRetryAsksTheTerminalsWhoseDaemonStillRuns() async {
        let unsupported = EndSessionsFailure(step: .unsupported, message: "terminal-reap-v1")
        for failures in [[Self.terminalsFailed], [Self.workspaceNotClosed, Self.terminalsFailed], [unsupported]] {
            let asks = Asks()
            await Self.quit(asks, agents: [[]], sessions: [failures, []], answers: [.retry]).run(ends: true)
            #expect(asks.sessions == 2)
            #expect(asks.shown == [failures])
        }
    }

    @Test func quitAnywayAsksNothingAgain() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[Self.agentsFailed]], sessions: [[Self.terminalsFailed]], answers: [.quitAnyway]).run(ends: true)
        #expect(asks.agents == [false])
        #expect(asks.sessions == 1)
        #expect(asks.shown.count == 1)
    }

    @Test func anEndWithNoFailureShowsNoDialog() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[]], sessions: [[]], answers: []).run(ends: true)
        #expect(asks.agents == [false])
        #expect(asks.sessions == 1)
        #expect(asks.shown.isEmpty)
    }

    /// A keep quit ends nothing.
    @Test func aKeepQuitAsksNeitherStep() async {
        let asks = Asks()
        await Self.quit(asks, agents: [[Self.agentsFailed]], sessions: [[Self.terminalsFailed]], answers: [.retry]).run(ends: false)
        #expect(asks.agents.isEmpty)
        #expect(asks.sessions == 0)
        #expect(asks.shown.isEmpty)
    }
}
