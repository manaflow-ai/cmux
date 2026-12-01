@testable import CmuxNextAgentPane
@testable import CmuxNextDaemonService
import CmuxUpdater
import Foundation
import Testing

/// Update When Idle reads drafts only from an acpmux that serves them: a session
/// summary omits `hasDraft` when false, and an older acpmux omits them always, so a
/// census from a daemon without `session-idle-facts-v1` is unknown and the install holds (review of
/// #47272 at 5c4026fb: "Fail closed on missing facts").
struct UpdateIdleGateFactsTests {

    @Test func aCensusWithoutTheIdleFactsIsUnknown() {
        // An older acpmux: no draft and no background work listed, which is not "none".
        #expect(UpdateIdleGate.agentFacts(census: census(known: false), blockers: .empty, newChatDrafts: 0) == nil)
    }

    @Test func noCensusIsUnknown() {
        #expect(UpdateIdleGate.agentFacts(census: nil, blockers: .empty, newChatDrafts: 0) == nil)
    }

    @Test func anUnreadableMirrorOrNewChatDraftCountIsUnknown() {
        #expect(UpdateIdleGate.agentFacts(census: census(known: true), blockers: .daemonUnavailable, newChatDrafts: 0) == nil)
        #expect(UpdateIdleGate.agentFacts(census: census(known: true), blockers: .empty, newChatDrafts: nil) == nil)
    }

    @Test func knownFactsCountDrafts() {
        #expect(UpdateIdleGate.agentFacts(
            census: census(drafts: 1, known: true), blockers: .empty, newChatDrafts: 3) == 4)
    }

    @Test func aKnownQuietCensusIsClear() {
        #expect(UpdateIdleGate.agentFacts(census: census(known: true), blockers: .empty, newChatDrafts: 0) == 0)
    }

    /// Leo, 2026-11-22: "auto be de facto able to click the restart button". A running turn, background work
    /// or a busy tab does not hold the away relaunch: they carry across it (acpmux `route_switch.rs`).
    @Test func turnsAndBackgroundWorkDoNotCount() {
        #expect(UpdateIdleGate.agentFacts(
            census: census(workingBelow: 2, inTurn: 1, known: true),
            blockers: UpdateRelaunchBlockers(busyAgentCount: 2, runningCommandCount: 0), newChatDrafts: 0) == 0)
    }
}

/// A census stands only for ``UpdateAgentActivity/freshFor``: a read that hangs or fails must not leave an old
/// clear answer authorizing an install over a turn that started since (review of #47272 at 4ac735af).
@MainActor struct UpdateAgentActivityFreshnessTests {
    private final class Clock {
        var now = ContinuousClock.now
    }

}
