import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import Testing

/// Cmd-T, Cmd-W of the untouched page, Cmd-T (Aziz's film of 2026-12-07 22:57, presses 2 and 3: the last Cmd-T held
/// the old page for 500 ms, then showed an empty one for 550 ms).
///
/// Before: by the time the page closed, the pool had made its next page, so the closed one was refused ("slot full")
/// and torn down 500 ms later, in the frames of whatever came next; the Cmd-T after it got the pool's young page or
/// none. Now the closed page comes back over the pool's own, both are there for the next Cmd-Ts, and the pool makes
/// no page while it holds them.
///
/// The rig is `NewTabSparePressureTests`' (a pool of a window's own, inert painted pages standing in for WebKit's).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct NewTabClosedPageComesBackTests {
    @Test func aClosedUntouchedPageComesBackWhileThePoolHoldsItsOwn() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let (pool, record) = (rig.pool, rig.record)
            let shown = try #require(rig.cmdT(), "fixture: no spare for the first Cmd-T")
            await NewTabSparePressureTests.until { pool.spare != nil }
            try #require(pool.spares.count == 1 && pool.spares.first !== shown, "fixture: the pool did not make its next page (\(pool.slot.journal.lines))")
            let made = record.made.count

            // Cmd-W of the untouched page: the pool holds its own page, and takes this one back all the same.
            #expect(pool.recycle(shown), "the pool refused the closed untouched page: \(pool.lastRecycleRefusal ?? "no reason")")
            #expect(pool.spares.count == 2, "\(pool.slot.journal.lines)")
            #expect(pool.spares.contains { $0 === shown })
            #expect(shown.superview === pool.parking, "the closed page left the window")

            // The next two Cmd-T each find a painted page, with no page made for them.
            let first = try #require(rig.cmdT(), "the Cmd-T after the close found no page"), second = try #require(rig.cmdT(), "the second Cmd-T found no page")
            #expect(first !== second && first.model.hasPainted && second.model.hasPainted)
            #expect(record.made.count == made, "the pool made \(record.made.count - made) page(s) while it held a closed one")
            #expect(pool.slot.journal.lines.filter { $0.hasPrefix("refused") }.isEmpty, "\(pool.slot.journal.lines)")
        }
    }

    /// The pool keeps two closed pages over its own and no more: the third close in a row is refused, as before.
    @Test func closedPagesPastThePoolsRoomAreRefused() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let pool = rig.pool
            var shown: [AgentPaneView] = []
            for press in 1...3 {
                shown.append(try #require(rig.cmdT(), "fixture: no spare for Cmd-T \(press)"))
                await NewTabSparePressureTests.until { pool.spare != nil }
            }
            try #require(pool.spares.count == 1, "fixture: the pool did not make its next page")
            #expect(pool.recycle(shown[0]) && pool.recycle(shown[1]), "\(pool.lastRecycleRefusal ?? "no reason")")
            #expect(!pool.recycle(shown[2]), "the pool took back a third closed page over its own")
            #expect(pool.lastRecycleRefusal == "slot full")
            #expect(pool.spares.count == 3)
        }
    }
}
