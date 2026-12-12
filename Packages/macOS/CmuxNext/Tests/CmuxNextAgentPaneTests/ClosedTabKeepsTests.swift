import AppKit
@testable import CmuxNextAgentPane
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Cmd-W onto a tab that has not painted left the pane's page area empty until that tab drew: the close let the closed
/// tab's content go in its own turn, so the pane had nothing to keep (film of 2026-12-07). What takes a closed tab's
/// content away now waits in ``ClosedTabKeeps`` while the pane still shows that tab: until the pane swapped to its
/// next tab, and then until the paint hold that keeps the closed tab's view ended. These tests count how often that
/// work runs and at which step, with the pane's real ``PanePaintHold``; the limits run on the tests' clocks, so
/// nothing here waits for time to pass.
@MainActor @Suite struct ClosedTabKeepsTests {
    /// A next tab's view that has not painted until ``paint()``.
    private final class Unpainted: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint = true
        private var waiting: [() -> Void] = []

        func whenFirstPainted(_ body: @escaping () -> Void) {
            guard awaitsFirstPaint else { return body() }
            waiting.append(body)
        }

        func paint() {
            awaitsFirstPaint = false
            let ready = waiting
            waiting = []
            ready.forEach { $0() }
        }
    }

    private final class Rig {
        let tab = "closed"
        let clock = ManualClock()
        let keeps = ClosedTabKeeps()
        let hold = PanePaintHold(owner: "test.closed-tab.paint-hold")
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let closed = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let next = Unpainted(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        /// How often the work that takes the closed tab's content away ran.
        var ran = 0

        init() {
            keeps.clock = clock
            hold.clock = ManualClock() // the hold's own limit never passes here
            host.addSubview(closed)
        }

        /// The close, in the key's turn: whether the closed tab is kept.
        func close(shown: Bool) -> Bool {
            keeps.keep(tab, view: closed, shown: shown, hold: hold) { [self] in ran += 1 }
        }

        /// The pane shows its next tab, which has not painted: its hold keeps the closed tab's view on screen.
        func beginHold() {
            host.addSubview(next)
            hold.begin(outgoing: closed, incoming: next, in: host, release: { $0.isHidden = true })
        }

        /// Lets work queued for a later turn run, when there is any.
        func turns() async {
            for _ in 0..<50 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(5))
            for _ in 0..<50 { await Task.yield() }
        }

        /// Waits (on the wall clock, 2 s at most) until the work ran `count` times.
        func untilRan(_ count: Int) async {
            for _ in 0..<2_000 where ran < count { try? await Task.sleep(for: .milliseconds(1)) }
        }
    }

    /// A close onto a tab that is painted: the pane swapped in the key's turn, nothing shows the closed tab, nothing is
    /// kept, and the caller goes on at once (as before this type).
    @Test func aClosedTabThatNothingShowsIsNotKept() async {
        let rig = Rig()

        #expect(!rig.close(shown: false))

        #expect(!rig.keeps.keeps(rig.tab))
        await rig.turns()
        #expect(rig.ran == 0, "work of a tab that was not kept ran from here: the caller runs it")
    }

    /// The pane still shows the closed tab, and its next tab had its frame when the pane swapped: the work runs once,
    /// in a turn after the swap, never inside it.
    @Test func afterASwapThatHoldsNothingTheWorkRunsOnceInALaterTurn() async {
        let rig = Rig()
        #expect(rig.close(shown: true))
        #expect(rig.keeps.keeps(rig.tab))
        await rig.turns()
        #expect(rig.ran == 0, "the closed tab's content was taken away while its pane still showed it")

        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        #expect(rig.ran == 0, "the work ran inside the pane's swap")
        await rig.untilRan(1)
        #expect(rig.ran == 1)
        #expect(!rig.keeps.keeps(rig.tab))
        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold) // a later swap of the pane finds nothing kept
        await rig.turns()
        #expect(rig.ran == 1, "the work ran \(rig.ran) times")
    }

    /// The main case: the next tab has not painted, so the pane's hold keeps the closed tab's view. The work runs 0
    /// times while that view shows, and once after the next tab's first frame.
    @Test func whileAHoldKeepsTheClosedTabsViewTheWorkWaitsForTheNextTabsFrame() async {
        let rig = Rig()
        #expect(rig.close(shown: true))

        rig.beginHold()
        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        await rig.turns()
        #expect(rig.ran == 0, "the closed tab's content was taken away under a next tab that has not painted")
        #expect(rig.keeps.keeps(rig.tab))
        #expect(rig.hold.kept === rig.closed && !rig.closed.isHidden)

        rig.next.paint()

        #expect(rig.hold.kept == nil && rig.closed.isHidden, "the hold did not end with the next tab's frame")
        #expect(rig.ran == 0, "the work ran inside the step that ended the hold")
        await rig.untilRan(1)
        #expect(rig.ran == 1)
        #expect(!rig.keeps.keeps(rig.tab))
    }

    /// The close reached this type after the pane swapped (a next tab that exists but has to draw again): the hold
    /// already keeps the closed tab's view, and the work waits for that hold all the same.
    @Test func aTabWhoseViewAHoldAlreadyKeepsWaitsForThatHold() async {
        let rig = Rig()
        rig.beginHold()

        #expect(rig.close(shown: false))

        await rig.turns()
        #expect(rig.ran == 0, "the closed tab's content was taken away while a hold still showed it")
        rig.next.paint()
        await rig.untilRan(1)
        #expect(rig.ran == 1)
    }

    /// The bound of the first step: a pane that never swaps (its workspace went out of sight) does not keep the close
    /// waiting: the work runs when the limit passed, not before.
    @Test func aPaneThatNeverSwapsLetsTheTabGoAtTheLimit() async throws {
        let rig = Rig()
        #expect(rig.close(shown: true))

        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: ClosedTabKeeps.limit - .milliseconds(1))
        await rig.turns()
        #expect(rig.ran == 0, "the work ran before the limit")
        rig.clock.advance(by: .milliseconds(1))

        await rig.untilRan(1)
        #expect(rig.ran == 1, "a close waited past the limit for a pane that never swapped")
        #expect(!rig.keeps.keeps(rig.tab))
    }

    /// The bound of the second step: a hold torn down drops what waited for its end (its pane went away). The work
    /// still runs, once, a little after the longest a hold lasts.
    @Test func aHoldTornDownStillLetsTheTabGo() async throws {
        let rig = Rig()
        #expect(rig.close(shown: true))
        rig.beginHold()
        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        rig.hold.cancel()

        await rig.turns()
        #expect(rig.ran == 0)
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: PanePaintHold.limit + ClosedTabKeeps.slack - .milliseconds(1))
        await rig.turns()
        #expect(rig.ran == 0, "the work ran before the hold's limit could have passed")
        rig.clock.advance(by: .milliseconds(1))
        await rig.untilRan(1)
        #expect(rig.ran == 1, "a close never went on after its pane's hold was torn down")
    }

    /// Two things wait for one closed tab (the daemon half of its close, and its page's own close): each runs once.
    @Test func everyWorkOfOneClosedTabRunsOnce() async {
        let rig = Rig(), other = Rig()
        #expect(rig.close(shown: true))
        #expect(rig.keeps.keep(rig.tab, view: rig.closed, shown: true, hold: rig.hold) { other.ran += 1 })

        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        await rig.untilRan(1)
        await rig.turns()
        #expect(rig.ran == 1 && other.ran == 1, "ran \(rig.ran) and \(other.ran) times")
    }
}
