import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A pane no workspace holds is refused `path.no_start_folder` on each `session/new` without a
/// folder; the relay logs one refusal per back-off window, not every one the page sends.
struct AgentPaneUnheldStartBackoffTests {
    private let start = ContinuousClock.now

    @Test func theWindowDoublesFromTwoSecondsToFiveMinutes() {
        #expect(AgentPaneUnheldStartBackoff.window(after: 1) == .seconds(2))
        #expect(AgentPaneUnheldStartBackoff.window(after: 2) == .seconds(4))
        #expect(AgentPaneUnheldStartBackoff.window(after: 8) == .seconds(256))
        #expect(AgentPaneUnheldStartBackoff.window(after: 9) == .seconds(300))
        #expect(AgentPaneUnheldStartBackoff.window(after: 500) == .seconds(300))
    }

    /// The page asking every ten seconds for an hour (as one pane did since 12-05): 360 refusals,
    /// a handful logged, each naming the count it stands for.
    @Test func aPageAskingEveryTenSecondsForAnHourLogsAFewRefusals() {
        var backoff = AgentPaneUnheldStartBackoff()
        var loggedCount = 0
        var accounted = 0
        for step in 0..<360 {
            let now = start + .seconds(10 * step)
            if backoff.logs(held: false, now: now) {
                loggedCount += 1
                accounted += 1 + backoff.refused(now: now)
            }
        }
        #expect(loggedCount <= 16)
        #expect(accounted + backoff.unlogged == 360)
    }

    @Test func aWorkspaceThatHoldsThePaneEndsTheBackoff() {
        var backoff = AgentPaneUnheldStartBackoff()
        #expect(backoff.logs(held: false, now: start))
        _ = backoff.refused(now: start)
        #expect(!backoff.logs(held: false, now: start + .seconds(1)))
        #expect(backoff.logs(held: true, now: start + .seconds(1)))
        #expect(backoff == AgentPaneUnheldStartBackoff())
    }

    @Test func aStartThatPassesEndsTheBackoff() {
        var backoff = AgentPaneUnheldStartBackoff()
        _ = backoff.refused(now: start)
        _ = backoff.refused(now: start)
        backoff.started()
        #expect(backoff.logs(held: false, now: start))
        #expect(backoff.refused(now: start) == 0)
        #expect(backoff.until == start + .seconds(2))
    }

    @Test func theNextLoggedRefusalSaysHowManyWentUnlogged() {
        var backoff = AgentPaneUnheldStartBackoff()
        _ = backoff.refused(now: start)
        #expect(!backoff.logs(held: false, now: start + .milliseconds(500)))
        #expect(!backoff.logs(held: false, now: start + .milliseconds(1500)))
        #expect(backoff.logs(held: false, now: start + .seconds(2)))
        #expect(backoff.refused(now: start + .seconds(2)) == 2)
    }

    /// The policy's own line is the one the window mutes; the refusal is the same either way.
    @Test func aMutedScopeRefusesTheSameStart() throws {
        let frame = #"{"jsonrpc":"2.0","id":3,"method":"session/new","params":{"mcpServers":[]}}"#
        var scope = AcpmuxPathPolicy.Scope(roots: [])
        let loud = AcpmuxPathPolicy.checkNow(frame, scope: scope)
        scope.logsStartRefusal = false
        let muted = AcpmuxPathPolicy.checkNow(frame, scope: scope)
        guard case .failure(let a) = loud, case .failure(let b) = muted else {
            Issue.record("a start with no folder and no workspace passed")
            return
        }
        #expect(a == b)
        #expect(a.reason == AcpmuxPathPolicy.noStartFolderReason)
        #expect(b.reason == AcpmuxPathPolicy.noStartFolderReason)
    }
}
