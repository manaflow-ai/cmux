#if DEBUG
import CoreGraphics
@testable import CmuxMobileShell
import Testing

/// The Workspaces stress suite's measure: the row being read moves on screen exactly as the finger
/// does (not at all at rest), from laid-out values; UIKit's own moves are not measured.
@Suite struct ListReaderWatchTests {
    /// Rows laid out at content `y` with their place in the list.
    private func rows(_ rows: [String: (CGFloat, Int)]) -> (String) -> (y: CGFloat, index: Int)? {
        { id in rows[id].map { (y: $0.0, index: $0.1) } }
    }

    /// `count` frames of `motion` with the reader `w9` laid out at `y`, the offset at `offset`.
    private func frames(_ watch: inout ListReaderWatch, _ count: Int, _ motion: ListReaderWatch.Motion = .still,
                        y: CGFloat = 2300, index: Int = 9, offset: CGFloat = 2000) {
        for _ in 0..<count { watch.frame(motion, offset: offset, reader: "w9", laid: rows(["w9": (y, index)])) }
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
        // A new workspace above it: it is the tenth row now, laid out 50 pt lower, the offset unmoved.
        frames(&watch, 1, y: 2350, index: 10)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 50)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveThatTheOffsetFollowsIsNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        frames(&watch, 1, y: 2350, index: 10, offset: 2050)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.aboveChanges == 1)
        #expect(watch.samples == before + 1)
    }

    @Test func aDragMovesTheReaderWithTheFingerAndIsMeasured() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        // The finger moves down 6 pt a frame: the offset goes up 6 pt, the reader follows the finger.
        for step in 1...10 {
            watch.frame(.dragging(6), offset: 2000 - CGFloat(step) * 6, reader: "w9", laid: rows(["w9": (2300, 9)]))
        }
        #expect(watch.draggedSamples == 10)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aRowArrivingAboveMidDragThatMovesTheReaderIsAShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        watch.frame(.dragging(6), offset: 1994, reader: "w9", laid: rows(["w9": (2300, 9)]))
        // A row 44 pt tall lands above the reader during the drag, and nothing keeps the reader.
        watch.frame(.dragging(6), offset: 1988, reader: "w9", laid: rows(["w9": (2344, 10)]))
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 44)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveMidDragThatTheListKeepsIsNoShift() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        watch.frame(.dragging(6), offset: 1994, reader: "w9", laid: rows(["w9": (2300, 9)]))
        // The list moves its offset by the new row's height as the finger moves 6 pt.
        watch.frame(.dragging(6), offset: 1988 + 44, reader: "w9", laid: rows(["w9": (2344, 10)]))
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aRestingFingerIsMeasuredAtOnce() {
        var watch = ListReaderWatch()
        frames(&watch, 1, .moving)
        frames(&watch, 3, .dragging(0))
        #expect(watch.draggedSamples == 3)
        frames(&watch, 1, .dragging(0), y: 2318.7, index: 10)
        #expect(watch.shiftedFrames == 1)
    }

    @Test func uikitsOwnMovesAreNotMeasured() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        // A coast, then the search drawer opening (the inset and the offset change together).
        for step in 1...6 { watch.frame(.moving, offset: 2000 + CGFloat(step) * 40, reader: "w9", laid: rows(["w9": (2300, 9)])) }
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
        // An animated apply slides it: laid out in place, drawn 12 pt lower.
        watch.frame(.still, offset: 2000, reader: "w9", laid: rows(["w9": (2300, 9)]), slide: { _ in 12 })
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 12)
    }

    @Test func aReaderThatLeftTheListIsNotMeasured() {
        var watch = ListReaderWatch()
        frames(&watch, 5)
        let before = watch.samples
        watch.frame(.still, offset: 2000, reader: "w3", laid: rows(["w3": (2100, 3)]))
        #expect(watch.samples == before)
        watch.frame(.still, offset: 2000, reader: "w3", laid: rows(["w3": (2100, 3)]))
        #expect(watch.samples == before + 1)
    }

    @Test func atTheTopNothingIsRead() {
        var watch = ListReaderWatch()
        for _ in 0..<6 { watch.frame(.still, offset: 0, reader: nil, laid: rows(["w0": (0, 0)])) }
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
    }
}
#endif
