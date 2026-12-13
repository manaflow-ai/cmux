import AppKit
@testable import CmuxNextAgentPane
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Cmd-W onto a tab never shown kept the closed tab's content, then showed the next tab's view with an empty page
/// area for two refreshes (films of a bench build, 2026-12-08). The pane's hold ended on the next page's own report
/// of its first frame, which is ahead of the page's pixels on the glass, and what waited for the closed tab (a web
/// page's close) ran in the turn after the hold's end, before the swap's own frame was committed. A hold whose
/// incoming view had never painted now ends a counted number of display frames after the report, and what waited for
/// the closed tab runs after the swap's frames. These tests count the steps; the frames are the tests' own, so
/// nothing here waits for a display.
@MainActor @Suite struct ClosedTabWaitsForGlassTests {
    /// A next tab's view that has not painted until ``paint()``.
    private final class Unpainted: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint = true
        /// It drew before and waits to draw again (at a new size): false for a tab never shown.
        var drewBefore = false
        var neverPainted: Bool { awaitsFirstPaint && !drewBefore }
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

    /// The display frames a hold or a closed tab asked to wait for: a test lets them come when it chooses.
    private final class Frames {
        /// One wait: how many frames it asked for, what runs when they came, and whether it was stopped.
        final class Wait {
            let count: Int
            let body: @MainActor () -> Void
            var stopped = false
            init(count: Int, body: @escaping @MainActor () -> Void) {
                self.count = count
                self.body = body
            }
        }

        var waits: [Wait] = []

        func wait(_ count: Int, _ body: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            let wait = Wait(count: count, body: body)
            waits.append(wait)
            return { wait.stopped = true }
        }

        /// The frames of every wait not stopped came.
        func come() {
            let due = waits.filter { !$0.stopped }
            waits = []
            due.forEach { $0.body() }
        }
    }

    private final class Rig {
        let tab = "closed"
        let clock = ManualClock()
        let holdClock = ManualClock()
        let keeps = ClosedTabKeeps()
        let hold = PanePaintHold(owner: "test.closed-tab.glass")
        let frames = Frames()
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let closed = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let next = Unpainted(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        /// How often the hold ended, and how often the work that takes the closed tab's content away ran.
        var ended = 0, ran = 0

        init() {
            keeps.clock = clock
            hold.clock = holdClock
            hold.glassFrames = PanePaintHold.pageGlassFrames
            hold.afterDisplayFrames = { [frames] _, count, body in frames.wait(count, body) }
            keeps.afterSwapShown = { [frames] body in _ = frames.wait(ClosedTabKeeps.swapFrames, body) }
            host.addSubview(closed)
        }

        func close(shown: Bool) -> Bool {
            keeps.keep(tab, view: closed, shown: shown, hold: hold) { [self] in ran += 1 }
        }

        /// The pane shows its next tab, which has not painted: its hold keeps the closed tab's view on screen.
        func beginHold() {
            host.addSubview(next)
            hold.begin(outgoing: closed, incoming: next, in: host, release: { $0.isHidden = true }, ended: { [self] in ended += 1 })
        }

        func turns() async {
            for _ in 0..<50 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(5))
            for _ in 0..<50 { await Task.yield() }
        }

        func untilRan(_ count: Int) async {
            for _ in 0..<2_000 where ran < count { try? await Task.sleep(for: .milliseconds(1)) }
        }
    }

    /// A next tab never shown reports its first frame: the hold ends 0 times on the report, asks once for
    /// ``PanePaintHold/pageGlassFrames`` display frames, and ends once when those came.
    @Test func aHoldOnATabNeverShownEndsCountedFramesAfterItsReport() {
        let rig = Rig()
        rig.beginHold()

        rig.next.paint()

        #expect(rig.ended == 0 && rig.hold.kept === rig.closed && !rig.closed.isHidden, "the hold ended on the page's report")
        #expect(rig.next.alphaValue == 0, "the next tab showed before its pixels could be on the glass")
        #expect(rig.frames.waits.map(\.count) == [PanePaintHold.pageGlassFrames], "asked for \(rig.frames.waits.map(\.count))")

        rig.frames.come()

        #expect(rig.ended == 1 && rig.hold.kept == nil && rig.closed.isHidden, "the hold did not end with its frames")
        #expect(rig.next.alphaValue == 1)
        rig.frames.come()
        #expect(rig.ended == 1, "the hold ended \(rig.ended) times")
    }

    /// A next tab that drew before and waits to draw again shows on its report, as before: it counts 0 frames.
    @Test func aHoldOnATabThatDrewBeforeEndsOnItsReport() {
        let rig = Rig()
        rig.next.drewBefore = true
        rig.beginHold()

        rig.next.paint()

        #expect(rig.ended == 1 && rig.hold.kept == nil && rig.next.alphaValue == 1)
        #expect(rig.frames.waits.isEmpty, "a tab that drew before waited for \(rig.frames.waits.map(\.count)) frames")
    }

    /// The hold's own limit stays the last resort: it ends a hold that counts frames, the count is stopped, and frames
    /// that come later end nothing a second time.
    @Test func theLimitEndsAHoldThatCountsFrames() async throws {
        let rig = Rig()
        rig.beginHold()
        rig.next.paint()
        let wait = try #require(rig.frames.waits.first)

        try await rig.holdClock.waitForSleeper()
        rig.holdClock.advance(by: PanePaintHold.limit)
        for _ in 0..<2_000 where rig.ended == 0 { try? await Task.sleep(for: .milliseconds(1)) }

        #expect(rig.ended == 1 && rig.hold.kept == nil, "the limit did not end a hold that waited for frames")
        #expect(wait.stopped, "the count went on after the hold ended")
        wait.body()
        #expect(rig.ended == 1, "the hold ended \(rig.ended) times")
    }

    /// A newer swap takes the hold over while it counts frames: the count is stopped, and its frames end nothing.
    @Test func aHandOffStopsTheCount() throws {
        let rig = Rig()
        rig.beginHold()
        rig.next.paint()
        let wait = try #require(rig.frames.waits.first)

        rig.hold.handOff(remove: { $0.removeFromSuperview() })

        #expect(wait.stopped)
        wait.body()
        #expect(rig.ended == 0 && !rig.closed.isHidden, "frames of a hold that was handed on ended the next one")
    }

    /// What waited for the closed tab runs 0 times in the turns after the swap, and once when the swap's frames came.
    @Test func theWorkOfAClosedTabRunsOnceAfterTheSwapsFrames() async {
        let rig = Rig()
        #expect(rig.close(shown: true))

        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        await rig.turns()
        #expect(rig.ran == 0, "the work ran before the swap's frame")
        #expect(rig.keeps.keeps(rig.tab))
        #expect(rig.frames.waits.map(\.count) == [ClosedTabKeeps.swapFrames], "asked for \(rig.frames.waits.map(\.count))")
        rig.frames.come()
        #expect(rig.ran == 1 && !rig.keeps.keeps(rig.tab), "the work ran \(rig.ran) times")
    }

    /// The whole close onto a tab never shown: the report, the hold's frames, the swap, the swap's frames, the work.
    /// The work runs 0 times until the last of them, then once.
    @Test func aCloseOntoATabNeverShownTakesTheContentAwayLast() async {
        let rig = Rig()
        #expect(rig.close(shown: true))
        rig.beginHold()
        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        rig.next.paint()
        await rig.turns()
        #expect(rig.ran == 0 && rig.ended == 0 && !rig.closed.isHidden, "the closed tab went on the page's report")

        rig.frames.come() // the hold's frames: the swap
        #expect(rig.ended == 1 && rig.closed.isHidden)
        await rig.turns()
        #expect(rig.ran == 0, "the work ran in the turn after the swap, before its frame")

        rig.frames.come() // the swap's frames
        #expect(rig.ran == 1 && !rig.keeps.keeps(rig.tab), "the work ran \(rig.ran) times")
    }

    /// A window that gives no frame after the swap does not keep the close waiting: the work runs once when the
    /// slack passed, and frames that come later run nothing a second time.
    @Test func noFrameAfterTheSwapLetsTheTabGoAtTheSlack() async throws {
        let rig = Rig()
        #expect(rig.close(shown: true))
        rig.keeps.swapped(rig.tab, view: rig.closed, hold: rig.hold)

        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: ClosedTabKeeps.slack - .milliseconds(1))
        await rig.turns()
        #expect(rig.ran == 0, "the work ran before the slack")
        rig.clock.advance(by: .milliseconds(1))
        await rig.untilRan(1)

        #expect(rig.ran == 1, "a close waited for a frame that never came")
        rig.frames.come()
        #expect(rig.ran == 1, "the work ran \(rig.ran) times")
    }
}
