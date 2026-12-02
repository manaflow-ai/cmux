#if DEBUG
import CoreGraphics
@testable import CmuxMobileShell
import Testing

/// The Workspaces stress suite's measure: a frame moves the reader only when the person did not
/// move the list and the row read in the last frame is drawn somewhere else.
@Suite struct ListReaderWatchTests {
    /// Rows drawn at `y` with their place in the list.
    private func rows(_ rows: [String: (CGFloat, Int)]) -> (String) -> (y: CGFloat, index: Int)? {
        { id in rows[id].map { (y: $0.0, index: $0.1) } }
    }

    @Test func aStillReaderCountsEachFrameAndNoShift() {
        var watch = ListReaderWatch()
        for _ in 0..<5 { watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)])) }
        #expect(watch.samples == 4)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.maxShift == 0)
    }

    @Test func aRowArrivingAboveThatSlidesTheReaderIsAShift() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)]))
        // A new workspace above it: it is the tenth row now, and drawn 20 pt lower.
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (320, 10)]))
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 20)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveThatLeavesTheReaderInPlaceIsNoShift() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)]))
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 10)]))
        #expect(watch.shiftedFrames == 0)
        #expect(watch.aboveChanges == 1)
        #expect(watch.samples == 1)
    }

    @Test func theFingersOwnMoveIsNotMeasured() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)]))
        watch.frame(personMoved: true, reader: "w9", drawn: rows(["w9": (200, 9)]))
        // The next still frame measures from where the finger left it.
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (200, 9)]))
        #expect(watch.samples == 1)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func aReaderThatLeftTheScreenIsNotMeasured() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)]))
        watch.frame(personMoved: false, reader: "w3", drawn: rows(["w3": (100, 3)]))
        #expect(watch.samples == 0)
        watch.frame(personMoved: false, reader: "w3", drawn: rows(["w3": (100, 3)]))
        #expect(watch.samples == 1)
    }

    @Test func atTheTopNothingIsRead() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: nil, drawn: rows(["w0": (0, 0)]))
        watch.frame(personMoved: false, reader: nil, drawn: rows(["w0": (40, 1)]))
        #expect(watch.samples == 0)
    }

    @Test func aHalfPointIsTheBar() {
        var watch = ListReaderWatch()
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300, 9)]))
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (300.5, 9)]))
        watch.frame(personMoved: false, reader: "w9", drawn: rows(["w9": (301.5, 9)]))
        #expect(watch.shiftedFrames == 1)
        #expect(watch.summary == "samples=2 shifted=1 maxShift=1.0 above=0")
    }
}
#endif
