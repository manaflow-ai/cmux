@testable import CmuxNextTerminal
import CmuxNextTerminalGeometry
import CmuxNextWakeupsTestSupport
import Testing

/// Feedback reveal-resize-bounce: a revealed terminal reported the grid of its predicted size (53x205) at once, then its
/// layout's grid (54x208, the grid the PTY already had): the program saw 54x208, 53x205, 54x208 within 5-60 ms, and one
/// that reads its size late (an attached Claude Code session) saw no change and kept rows the smaller size moved. The
/// predicted grid now waits for the layout (``TerminalGridReportCoalescer/viewRevealed(_:forced:)``), whose grid takes
/// its place and, equal to the PTY's grid, sends nothing. The rig is ``TerminalGridReportCoalescerTests``'s.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TerminalGridReportCoalescerRevealTests {
    typealias Rig = TerminalGridReportCoalescerTests.Rig
    static let frame = TerminalGridReportCoalescerTests.frame

    static func grid(_ columns: Int, _ rows: Int = 24) -> TerminalGridSize {
        TerminalGridReportCoalescerTests.grid(columns, rows)
    }

    /// A revealed terminal reported the grid of its predicted size (53x205) at once, then its layout's grid (54x208, the
    /// grid the PTY already had): the program saw 54x208, 53x205, 54x208 within 5-60 ms, and one that reads its size
    /// late (an attached Claude Code session) saw no change and kept rows the smaller size moved. The predicted grid now
    /// waits; the layout's grid in the same refresh takes its place and, equal to the PTY's grid, sends nothing.
    @Test func aRevealBounceBackToThePTYsGridInsideOneRefreshSendsNothing() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = TerminalGridSize(columns: 208, rows: 54), predicted = TerminalGridSize(columns: 205, rows: 53)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewRevealed(predicted)
        #expect(rig.sent.grids == [had], "the predicted grid went before its layout: \(rig.sent.grids)")
        rig.coalescer.reportAtRest(had)
        #expect(!rig.coalescer.isWaiting, "the predicted grid still waits after the layout's grid")
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had], "the PTY saw a bounce (one SIGWINCH per entry after the first): \(rig.sent.grids)")
    }

    /// The same bounce with no frames running (a window with no presenter yet): the layout's grid still replaces the
    /// predicted one, and the 25 ms backstop sends nothing later.
    @Test func aRevealBounceWithNoFramesRunningSendsNothing() async throws {
        let rig = Rig()
        let had = Self.grid(208, 54), predicted = Self.grid(205, 53)
        rig.coalescer.reportNow(had)
        rig.coalescer.viewRevealed(predicted)
        rig.coalescer.reportAtRest(had)
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had], "a bounce reached the PTY: \(rig.sent.grids)")
    }

    /// A real resize on reveal still goes: a terminal shown at a new size (the window grew while it was parked) whose
    /// layout keeps that size sends its grid at the next refresh, once; one whose layout lands at a third size sends
    /// that size at once, and never the predicted one.
    @Test func aRealResizeOnRevealStillGoesOnce() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = Self.grid(208, 54), grown = Self.grid(230, 60)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewSized(grown, waitsForRefresh: true)
        #expect(rig.sent.grids == [had])
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        #expect(rig.sent.grids == [had, grown], "the revealed size did not reach the PTY at the next refresh: \(rig.sent.grids)")
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        let predicted = Self.grid(220, 58), laidOut = Self.grid(222, 59)
        rig.coalescer.viewSized(predicted, waitsForRefresh: true)
        rig.coalescer.reportAtRest(laidOut)
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had, grown, laidOut], "the layout's grid did not replace the predicted one: \(rig.sent.grids)")
    }

    /// A refresh between a reveal and its layout does not send the predicted grid: the layout's grid replaces it
    /// (a dev build sent 87x100 then 88x103 2 ms apart on one reveal in 18 when a refresh ended the reveal's window).
    @Test func aRefreshBeforeTheRevealsLayoutDoesNotSendThePrediction() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = Self.grid(103, 88), predicted = Self.grid(100, 87)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewRevealed(predicted)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        #expect(rig.sent.grids == [had], "a refresh sent the predicted grid before its layout: \(rig.sent.grids)")
        rig.coalescer.reportAtRest(had)
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had], "the PTY saw a bounce: \(rig.sent.grids)")
    }

    /// A predicted grid no layout replaces still goes: the backstop sends it once.
    @Test func aRevealedGridNoLayoutReplacesGoesAtTheBackstop() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = Self.grid(103, 88), grown = Self.grid(110, 90)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewRevealed(grown)
        ticks.refresh()
        #expect(rig.sent.grids == [had])
        if rig.coalescer.isWaiting, rig.clock.sleeperCount == 0 { try await rig.clock.waitForSleeper() }
        rig.clock.advance(by: TerminalGridReportCoalescer.defaultInterval)
        await rig.settle()
        #expect(rig.sent.grids == [had, grown], "the revealed grid never reached the PTY: \(rig.sent.grids)")
    }

    /// A reveal that owes a forced report sends the layout's grid as that report, never the predicted one: the PTY
    /// gets its grid again (a new surface, an ownership change) and sees no bounce.
    @Test func aForcedRevealSendsTheLayoutsGridNotThePrediction() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = Self.grid(103, 88), predicted = Self.grid(100, 87)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewRevealed(predicted, forced: true)
        ticks.refresh()
        #expect(rig.sent.grids == [had], "the predicted grid went: \(rig.sent.grids)")
        rig.coalescer.reportAtRest(had)
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had, had], "the forced report was not the layout's grid, once: \(rig.sent.grids)")
    }

    /// The case the coalescer's at-once rule protects stays: a size that shows (a key spring) bouncing inside one
    /// refresh (34, 35, 34 columns) still reaches the PTY as two resizes, the first at once (RESIZE P0 7).
    @Test func aBounceOfSizesThatShowStillReachesThePTY() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        rig.coalescer.reportNow(Self.grid(34))
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewSized(Self.grid(35))
        rig.coalescer.viewSized(Self.grid(34))
        #expect(rig.sent.grids == [Self.grid(34), Self.grid(35)], "the first grid of the refresh did not go at once")
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        #expect(rig.sent.grids == [Self.grid(34), Self.grid(35), Self.grid(34)], "the bounce back did not go at the next refresh")
    }

    /// With no just-shown grid waiting, a grid at rest is the forced report it was (`reportNow`).
    @Test func aGridAtRestWithNothingWaitingIsSentAsBefore() {
        let rig = Rig()
        rig.coalescer.reportNow(Self.grid(80))
        rig.coalescer.reportAtRest(Self.grid(80))
        #expect(rig.sent.grids == [Self.grid(80), Self.grid(80)])
    }

    /// A layout at rest while a key spring's just-shown grid waits for its refresh (RESIZE P0 8): the layout's grid takes
    /// its place and goes once, deduped against the PTY's grid; the spring's grid never goes, and the next refresh sends
    /// nothing more.
    @Test func aLayoutAtRestDuringAKeySpringsWaitSendsOnlyTheLayoutsGrid() async throws {
        let rig = Rig(ticking: true)
        let ticks = try #require(rig.ticks)
        let had = Self.grid(80), spring = Self.grid(84), laidOut = Self.grid(86)
        rig.coalescer.reportNow(had)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        ticks.refresh()
        rig.coalescer.viewSized(spring, waitsForRefresh: true)
        #expect(rig.sent.grids == [had], "the spring's just-shown grid went before its refresh")
        rig.coalescer.reportAtRest(laidOut)
        #expect(rig.sent.grids == [had, laidOut], "the layout's grid did not go at once: \(rig.sent.grids)")
        #expect(!rig.coalescer.isWaiting)
        rig.clock.advance(by: Self.frame)
        ticks.refresh()
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had, laidOut], "the spring's grid reached the PTY after the layout: \(rig.sent.grids)")

        // The same with the layout landing at the PTY's grid: nothing goes.
        rig.coalescer.viewSized(spring, waitsForRefresh: true)
        rig.coalescer.reportAtRest(laidOut)
        rig.clock.advance(by: .milliseconds(100))
        await rig.drain()
        #expect(rig.sent.grids == [had, laidOut], "a layout at the PTY's grid sent it again: \(rig.sent.grids)")
    }
}
