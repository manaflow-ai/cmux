#if DEBUG
import CoreGraphics
@testable import CmuxMobileShell
import Testing

/// The Workspaces stress suite's measure: the row being read moves on screen exactly as the finger
/// does (not at all at rest), from laid-out values; UIKit's own moves are not measured, and a row
/// that itself moved away is not followed (the list keeps the row after it in place).
@Suite struct ListReaderWatchTests {
    /// The list: `arrived` new rows at the top, then w0...w19.
    private func order(arrived: Int = 0) -> [String] {
        (0..<arrived).map { "n\($0)" } + (0..<20).map { "w\($0)" }
    }

    /// The reader w9 laid out at content `y`, each row after it 50 pt lower.
    private func laid(_ y: CGFloat) -> (String) -> CGFloat? {
        { id in
            guard id.hasPrefix("w"), let index = Int(id.dropFirst()), index >= 9 else { return nil }
            return y + CGFloat(index - 9) * 50
        }
    }

    /// `count` frames of `motion` with the reader w9 laid out at `y` under `arrived` new rows, the
    /// offset at `offset`.
    private func frames(_ watch: inout ListReaderWatch, _ count: Int, _ motion: ListReaderWatch.Motion = .still,
                        y: CGFloat = 2300, arrived: Int = 0, offset: CGFloat = 2000) {
        for _ in 0..<count {
            watch.frame(motion, offset: offset, order: order(arrived: arrived), reader: "w9", laid: laid(y))
        }
    }

    @Test func aStillReaderCountsEachQuietFrameAndNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 8)
        // The first still frames wait out the quiet window.
        #expect(watch.samples == 8 - ListReaderWatch.quietFrames)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.maxShift == 0)
    }

    @Test func aRowArrivingAboveThatSlidesTheReaderAtRestIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // A new workspace above it, 50 pt tall: the reader is laid out 50 pt lower, the offset unmoved.
        frames(&watch, 1, y: 2350, arrived: 1)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 50)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveThatTheOffsetFollowsIsNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        frames(&watch, 1, y: 2350, arrived: 1, offset: 2050)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.aboveChanges == 1)
        #expect(watch.samples == before + 1)
    }

    @Test func aDragMovesTheReaderWithTheFingerAndIsMeasured() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // The finger moves down 6 pt a frame: the offset goes up 6 pt, the reader follows the finger.
        for step in 1...10 {
            watch.frame(.dragging(6), offset: 2000 - CGFloat(step) * 6, order: order(), reader: "w9", laid: laid(2300))
        }
        #expect(watch.draggedSamples == 10)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aRowArrivingAboveMidDragThatMovesTheReaderIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        frames(&watch, 1, .dragging(6), offset: 1994)
        // A row 44 pt tall lands above the reader during the drag, and nothing keeps the reader.
        frames(&watch, 1, .dragging(6), y: 2344, arrived: 1, offset: 1988)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 44)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveMidDragThatTheListKeepsIsNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        frames(&watch, 1, .dragging(6), offset: 1994)
        // The list moves its offset by the new row's height as the finger moves 6 pt.
        frames(&watch, 1, .dragging(6), y: 2344, arrived: 1, offset: 1988 + 44)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aRestingFingerIsMeasuredAtOnce() {
        var watch = ListReaderWatch()
        frames(&watch, 1, .moving)
        frames(&watch, 3, .dragging(0))
        #expect(watch.draggedSamples == 3)
        frames(&watch, 1, .dragging(0), y: 2318.7, arrived: 1)
        #expect(watch.shiftedFrames == 1)
    }

    @Test func uikitsOwnMovesAreNotMeasured() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        // A coast, then the search drawer opening (the inset and the offset change together).
        for step in 1...6 { frames(&watch, 1, .moving, offset: 2000 + CGFloat(step) * 40) }
        frames(&watch, ListReaderWatch.quietFrames, offset: 2240)
        #expect(watch.samples == before)
        frames(&watch, 2, offset: 2240)
        #expect(watch.samples == before + 2)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aResetOffsetAtRestIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // Nobody moved the list, yet the offset jumped (a reset to the top, a stray restore).
        frames(&watch, 1, offset: 1970)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 30)
    }

    @Test func aRowDrawnAwayFromItsPlaceOnceTheOffsetIsStillIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // An animated apply slides it on screen: laid out in place, drawn 12 pt lower.
        watch.frame(.still, offset: 2000, order: order(), reader: "w9", laid: laid(2300), slide: { _ in 12 })
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 12)
    }

    @Test func aRowDrawnAFrameBehindItsNewPlaceIsNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5, .dragging(0))
        // The finger moves 9 pt; a live apply keeps the offset where it was and the reader's place
        // in content moves the 9 pt instead. The last committed frame draws it 9 pt short of the new
        // place, which the next frame draws (stress run p1b-ss7, testUpSlowLive).
        watch.frame(.dragging(9), offset: 2000, order: order(), reader: "w9", laid: laid(2309), slide: { _ in -9 })
        #expect(watch.shiftedFrames == 0)
        #expect(watch.maxShift == 0)
    }

    @Test func aSlideThatBeganAtTheTopIsNotCountedUntilItCanHaveEnded() {
        var watch = ListReaderWatch()
        // At the top a row arrives: the rows on screen slide down to make room (a new row shows at
        // the top). A finger then takes the list off the top while the slide still runs.
        for _ in 0..<3 { watch.frame(.still, offset: 0, order: order(), reader: nil, laid: laid(300)) }
        watch.frame(.moving, offset: 30, order: order(arrived: 1), reader: "w9", laid: laid(350))
        for _ in 0..<5 {
            watch.frame(.dragging(0), offset: 30, order: order(arrived: 1), reader: "w9", laid: laid(350), slide: { _ in 30 })
        }
        #expect(watch.samples == 5)
        #expect(watch.shiftedFrames == 0)
        // Long after the top, a row drawn away from its place counts again.
        frames(&watch, ListReaderWatch.topFrames, .dragging(0), y: 350, arrived: 1, offset: 30)
        watch.frame(.dragging(0), offset: 30, order: order(arrived: 1), reader: "w9", laid: laid(350), slide: { _ in 12 })
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 12)
    }

    @Test func aReaderThatMovesAwayIsNotFollowedAndTheRowAfterItIs() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        // The reader goes into Needs You at the top; the list keeps the row after it (w10, laid
        // out at 2350) in place, and the rows above the old reader close the gap.
        let moved = ["w9"] + order().filter { $0 != "w9" }
        let after: (String) -> CGFloat? = { id in id == "w9" ? 0 : self.laid(2300)(id) }
        watch.frame(.still, offset: 2000, order: moved, reader: "w10", laid: after)
        #expect(watch.samples == before + 1)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aSlideWhenTheReaderMovesAwayIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // The reader goes to the top and the rows after it slide 50 pt down with nothing keeping them.
        let moved = ["w9"] + order().filter { $0 != "w9" }
        let after: (String) -> CGFloat? = { id in id == "w9" ? 0 : self.laid(2350)(id) }
        watch.frame(.still, offset: 2000, order: moved, reader: "w10", laid: after)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 50)
    }

    @Test func theRowsThatKeptTheirOrderAreTheLongestIncreasingRun() {
        // The reader (third) went to the top; the others kept their order.
        #expect(ListReaderWatch.keptOrder([7, 8, 0, 9, 10]) == [0, 1, 3, 4])
        // A row gone is in no run.
        #expect(ListReaderWatch.keptOrder([3, nil, 5]) == [0, 2])
        // Two rows that swapped: the earlier one is kept.
        #expect(ListReaderWatch.keptOrder([5, 3]) == [0])
    }

    @Test func aReaderThatLeftTheListIsNotMeasuredUntilTheNextIsSeen() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        // Only w3 is laid out now: no row of the last reader's neighbourhood can be measured.
        let only: (String) -> CGFloat? = { $0 == "w3" ? 2100 : nil }
        watch.frame(.still, offset: 2000, order: order(), reader: "w3", laid: only)
        #expect(watch.samples == before)
        watch.frame(.still, offset: 2000, order: order(), reader: "w3", laid: only)
        #expect(watch.samples == before + 1)
    }

    @Test func atTheTopNothingIsRead() {
        var watch = ListReaderWatch()
        for _ in 0..<6 { watch.frame(.still, offset: 0, order: order(), reader: nil, laid: laid(0)) }
        #expect(watch.samples == 0)
    }

    @Test func aHalfPointIsTheBar() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        frames(&watch, 1, y: 2300.5)
        frames(&watch, 1, y: 2301.5)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 1)
        #expect(watch.summary == "samples=\(watch.samples) dragged=0 shifted=1 maxShift=1.0 above=0")
        // The UI test's label: the counts, then the worst frame and the frames over the bar.
        #expect(watch.report.hasPrefix(watch.summary + " worst=n"))
        #expect(watch.shiftLog.count == 1)
    }
}
#endif
