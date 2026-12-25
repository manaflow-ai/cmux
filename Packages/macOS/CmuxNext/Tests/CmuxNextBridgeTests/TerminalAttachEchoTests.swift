import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// The grid a new attach's own stream announces counts as the daemon's grid (cmux-ad P0 2026-10-31, the R3 DEBUG-check
/// owner's reading). The attach's `.grid` step reaches the machine while the attach is pending, and only a live link's
/// announcement was kept: `announcedSize` stayed nil, so the claim the replay makes (`syncGeometry`) of the size the
/// daemon already has added an echo the daemon never sends, and `ResizeCoordinator` held the next resize for its echo
/// wait (30 frames).
struct TerminalAttachEchoTests {
    typealias Machine = TerminalAttachMachine<Int>

    @Test func invalidReportsDoNotReplaceAGridAndAHiddenMeasurementWaitsForVisibility() {
        let grid = CellSize(cols: 100, rows: 30)
        let measured = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 9, height: 18))
        var machine = Machine(initialSize: nil, targetSize: grid, claimsOnAttach: true)
        _ = machine.reduce(.start)
        _ = machine.reduce(.opened(5, attempt: 1))
        _ = machine.reduce(.gridAnnounced(5, grid))
        _ = machine.reduce(.replayDelivered(5))
        let invalid = machine.reduce(.resize(TerminalSizeReport(grid: CellSize(cols: 0, rows: 30))))
        #expect(invalid.isEmpty)
        #expect(machine.desiredSize == grid)
        _ = machine.reduce(.visibility(false))
        let hidden = machine.reduce(.resize(measured))
        #expect(hidden.isEmpty)
        let shown = machine.reduce(.visibility(true))
        #expect(shown == [.unhide(5), .report(5, measured)])
        _ = machine.reduce(.visibility(false))
        let unchanged = machine.reduce(.visibility(true))
        #expect(unchanged == [.unhide(5), .resendCellPixels(5)])
        #expect(machine.echoesDue.isEmpty)
    }

    @Test func promotionDuringReplayResendsTheCurrentScaleOnceWithoutClaiming() {
        let grid = CellSize(cols: 80, rows: 24)
        let measured = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 9, height: 18))
        var machine = Machine(initialSize: nil, claimsOnAttach: true)
        _ = machine.reduce(.resize(measured))
        _ = machine.reduce(.start)
        _ = machine.reduce(.opened(5, attempt: 1))
        _ = machine.reduce(.gridAnnounced(5, grid))
        _ = machine.reduce(.ownership(5, .elsewhere))
        let promoted = machine.reduce(.ownership(5, .sole))
        #expect(promoted.isEmpty)
        let replay = machine.reduce(.replayDelivered(5))
        #expect(replay == [.resendCellPixels(5)])
        let echoed = machine.reduce(.ownership(5, .sole))
        #expect(echoed.isEmpty && machine.claimed && machine.echoesDue.isEmpty)
    }

    @Test func theSameGridCanMoveBetweenOwnersWithDifferentCellSizes() {
        let grid = CellSize(cols: 80, rows: 24)
        let measured = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 9, height: 18))
        var machine = Machine(initialSize: nil, claimsOnAttach: true)
        _ = machine.reduce(.resize(measured))
        _ = machine.reduce(.start)
        _ = machine.reduce(.opened(5, attempt: 1))
        _ = machine.reduce(.gridAnnounced(5, grid))
        _ = machine.reduce(.ownership(5, .elsewhere))
        _ = machine.reduce(.replayDelivered(5))
        #expect(!machine.claimed)
        let focus = machine.reduce(.focused)
        #expect(focus == [.claim(5, measured)])
        _ = machine.reduce(.ownership(5, .sole))
        _ = machine.reduce(.ownership(5, .elsewhere))
        #expect(!machine.claimed)
        let stale = machine.reduce(.ownership(4, .sole))
        #expect(stale.isEmpty && !machine.claimed)
        let regained = machine.reduce(.ownership(5, .sole))
        #expect(regained == [.resendCellPixels(5)])
        #expect(machine.claimed && machine.echoesDue.isEmpty)
        let echoed = machine.reduce(.ownership(5, .sole))
        #expect(echoed.isEmpty)
        let shared = machine.reduce(.ownership(5, .shared))
        #expect(shared.isEmpty)
        let sole = machine.reduce(.ownership(5, .sole))
        #expect(sole == [.resendCellPixels(5)])
        #expect(machine.echoesDue.isEmpty)
    }

    @Test func scaleChangesDoNotTakeGeometryFromAnotherViewOrWaitForAnEcho() {
        let grid = CellSize(cols: 100, rows: 30)
        let first = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 9, height: 18))
        let twice = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 18, height: 36))
        var machine = Machine(initialSize: nil, claimsOnAttach: true)
        _ = machine.reduce(.resize(first))
        let opening = machine.reduce(.start)
        #expect(opening == [.open(attempt: 1, size: first)])
        _ = machine.reduce(.opened(5, attempt: 1))
        _ = machine.reduce(.gridAnnounced(5, grid))
        _ = machine.reduce(.replayDelivered(5))
        #expect(machine.claimed)
        _ = machine.reduce(.gridAnnounced(5, CellSize(cols: 80, rows: 24)))
        let scale = machine.reduce(.resize(twice))
        #expect(scale == [.report(5, twice)])
        let repeated = machine.reduce(.resize(twice))
        #expect(repeated.isEmpty)
        #expect(!machine.claimed)
        #expect(machine.echoesDue.isEmpty)
        let focus = machine.reduce(.focused)
        #expect(focus == [.claim(5, twice)])
        #expect(machine.echoesDue == [grid])
        let retry = machine.reduce(.ended(5, .overflow))
        #expect(retry.contains(.open(attempt: 2, size: twice)))
    }

    @Test func measurementDuringAttachCatchesUpAfterTheReplayWithoutReclaiming() {
        let grid = CellSize(cols: 100, rows: 30)
        var machine = Machine(initialSize: nil, targetSize: grid, claimsOnAttach: true)
        _ = machine.reduce(.start)
        _ = machine.reduce(.opened(5, attempt: 1))
        let measured = TerminalSizeReport(grid: grid, cellPixels: TerminalCellPixels(width: 9, height: 18))
        _ = machine.reduce(.resize(measured))
        _ = machine.reduce(.gridAnnounced(5, grid))
        let replay = machine.reduce(.replayDelivered(5))
        #expect(replay == [.report(5, measured)])
        #expect(machine.claimed)
        #expect(machine.echoesDue.isEmpty)
        let duplicate = machine.reduce(.resize(measured))
        #expect(duplicate.isEmpty)
        let takeover = machine.reduce(.takeOver(setLatest: true))
        #expect(takeover == [.takeOver(5, measured, setLatest: true)])
    }

    @Test func aClaimOfTheSizeTheAttachAnnouncedWaitsForNoEcho() throws {
        let size = CellSize(cols: 120, rows: 40)
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true)
        _ = machine.reduce(.resize(TerminalSizeReport(grid: size)))
        let attempt = try #require(machine.reduce(.start).compactMap { effect -> Int? in
            if case .open(let attempt, _) = effect { return attempt } else { return nil }
        }.first)
        _ = machine.reduce(.opened(5, attempt: attempt))
        // The attach's stream: its grid (the size it opened with), then its replay.
        _ = machine.reduce(.gridAnnounced(5, size))
        _ = machine.reduce(.replayDelivered(5))
        #expect(machine.liveLink == 5)
        #expect(machine.announcedSize == size, "the attach's own grid was dropped while it was pending")
        #expect(machine.echoesDue.isEmpty, "a claim of the daemon's own size waits for an echo that never comes: the next resize waits 30 frames")

        // The next resize is claimed at once and waits only for its own echo.
        let next = CellSize(cols: 100, rows: 40)
        let effects = machine.reduce(.resize(TerminalSizeReport(grid: next)))
        #expect(effects == [.claim(5, TerminalSizeReport(grid: next))])
        #expect(machine.echoesDue == [next])
    }
}
