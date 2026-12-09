import AppKit
import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a group's lift did once a member of the group, in the lift's own turn, and does no more. User, 2026-12-08:
/// "an open workspace group (especially a large one) takes considerably longer for initial drag movement" (spelling
/// corrected). The call for the cut's height sent the reducer a pair of numbers a member, made into JSON; the card's
/// line was worked out from every row of the block, twice; the card kept a frame and a closure a member. Now the
/// call sends the rows that decide the cut, the line reads four rows, and the card asks for a row's frame when it
/// shows the row.
/// Counts, not times: they never flake. Prints `LIFT-TURN` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarLiftTurnFlatTests {
    typealias Rig = SidebarGroupLiftRowViewsTests

    /// What a block's rows were asked for.
    @MainActor final class Tally {
        var frames = 0
        var made: [Int] = []
    }

    /// What the lift of an open group of `members` sends across the bridge, and the rows whose views the card took
    /// from the list.
    static func lift(members: Int) throws -> (reading: BridgeByteMeter.Reading, carried: Int) {
        let h = Rig.make(members: members)
        defer { h.window.close() }
        let meter = BridgeByteMeter()
        var lifted: SidebarListDrag?
        var failure: (any Error)?
        BridgeByteMeter.$current.withValueInTask(meter) {
            do { lifted = try Rig.lift(h) } catch { failure = error }
        }
        defer { Rig.end(h) }
        if let failure { throw failure }
        let drag = try #require(lifted, "the group of \(members) did not lift")
        return (meter.reading, drag.liftBlock?.owed.count ?? 0)
    }

    @Test func aLiftSendsTheReducerNoMoreForAGroupOfFourHundredThanForOneOfForty() throws {
        let small = try Self.lift(members: 40), big = try Self.lift(members: 400)
        print("LIFT-TURN members=40 carried=\(small.carried)\n\(small.reading.summary)")
        print("LIFT-TURN members=400 carried=\(big.carried)\n\(big.reading.summary)")
        let op = "sidebar.sidebar_group_drag"
        let few = try #require(small.reading.ops[op], "the lift of a group of 40 asked the reducer nothing about its drag")
        let many = try #require(big.reading.ops[op], "the lift of a group of 400 asked the reducer nothing about its drag")
        // The taller group's height has a digit more. A pair of numbers a member was 360 pairs more: thousands of bytes.
        #expect(many.sent - few.sent < 512, "the lift of a group of 400 sent \(many.sent) bytes about its drag, one of 40 sent \(few.sent)")
        #expect(small.carried == big.carried && big.carried >= 10,
                "the card carries \(small.carried) of the list's row views for 40 members and \(big.carried) for 400")
    }

    @Test func theCutOfAThousandRowsReadsTheFiveThatDecideItAndIsTheHeaderAndThreeRows() {
        let tally = Tally()
        // Row n stands at 28 n and is 28 tall: the header and three rows end at 112.
        let rows = (0..<1_000).lazy.map { place -> ClosedRange<CGFloat> in
            tally.frames += 1
            return CGFloat(place) * 28...CGFloat(place + 1) * 28
        }
        let cut = SidebarGroupDragPlan.cardHeight(rows: rows, top: 0, full: 28_000)
        print("LIFT-TURN cut=\(cut) rows read=\(tally.frames)")
        #expect(abs(cut - 112) < 0.5, "the cut of a block of 1,000 rows is \(cut) pt")
        #expect(tally.frames <= 5, "the cut of a block of 1,000 rows read \(tally.frames) of them")
    }

    @Test(arguments: [3, 40, 400])
    func aBlocksLineIsReadFromFourRowsAndIsTheLineOfAllItsRows(members: Int) throws {
        let h = Rig.make(members: members)
        defer { h.window.close() }
        let list = h.list
        let start = try #require(list.displayed.position(of: .group(Rig.group)), "the list draws no header for the group")
        // The group's block as its lift reads it: its header and the rows under it that are deeper than it.
        let shown = list.displayed.rows
        let rows = [shown[start]] + shown[(start + 1)...].prefix { $0.depth > shown[start].depth }
        try #require(rows.count > members, "the group's block is \(rows.count) rows for \(members) members")
        let deciding = SidebarListLift.lineRows(rows)
        #expect(deciding.count <= 4, "the line of a block of \(rows.count) rows reads \(deciding.count) of them")
        let all = list.styled(SidebarGroupLine.lines(rows, colors: list.lineColors, style: list.model.groupHeaderDetails.background) { list.frame(for: $0) })
        let now = SidebarListLift.lines(list, rows)
        print("LIFT-TURN members=\(members) line rows=\(deciding.count) lines=\(now.count)")
        #expect(now == all, "the block's lines from \(deciding.count) rows are not its lines from all \(rows.count)")
    }

    @Test func aBlockOfAThousandRowsReadsTheFramesOfTheRowsItShows() {
        let tally = Tally()
        let block = SidebarLiftBlockView(frame: NSRect(x: 0, y: 0, width: 200, height: 30_000))
        // Row n stands at 30 n and is 28 tall.
        block.setRows(.init(count: 1_000, frame: { place in
            tally.frames += 1
            return NSRect(x: 0, y: CGFloat(place) * 30, width: 200, height: 28)
        }, view: { place, _ in
            tally.made.append(place)
            return NSView()
        }), under: nil)
        #expect(tally.frames == 0 && block.hasWaitingRows, "taking its rows, the block read \(tally.frames) frames")
        block.show(first: 4)
        #expect(tally.made == [0, 1, 2, 3], "the cut card's rows: \(tally.made)")
        // Rows 9 (270 to 298) through 19 (570 to 598) reach into 290 to 590.
        let window = NSRect(x: 0, y: 290, width: 200, height: 300)
        block.show(window)
        #expect(tally.made == [0, 1, 2, 3] + Array(9...19), "the rows that reach into the window: \(tally.made)")
        #expect(tally.frames < 100, "showing 15 of 1,000 rows read \(tally.frames) frames")
        block.show(window)
        #expect(tally.made.count == 15, "a row shown got a second view: \(tally.made)")
        block.lifting = false
        block.showAll()
        #expect(tally.made.count == 1_000 && Set(tally.made).count == 1_000 && !block.hasWaitingRows,
                "every row has one view after all are shown: \(tally.made.count) made")
    }
}
