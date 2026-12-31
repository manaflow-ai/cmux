import CoreGraphics
import Foundation
import Testing
import CmuxMobileListKit

/// The two STRESS-up-fast-huge shifts, frame by frame on a frame clock, at the cadences the fleet's
/// Macs draw at. The stress gate failed on some Macs and passed on others with the same commit, so the
/// shifts depend on how much happens between two frames: here the clock sets that, not the simulator.
///
/// - Run 48962970821: the list's spring slid 612.3 pt toward its newest row, a layout pass sized rows
///   below the reader, and UIKit took the offset 226.3 pt back to the end the content then reached
///   (`o+612.3,m_+74.0,m_+8.0,L-226.3`). The reader moved 386 pt with the offset: a slide, measured as a
///   226 pt shift.
/// - Run 48981473317: a windowed `.up` list that had left its newest rows on disk still followed its
///   newest row, so an update that brought 5398 pt of rows back below the reader kept the list on the end
///   of the rows shown and moved the reader by all of it (`@n`, follows=true, rows=300).
struct ListFrameClockShiftTests {
    /// A display link: the time of each frame at a fixed cadence.
    struct FrameClock {
        let frameSeconds: Double
        private(set) var now: Double = 0
        mutating func tick() { now += frameSeconds }
    }

    /// 120 Hz, 60 Hz, and a Mac that draws one frame in twelve (the red run's interval was 12 frames).
    static let cadences: [Double] = [1.0 / 120, 1.0 / 60, 12.0 / 60]

    /// A critically damped spring from `from` to `to`, at `t` seconds.
    private func spring(from: CGFloat, to: CGFloat, at t: Double) -> CGFloat {
        let omega = 18.0
        return to - (to - from) * CGFloat((1 + omega * t) * exp(-omega * t))
    }

    /// The spring slides an `.up` list to its newest end; partway, rows below the reader size themselves
    /// shorter than the layout had them and the end the content reaches comes 226.3 pt closer. Each
    /// frame: the spring sets the offset (the list's own move), then the layout pass clamps it to that
    /// end. The reader's row (above the rows that sized) moves on screen exactly as the offset does.
    @Test(arguments: cadences)
    func aSpringUIKitTakesBackToTheNewestEndIsTheSlide(frameSeconds: Double) {
        var clock = FrameClock(frameSeconds: frameSeconds)
        var ledger = ListAnchorLedger()
        let start: CGFloat = 1000
        var end: CGFloat = 1000 + 612.3 + 386
        let readerContentY: CGFloat = 1300
        var offset = start
        var drawnReader = readerContentY - offset
        var worst: CGFloat = 0
        var sized = false
        // The end the spring slides to: the newest end as the last layout pass left it.
        var springEnd = end
        while clock.now < 1.0 {
            clock.tick()
            // The spring's step toward the end it was given, before this frame's layout pass.
            let target = spring(from: start, to: springEnd, at: clock.now)
            ledger.explainOwn(target - offset)
            offset = target
            // The rows below the reader size shorter 0.1 s into the slide.
            if clock.now >= 0.1, !sized {
                end -= 226.3
                sized = true
            }
            // The layout pass: UIKit keeps the offset within the content.
            if offset > end {
                let pull = end - offset
                _ = ledger.pulledBack(pull, atNewestEnd: true)
                offset = end
            }
            springEnd = end
            // The frame: the measure samples the reader, then the next interval starts.
            let reader = readerContentY - offset
            worst = max(worst, abs((reader - drawnReader) + ledger.explained))
            drawnReader = reader
            ledger.reset()
        }
        #expect(abs(offset - end) < 0.5)
        #expect(worst <= 0.5, "frame shift \(worst) pt at \(frameSeconds * 1000) ms a frame")
    }

    /// The pull back is the own move's only: a layout move with no own move before it, one the same way
    /// as the own move, one larger than it, or one that leaves the offset short of the newest end stays
    /// unexplained, so a real shift still shows.
    @Test func onlyAMoveThatEndsTheOwnMoveAtTheNewestEndIsExplained() {
        var ledger = ListAnchorLedger()
        // `#expect` can't call a mutating member: each result is taken first.
        let withoutOwnMove = ledger.pulledBack(-50, atNewestEnd: true)
        #expect(!withoutOwnMove)
        ledger.explainOwn(100)
        let sameWay = ledger.pulledBack(20, atNewestEnd: true)
        let larger = ledger.pulledBack(-150, atNewestEnd: true)
        let shortOfTheEnd = ledger.pulledBack(-50, atNewestEnd: false)
        #expect(!sameWay)
        #expect(!larger)
        #expect(!shortOfTheEnd)
        #expect(ledger.explained == 100)
        let back = ledger.pulledBack(-50, atNewestEnd: true)
        #expect(back)
        #expect(ledger.explained == 50)
        ledger.reset()
        #expect(ledger.ownMoved == 0)
        let afterReset = ledger.pulledBack(-10, atNewestEnd: true)
        #expect(!afterReset)
    }

    /// A windowed `.up` list read 300 rows back from its newest end: the window moved older, so the rows
    /// shown end at a newer-edge spinner, not the newest row. Frame by frame the reader flings back toward
    /// newer rows and the window brings rows back below the reader, 5398 pt in the update the clock lands
    /// it in. A list that follows its newest row stays on the end of the rows shown (no anchor) and moves
    /// the reader by all of it; one that keeps the reader leaves it where it was.
    @Test(arguments: cadences)
    func rowsTheWindowBringsBackBelowTheReaderDoNotMoveIt(frameSeconds: Double) {
        var clock = FrameClock(frameSeconds: frameSeconds)
        var ledger = ListAnchorLedger()
        // The person's move left the newest end earlier; the window then let its newest rows go.
        var followsNewest = true
        var newestHeld = true
        var contentHeight: CGFloat = 30_000
        let viewport: CGFloat = 800
        var offset = contentHeight - viewport
        let readerContentY = offset + 200
        var drawnReader = readerContentY - offset
        var worst: CGFloat = 0
        var landed = false
        while clock.now < 0.5 {
            clock.tick()
            if clock.now >= 0.05, newestHeld {
                // The window drops its newest rows to disk: the rows shown end at a spinner.
                newestHeld = false
            }
            if !newestHeld, !landed, clock.now >= 0.2 {
                // The update that brings 5398 pt of rows back below the reader.
                followsNewest = followsNewest && ListFollow.follows(newestHeld: newestHeld)
                contentHeight += 5398
                if followsNewest {
                    // No anchor: the `.up` list stays on the end of the rows shown.
                    offset = contentHeight - viewport
                }
                landed = true
            }
            let reader = readerContentY - offset
            worst = max(worst, abs((reader - drawnReader) + ledger.explained))
            drawnReader = reader
            ledger.reset()
        }
        #expect(landed)
        #expect(!followsNewest)
        #expect(worst <= 0.5, "frame shift \(worst) pt at \(frameSeconds * 1000) ms a frame")
    }

    @Test func aListHoldingItsNewestRowStillFollowsIt() {
        #expect(ListFollow.follows(newestHeld: true))
        #expect(!ListFollow.follows(newestHeld: false))
    }
}
