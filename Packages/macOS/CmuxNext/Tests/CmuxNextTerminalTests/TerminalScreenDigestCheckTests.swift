import Foundation
@testable import CmuxNextTerminal
import Testing

/// T7 (digest self-repair): the pure drift rule. It names exactly the rows that differ, repairs at most once per
/// 5 s, and gives up for good when a repair's snapshot did not fix the difference, so a false positive never loops.
@Suite struct TerminalScreenDigestCheckTests {
    private func screen(_ hashes: [UInt64], alternate: Bool = false, columns: Int = 80, cursor: (Int, Int) = (0, 0),
                        version: UInt32 = 1) -> TerminalScreenDigestScreen {
        TerminalScreenDigestScreen(version: version, alternate: alternate, columns: columns, rows: hashes.count,
                                   cursorX: cursor.0, cursorY: cursor.1, rowHashes: hashes)
    }

    @Test func comparisonNamesExactlyTheDifferingRows() throws {
        let daemon = screen([1, 2, 3, 4, 5])
        #expect(TerminalScreenDigestCheck.compare(mac: daemon, daemon: daemon) == nil)
        let rows = try #require(TerminalScreenDigestCheck.compare(mac: screen([1, 9, 3, 9, 5]), daemon: daemon))
        #expect(rows.rows == [1, 3])
        #expect(rows.rowCount == 2)
        #expect(!rows.gridDiffers && !rows.screenDiffers && !rows.cursorDiffers)
        // A row only one side has differs; so do the grid, the screen and the cursor on their own.
        let short = try #require(TerminalScreenDigestCheck.compare(mac: screen([1, 2, 3, 4]), daemon: daemon))
        #expect(short.rows == [4] && short.gridDiffers)
        #expect(TerminalScreenDigestCheck.compare(mac: screen([1, 2, 3, 4, 5], alternate: true), daemon: daemon)?.screenDiffers == true)
        #expect(TerminalScreenDigestCheck.compare(mac: screen([1, 2, 3, 4, 5], columns: 79), daemon: daemon)?.gridDiffers == true)
        #expect(TerminalScreenDigestCheck.compare(mac: screen([1, 2, 3, 4, 5], cursor: (1, 0)), daemon: daemon)?.cursorDiffers == true)
        // The listed rows stop at the cap; the count does not.
        let many = try #require(TerminalScreenDigestCheck.compare(mac: screen(Array(repeating: 0, count: 50)),
                                                                   daemon: screen(Array(repeating: 1, count: 50))))
        #expect(many.rows == Array(0..<TerminalScreenDigestCheck.listedRowsCap))
        #expect(many.rowCount == 50)
    }

    @Test func repairsOncePerIntervalAndSkipsAMatch() {
        var check = TerminalScreenDigestCheck()
        let start = ContinuousClock.now
        let daemon = screen([1, 2]), drifted = screen([1, 7])
        #expect(check.decide(mac: daemon, daemon: daemon, now: start) == .match)
        guard case .repair(let mismatch) = check.decide(mac: drifted, daemon: daemon, now: start) else {
            Issue.record("a drift was not repaired")
            return
        }
        #expect(mismatch.rows == [1])
        // No snapshot yet (throttled on the host): still drifted, but within 5 s it asks no more.
        #expect(check.decide(mac: drifted, daemon: daemon, now: start + .seconds(2)) == .rateLimited(mismatch))
        #expect(check.decide(mac: drifted, daemon: daemon, now: start + .seconds(6)) == .repair(mismatch))
        #expect(check.repairs == 2)
        // The repair's snapshot fixed it: equal again, and a later drift repairs again.
        check.readyRestored()
        #expect(check.decide(mac: daemon, daemon: daemon, now: start + .seconds(8)) == .match)
        #expect(check.decide(mac: drifted, daemon: daemon, now: start + .seconds(20)) == .repair(mismatch))
        // Digests of another version are not compared.
        #expect(check.decide(mac: screen([1, 2], version: 2), daemon: daemon, now: start + .seconds(40)) == .incomparable)
    }

    @Test func givesUpWhenTheRepairsSnapshotDidNotConverge() {
        var check = TerminalScreenDigestCheck()
        let start = ContinuousClock.now
        let daemon = screen([1, 2, 3]), drifted = screen([1, 2, 9])
        #expect(check.decide(mac: drifted, daemon: daemon, now: start) != .match)
        check.readyRestored()
        guard case .giveUp(let mismatch) = check.decide(mac: drifted, daemon: daemon, now: start + .seconds(10)) else {
            Issue.record("a mismatch that survived the repair's snapshot did not give up")
            return
        }
        #expect(mismatch.rows == [2])
        #expect(check.gaveUp)
        // Never again this session, whatever comes.
        #expect(check.decide(mac: drifted, daemon: daemon, now: start + .seconds(60)) == .stopped)
        #expect(check.decide(mac: daemon, daemon: daemon, now: start + .seconds(70)) == .stopped)
        #expect(check.repairs == 1)
    }

    @Test func aReadyBeforeAnyRepairDoesNotCountAsOne() throws {
        var check = TerminalScreenDigestCheck()
        let start = ContinuousClock.now
        check.readyRestored() // an attach's or a resize's READY
        let daemon = screen([1]), drifted = screen([2])
        let mismatch = try #require(TerminalScreenDigestCheck.compare(mac: drifted, daemon: daemon))
        #expect(check.decide(mac: drifted, daemon: daemon, now: start) == .repair(mismatch))
    }
}
