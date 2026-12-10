@testable import CmuxNextAgentPane
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// When the spare pool closes the closed New Tab pages it holds over its capacity (`AgentPaneSpareSurplus`): never
/// in the turn a page came back in (a tab close's own turn), never a fixed time after it, but once they stayed
/// `keep` and the app rested, and one page per turn. Each close tears down a page and its window (113 and 161 ms of
/// main thread in a loaded app, hitches-2212): before, the retirer did it 500 ms after every close, whatever the
/// person did then.
@MainActor @Suite struct AgentPaneSpareSurplusTests {
    @MainActor private final class Pool {
        var over = 0
        var closed = 0
        var busy = false
    }

    private static let quiet = Duration.milliseconds(750), keep = Duration.seconds(30)

    private func make(_ rig: ParkedTurnsRig, _ pool: Pool) -> (AgentPaneSpareSurplus, AgentPaneParkedWork) {
        let work = AgentPaneParkedWork(owner: "AgentPaneSpareSurplusTests", on: rig.work, clock: rig.clock, quiet: { Self.quiet }, held: { pool.busy })
        let surplus = AgentPaneSpareSurplus(on: work, clock: rig.clock) {
            guard pool.over > 0 else { return false }
            pool.over -= 1
            pool.closed += 1
            return true
        }
        surplus.keep = Self.keep
        return (surplus, work)
    }

    /// The count: with one page over capacity or two, a close's turn closes none, the frames after it close none, the
    /// time until `keep` closes none, and then each page takes a turn of its own.
    @Test(arguments: [1, 2]) func pagesOverCapacityAreClosedOnePerTurnAtRestAfterTheirKeep(pages: Int) async throws {
        let rig = ParkedTurnsRig(), pool = Pool()
        let (surplus, work) = make(rig, pool)
        for _ in 0..<pages {
            pool.over += 1
            surplus.returned()
        }
        #expect(pool.closed == 0, "a page was closed in the turn it came back in")
        await rig.frames(8)
        #expect(pool.closed == 0 && !rig.asking, "a page was closed, or a frame asked for, right after it came back")

        try await rig.advance(by: Self.keep - .milliseconds(1))
        await rig.frames(8)
        #expect(pool.closed == 0 && !work.isPending, "a page was closed before its keep ended")

        // The keep ends: a turn at rest is asked for, and each page is closed in a turn of its own.
        rig.clock.advance(by: .milliseconds(1))
        let turns = work.counts.turns
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(pool.closed == pages && pool.over == 0, "\(pool.closed) of \(pages) pages closed")
        #expect(surplus.retired == pages)
        // One turn per page, and one that finds none left.
        #expect(work.counts.turns == turns + pages + 1, "\(work.counts)")
        #expect(!surplus.isPending && !rig.asking, "the surplus still waits with no page over capacity")
    }

    /// While the app is busy (input not rested, an open in flight, a layout motion) no page is closed, however long
    /// its keep ended ago.
    @Test func noPageIsClosedWhileTheAppIsBusy() async throws {
        let rig = ParkedTurnsRig(), pool = Pool()
        let (surplus, work) = make(rig, pool)
        pool.over = 1
        surplus.returned()
        try await rig.advance(by: Self.keep)
        pool.busy = true
        for _ in 0..<3 {
            try await rig.advance(by: Self.quiet)
            await rig.frames(4)
            #expect(pool.closed == 0 && !rig.asking, "a page was closed, or frames were asked for, while the app was busy")
        }
        pool.busy = false
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(pool.closed == 1, "the page over capacity was never closed once the app rested: \(work.counts)")
    }

    /// A page that comes back while others wait starts the keep again for all of them: a person who opens and closes
    /// tabs keeps their pages.
    @Test func anotherClosedPageStartsTheKeepAgain() async throws {
        let rig = ParkedTurnsRig(), pool = Pool()
        let (surplus, work) = make(rig, pool)
        pool.over = 1
        surplus.returned()
        try await rig.advance(by: Self.keep - .seconds(1))
        pool.over = 2
        surplus.returned()
        try await rig.advance(by: .seconds(2))
        await rig.frames(8)
        #expect(pool.closed == 0 && !work.isPending, "the first page's keep closed a page after another came back")
        try await rig.advance(by: Self.keep - .seconds(2))
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(pool.closed == 2)
    }

    /// A Cmd-T that takes the pages back before their keep ends leaves nothing to close: the turn finds none.
    @Test func pagesTakenBackBeforeTheirKeepEndsAreNotClosed() async throws {
        let rig = ParkedTurnsRig(), pool = Pool()
        let (surplus, _) = make(rig, pool)
        pool.over = 1
        surplus.returned()
        pool.over = 0 // a Cmd-T took it
        try await rig.advance(by: Self.keep)
        try await rig.advance(by: Self.quiet)
        try await rig.runQueued()
        #expect(pool.closed == 0 && surplus.retired == 0 && !surplus.isPending)
    }

    /// The pool dropped its pages (memory pressure, its last window closed): nothing waits.
    @Test func aDropEndsTheWait() async throws {
        let rig = ParkedTurnsRig(), pool = Pool()
        let (surplus, work) = make(rig, pool)
        pool.over = 1
        surplus.returned()
        surplus.cancel()
        #expect(!surplus.isPending && !work.isPending)
        await rig.frames(8)
        #expect(pool.closed == 0 && !rig.asking)
    }
}
