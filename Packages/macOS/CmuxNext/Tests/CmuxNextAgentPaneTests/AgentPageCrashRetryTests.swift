#if DEBUG
import AppKit
import CmuxNextPages
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Leo, 2026-11-01, on "The agent pane crashed. [Reload]" over 19 chats: "how come it says this???
/// why doens't it just retry on its own", then "i had to close and reopen". A page whose web
/// content ended loads again by itself in a new process, at once on screen and when shown in the
/// background; only a page that keeps ending (3 retries in 60 s) shows the notice. The ends here
/// are injected, no real kill.
@Suite(.serialized)
@MainActor
struct AgentPageCrashRetryTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// The backoff waits a test runs itself.
    @MainActor private final class Waits {
        var pending: [(delay: TimeInterval, body: @MainActor () -> Void)] = []
        func runAll() {
            let due = pending
            pending = []
            for wait in due { wait.body() }
        }
    }

    @Test func theBudgetRetriesThreeTimesWithBackoffThenShowsTheNotice() {
        var budget = AgentPageCrashBudget()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(budget.ended(at: start) == .retry(delay: 0))
        #expect(budget.ended(at: start + 2) == .retry(delay: 1))
        #expect(budget.ended(at: start + 5) == .retry(delay: 4))
        #expect(budget.ended(at: start + 10) == .notice, "a page that keeps ending retried a fourth time in 60 s")
        #expect(budget.ended(at: start + 61) == .retry(delay: 4), "the window did not slide")
        budget.reset()
        #expect(budget.ended(at: start + 62) == .retry(delay: 0), "a reload did not start a fresh budget")
    }

}
#endif
