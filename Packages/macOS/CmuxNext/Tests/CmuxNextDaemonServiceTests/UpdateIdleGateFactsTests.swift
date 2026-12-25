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
    private func census(drafts: Int = 0, workingBelow: Int = 0, inTurn: Int = 0, known: Bool) -> AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus(live: 2, inTurn: inTurn)
        census.drafts = drafts
        census.workingBelow = workingBelow
        census.idleFactsKnown = known
        return census
    }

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

    private static func environment() -> AcpmuxEnvironment {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("uaf-\(UUID().uuidString.prefix(8))", isDirectory: true)
        return AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                                 socketPath: home.appendingPathComponent("acpmux.sock").path,
                                 daemonArguments: [], childEnvironment: [:])
    }

    private static func clear() -> AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus()
        census.idleFactsKnown = true
        return census
    }

    @Test func aClearCensusExpiresWhenNoNewAnswerComes() {
        let clock = Clock()
        let activity = UpdateAgentActivity(environment: Self.environment(), clock: { clock.now })
        #expect(activity.census == nil)
        activity.record(Self.clear())
        #expect(activity.census != nil)
        // The next reads hang: the clear answer stands only until it is too old.
        clock.now += UpdateAgentActivity.freshFor - .milliseconds(1)
        #expect(activity.census != nil)
        clock.now += .milliseconds(1)
        #expect(activity.census == nil)
        #expect(UpdateIdleGate.agentFacts(census: activity.census, blockers: .empty, newChatDrafts: 0) == nil)
    }

    @Test func aFailedReadDropsTheLastAnswer() {
        let clock = Clock()
        let activity = UpdateAgentActivity(environment: Self.environment(), clock: { clock.now })
        activity.record(Self.clear())
        activity.record(nil)
        #expect(activity.census == nil)
    }

    @Test func noAcpmuxIsAKnownEmptyCensus() throws {
        let activity = UpdateAgentActivity(environment: nil)
        let census = try #require(activity.census)
        #expect(census.idleFactsKnown)
        #expect(census.inTurn == 0 && census.drafts == 0 && census.workingBelow == 0)
    }

    private nonisolated static func holdingDrafts(_ count: Int = 1) -> AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus(live: 1)
        census.drafts = count
        census.idleFactsKnown = true
        return census
    }

    /// When the connected `_acpmux/watch` push stream supplies a live census, UpdateAgentActivity
    /// serves it directly and never opens fallback `_acpmux/sessions` polls across 60 ticks/min.
    @Test func liveWatchCensusEliminatesFallbackPolling() async {
        let clock = Clock()
        let reads = Counter()
        var live: AcpmuxSessionCensus? = Self.holdingDrafts(3)
        let activity = UpdateAgentActivity(
            environment: Self.environment(),
            clock: { clock.now },
            liveCensus: { _ in live },
            readCensus: { _ in
                reads.increment()
                return Self.holdingDrafts(3)
            }
        )
        for _ in 0..<60 {
            let blockers = activity.applying(to: .empty)
            #expect(!blockers.daemonStateUnavailable)
            #expect(activity.census?.drafts == 3)
            clock.now += .seconds(1)
        }
        await Task.yield()
        #expect(reads.count == 0, "live push census must never poll _acpmux/sessions")

        // When the watch drops, fallback polling takes over cleanly.
        live = nil
        let blockers = activity.applying(to: .empty)
        #expect(blockers.daemonStateUnavailable)
        for _ in 0..<50 where reads.count == 0 { await Task.yield() }
        #expect(reads.count == 1)
    }

    /// When fallback polling runs while an unsent draft holds the update, reads are spaced by
    /// `holdRefreshInterval` (15 s) instead of 1 Hz, and the holding census does not flicker to nil.
    @Test func fallbackPollingSpacesHoldingDraftReads() async {
        let clock = Clock()
        let reads = Counter()
        let activity = UpdateAgentActivity(
            environment: Self.environment(),
            clock: { clock.now },
            liveCensus: { _ in nil },
            readCensus: { _ in
                reads.increment()
                return Self.holdingDrafts(2)
            }
        )
        // First read fires immediately.
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where activity.census == nil { await Task.yield() }
        #expect(reads.count == 1)
        #expect(activity.census?.drafts == 2)

        // 14 more 1-second ticks: zero additional reads and no flicker to unknown.
        for _ in 1..<15 {
            clock.now += .seconds(1)
            let blockers = activity.applying(to: .empty)
            #expect(!blockers.daemonStateUnavailable)
            #expect(activity.census?.drafts == 2)
        }
        await Task.yield()
        #expect(reads.count == 1)

        // At t=15s, one refresh fires.
        clock.now += .seconds(1)
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where reads.count < 2 { await Task.yield() }
        #expect(reads.count == 2)
    }

    /// Failed fallback reads back off exponentially (`1s, 2s, 4s, ...`) instead of hammering a dead
    /// or hung daemon every second.
    @Test func fallbackPollingBacksOffAfterFailures() async {
        let clock = Clock()
        let reads = Counter()
        let activity = UpdateAgentActivity(
            environment: Self.environment(),
            clock: { clock.now },
            liveCensus: { _ in nil },
            readCensus: { _ in
                reads.increment()
                return nil
            }
        )
        // t=0: attempt 1 fails -> next wait 1s
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where reads.count < 1 { await Task.yield() }
        #expect(reads.count == 1)

        // t=1s: attempt 2 fails -> next wait 2s
        clock.now += .seconds(1)
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where reads.count < 2 { await Task.yield() }
        #expect(reads.count == 2)

        // t=2s: still inside 2s backoff -> no read
        clock.now += .seconds(1)
        _ = activity.applying(to: .empty)
        await Task.yield()
        #expect(reads.count == 2)

        // t=3s: backoff elapsed -> attempt 3 fails -> next wait 4s
        clock.now += .seconds(1)
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where reads.count < 3 { await Task.yield() }
        #expect(reads.count == 3)

        // t=6s: still inside 4s backoff -> no read
        clock.now += .seconds(3)
        _ = activity.applying(to: .empty)
        await Task.yield()
        #expect(reads.count == 3)

        // t=7s: attempt 4
        clock.now += .seconds(1)
        _ = activity.applying(to: .empty)
        for _ in 0..<50 where reads.count < 4 { await Task.yield() }
        #expect(reads.count == 4)
    }

    private nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }
}
