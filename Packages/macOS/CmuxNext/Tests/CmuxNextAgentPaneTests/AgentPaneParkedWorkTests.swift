@testable import CmuxNextAgentPane
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// When the spare pool works on its parked pages (`AgentPaneParkedWork`): never in the turn of the request, once
/// however many requests came, only after the app rested, and one piece per turn. Before, the pool fitted its parked
/// page 120 ms after every pane layout change and in a Cmd-T's own turn: 50 to 170 ms of main thread for a page
/// nobody sees, in the frames of a tab open or close (scroll lane, 2026-12-08).
@MainActor @Suite struct AgentPaneParkedWorkTests {
    @MainActor private final class Seen {
        var ran: [String] = []
        var held = false
    }

    private static let quiet = Duration.milliseconds(750)

    private func make(_ rig: ParkedTurnsRig, _ seen: Seen) -> AgentPaneParkedWork {
        AgentPaneParkedWork(owner: "AgentPaneParkedWorkTests", on: rig.work, clock: rig.clock, quiet: { Self.quiet }, held: { seen.held })
    }

    /// The count the task asks for: one earlier request or fifty leave the same single turn, and none of them runs
    /// anything in its own turn or in the frames after it.
    @Test(arguments: [1, 50]) func anyNumberOfRequestsLeaveOneTurnAtRest(requests: Int) async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        for index in 0..<requests { work.schedule("fit") { seen.ran.append("fit \(index)") } }
        #expect(seen.ran.isEmpty, "a request ran its work in the caller's turn")
        await rig.frames(8)
        #expect(seen.ran.isEmpty && !rig.asking, "work ran, or a frame was asked for, before the app rested")

        try await rig.advance(by: Self.quiet - .milliseconds(1))
        await rig.frames(8)
        #expect(seen.ran.isEmpty, "work ran before the quiet ended")

        rig.clock.advance(by: .milliseconds(1))
        try await rig.runQueued()
        #expect(seen.ran == ["fit \(requests - 1)"], "one turn, with the last request's work: \(seen.ran)")
        #expect(work.counts.turns == 1 && work.counts.requests == requests, "\(work.counts)")
        #expect(!work.isPending)
    }

    /// A request during the wait does not start a timer of its own: the deadline waits only the rest of its quiet.
    @Test func aRequestDuringTheWaitWaitsTheRestOfItsQuiet() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        work.schedule("fit") { seen.ran.append("first") }
        try await rig.advance(by: .milliseconds(500))
        work.schedule("fit") { seen.ran.append("second") }
        #expect(rig.clock.sleeperCount == 1, "a request during the wait armed another timer")

        // The first deadline: 250 ms after the second request, so 500 ms more.
        rig.clock.advance(by: .milliseconds(250))
        try await rig.advance(by: .milliseconds(499))
        await rig.frames(8)
        #expect(seen.ran.isEmpty && work.counts.waits == 1, "ran \(seen.ran), \(work.counts)")

        rig.clock.advance(by: .milliseconds(1))
        try await rig.runQueued()
        #expect(seen.ran == ["second"])
    }

    /// While the app is busy (the pool: input not rested, an open in flight, a layout motion) no turn runs, and the
    /// work is not asked for every frame: it waits one quiet at a time.
    @Test func workWaitsWhileTheAppIsBusy() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        seen.held = true
        work.schedule("fit") { seen.ran.append("fit") }
        for _ in 0..<3 {
            try await rig.advance(by: Self.quiet)
            await rig.frames(4)
            #expect(seen.ran.isEmpty && !rig.asking, "a turn ran, or frames were asked for, while the app was busy")
        }
        #expect(work.counts.waits == 3, "\(work.counts)")

        seen.held = false
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(seen.ran == ["fit"])
    }

    /// An action between the deadline and the frame its turn runs in: the rest starts over, with the newer work.
    @Test func anActionBeforeTheTurnsFrameStartsTheRestOver() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        work.schedule("fit") { seen.ran.append("old") }
        try await rig.advance(by: Self.quiet)
        try await rig.asked()
        work.schedule("fit") { seen.ran.append("new") }
        try rig.drain()
        #expect(seen.ran.isEmpty, "the turn ran in the frames after an action: \(seen.ran)")

        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(seen.ran == ["new"])
    }

    /// One piece per turn, in the order asked; work a turn leaves for later (the next split size) goes on without a
    /// new wait while nothing happened.
    @Test func eachPieceTakesItsOwnTurnAndFollowUpsNeedNoNewWait() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        work.schedule("fit") {
            seen.ran.append("fit")
            work.schedule("prefetch", pushingBack: false) { seen.ran.append("render 1") }
        }
        work.schedule("covers") { seen.ran.append("covers") }
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(seen.ran == ["fit", "covers", "render 1"], "\(seen.ran)")
        #expect(work.counts.turns == 3, "\(work.counts)")
        #expect(rig.clock.sleeperCount == 0, "a follow-up of a turn at rest waited again")
    }

    /// A follow-up asked for while the app is busy, or after an action, waits like any request.
    @Test func aFollowUpAfterAnActionWaits() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        work.schedule("fit") { seen.ran.append("fit") }
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        work.schedule("action") { seen.ran.append("action") } // a tab opened
        work.schedule("prefetch", pushingBack: false) { seen.ran.append("render") }
        await rig.frames(8)
        #expect(seen.ran == ["fit"] && !rig.asking, "work ran in the frames after an action: \(seen.ran)")
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(seen.ran == ["fit", "action", "render"])
    }

    @Test func droppedWorkNeverRuns() async throws {
        let rig = ParkedTurnsRig(), seen = Seen()
        let work = make(rig, seen)
        work.schedule("fit") { seen.ran.append("fit") }
        work.schedule("prefetch") { seen.ran.append("prefetch") }
        #expect(work.waits(for: "fit") && work.waits(for: "prefetch"))
        work.cancel("fit")
        #expect(!work.waits(for: "fit") && work.isPending)
        work.cancelAll()
        #expect(!work.isPending)
        await rig.frames(8)
        #expect(seen.ran.isEmpty && !rig.asking)
    }
}
