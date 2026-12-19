import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The row views a group's first lift takes are made before it, while the list and the person are quiet
/// (`SidebarIdleRowViews`). User, 2026-12-08: an open group's drag has "a considerable delay before the drag follows
/// my cursor for the first time" (spelling corrected). The card of a lifted open group grows back to the whole group
/// when it lands, in row views of its own; on a first drag none waited, so they were made while the drag was held,
/// one a frame, and a drop before the last one made the rest in its own turn.
/// Counts and identities, not times: the test answers for quiet, and runs the frames by hand. Prints `IDLE-ROWS` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarIdleRowViewsTests {
    /// An open group under one loose workspace in a 900 pt window, with the frames that follow run one at a time.
    typealias Rig = SidebarGroupLiftRowViewsTests

    /// The test's answer to whether the list and the person are quiet.
    @MainActor final class Person {
        var isQuiet = false
    }

    /// The rig with a window that shows its rows, no deadline of its own, and `Person`'s answer for quiet.
    static func make(members: Int) -> (Rig.Harness, Person) {
        let h = Rig.make(members: members)
        let person = Person()
        h.list.windowShowsRows = { _ in true }
        h.list.rowPool.idle.runs = { false }
        h.list.rowPool.idle.answer = { person.isQuiet }
        return (h, person)
    }

    /// Asks the list for its spares and runs the frames that follow until none has work: the frames run, and the
    /// most spare and for-later row views one of them made.
    @discardableResult static func run(_ h: Rig.Harness, upTo limit: Int = 400) -> (frames: Int, most: Int) {
        h.list.scheduleSpareRow()
        var frames = 0, most = 0
        while frames < limit {
            let had = SidebarPerfCounters.count(.spareRowViews)
            guard h.frames.next() else { break }
            frames += 1
            most = max(most, SidebarPerfCounters.count(.spareRowViews) - had)
        }
        return (frames, most)
    }

    /// Runs the frames of a held drag's card until no row a landing shows waits: the frames run, the most rows one
    /// gave the card, the most row views one made.
    static func fill(_ h: Rig.Harness, _ block: SidebarLiftBlockView) -> (frames: Int, mostRows: Int, mostMade: Int) {
        let depth = SidebarListLift.landingDepth(h.list)
        var frames = 0, mostRows = 0, mostMade = 0
        while frames < 300, block.waits(above: depth) {
            let had = SidebarLiftRowsThereTests.cardRows(block), made = SidebarPerfCounters.count(.rowViewsMade)
            guard h.frames.next() else { break }
            frames += 1
            mostRows = max(mostRows, SidebarLiftRowsThereTests.cardRows(block) - had)
            mostMade = max(mostMade, SidebarPerfCounters.count(.rowViewsMade) - made)
        }
        return (frames, mostRows, mostMade)
    }

    @Test func aListThatIsNotQuietMakesNoRowViewForLater() {
        let (h, _) = Self.make(members: 400)
        defer { h.window.close() }
        Self.run(h)
        let pool = h.list.rowPool
        print("IDLE-ROWS not quiet: for later=\(pool.idleSpares.count) spares=\(pool.spares.count) wanted for later=\(h.list.idleRowsWanted)")
        #expect(pool.idleSpares.isEmpty, "\(pool.idleSpares.count) row views were made for later while the person was not quiet")
        #expect(pool.spares.count <= SidebarRowViewPool.spareCount, "the list holds \(pool.spares.count) spares")
        #expect(h.list.lacksIdleRows, "a list that made no row view for later does not lack them")
    }

    /// One a frame, in no superview, as many as the list wanted and no more; input ends the making before the next
    /// view.
    @Test func aQuietListMakesItsRowViewsOneAFrameAndInputEndsIt() throws {
        let (h, person) = Self.make(members: 400)
        defer { h.window.close() }
        Self.run(h) // the spares, as before
        let wanted = h.list.idleRowsWanted
        try #require(wanted >= 10, "the list wants only \(wanted) row views for later")
        person.isQuiet = true
        h.list.scheduleSpareRow()
        var frames = 0
        while frames < 5, h.frames.next() { frames += 1 }
        let some = h.list.rowPool.idleSpares.count
        person.isQuiet = false // the person moves
        Self.run(h)
        let held = h.list.rowPool.idleSpares.count
        person.isQuiet = true
        let (ran, most) = Self.run(h)
        let pool = h.list.rowPool
        print("IDLE-ROWS quiet: wanted=\(wanted), after 5 frames=\(some), after input=\(held), in the end=\(pool.idleSpares.count) in \(ran) more "
            + "frames, most a frame=\(most), page=\(pool.pageRows), spares=\(pool.spares.count), parked=\(pool.parkedWorkspaceRows)")
        #expect(some >= 1 && some <= 5, "five quiet frames made \(some) row views for later")
        #expect(held == some, "input did not end the making: \(held) row views for later, \(some) before it")
        #expect(most <= 1, "a frame made \(most) row views")
        #expect(pool.idleSpares.count == wanted, "\(pool.idleSpares.count) row views for later, the list wanted \(wanted)")
        #expect(pool.idleSpares.count + pool.spares.count <= pool.pageRows, "more row views wait than a page has rows (\(pool.pageRows))")
        #expect(pool.idleSpares.allSatisfy { $0.superview == nil }, "a row view for later is in a superview")
        #expect(!h.list.lacksIdleRows, "the list still lacks row views for later")
    }

    /// As many for a list four times as long: the count follows the window's height.
    @Test func aLongerListKeepsNoMoreRowViewsForLater() {
        var kept: [Int] = []
        for members in [400, 1600] {
            let (h, person) = Self.make(members: members)
            defer { h.window.close() }
            person.isQuiet = true
            Self.run(h, upTo: 2000)
            kept.append(h.list.rowPool.idleSpares.count + h.list.rowPool.spares.count)
        }
        print("IDLE-ROWS kept for 400 members=\(kept[0]), for 1600=\(kept[1])")
        #expect(kept[0] >= 10 && kept[0] == kept[1], "a list of 400 keeps \(kept[0]) row views, one of 1600 keeps \(kept[1])")
    }

    /// The first lift after the list was quiet: its card's rows take the views made before it, several a frame, and
    /// neither the lift nor the frames up to the card's last row make a row view.
    @Test func aFirstLiftAfterAQuietListMakesNoRowView() throws {
        let (h, person) = Self.make(members: 400)
        defer { h.window.close() }
        person.isQuiet = true
        Self.run(h)
        person.isQuiet = false // the press
        let kept = h.list.rowPool.idleSpares.count + h.list.rowPool.spares.count
        let made = SidebarPerfCounters.count(.rowViewsMade)
        let drag = try Rig.lift(h)
        defer { Rig.end(h) }
        let block = try #require(drag.liftBlock, "the lifted group's card has no block of rows")
        let (frames, most, _) = Self.fill(h, block)
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        print("IDLE-ROWS first lift: kept before it=\(kept) row views made=\(nowMade) card rows=\(SidebarLiftRowsThereTests.cardRows(block)) "
            + "after \(frames) frames, most in one frame=\(most)")
        #expect(kept >= 10, "the quiet list kept \(kept) row views for a first lift")
        #expect(nowMade == 0, "the first lift and its card's rows made \(nowMade) row views")
        #expect(!block.waits(above: SidebarListLift.landingDepth(h.list)), "a row a landing shows still waits after \(frames) frames")
        #expect(most > 1 && most <= SidebarListView.cardRowsPerFrame, "a frame gave the card \(most) rows at most")
    }

    /// A lift before the list was quiet is as it was: no row view waits, the card's rows are made one a frame, and
    /// none is made for later while the drag is held.
    @Test func aLiftBeforeTheListWasQuietMakesItsCardsRowsOneAFrame() throws {
        let (h, person) = Self.make(members: 400)
        defer { h.window.close() }
        let made = SidebarPerfCounters.count(.rowViewsMade)
        let drag = try Rig.lift(h)
        defer { Rig.end(h) }
        let inTurn = SidebarPerfCounters.count(.rowViewsMade) - made
        person.isQuiet = true // quiet under a held drag makes none either
        let block = try #require(drag.liftBlock, "the lifted group's card has no block of rows")
        let (frames, mostRows, mostMade) = Self.fill(h, block)
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        print("IDLE-ROWS lift before quiet: made in its turn=\(inTurn), after \(frames) frames=\(nowMade), most rows a frame=\(mostRows), "
            + "most made a frame=\(mostMade), for later=\(h.list.rowPool.idleSpares.count)")
        #expect(inTurn == 0, "the lift's turn made \(inTurn) row views")
        #expect(nowMade >= 10 && mostMade == 1, "the card's rows: \(nowMade) row views made, \(mostMade) a frame at most")
        #expect(h.list.rowPool.idleSpares.isEmpty, "\(h.list.rowPool.idleSpares.count) row views were made for later under a held drag")
    }
}
