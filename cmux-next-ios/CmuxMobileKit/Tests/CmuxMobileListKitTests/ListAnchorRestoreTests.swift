import CoreGraphics
import Foundation
import Testing
import CmuxMobileListKit

/// An update that holds an anchor restores it on every path (PagedList stress run 48994002945,
/// STRESS-up-fast-huge: `@a0,U+594.0,m_+22.0,m_+22.0,m_-22.0`, the reader moved 742 pt). A fling
/// through a windowed `.up` list landed an update that recentered the window: the row being read
/// stayed, the rows around it in the anchor left, so no survivor had a neighbour to prove it kept its
/// place. The restore returned nothing, no `r` note, and UIKit's 594 pt offset move plus the rows that
/// sized carried the reader 742 pt.
struct ListAnchorRestoreTests {
    typealias Survivor = ListAnchorLedger.Survivor

    /// The neighbours prove the row being read kept its place: it is kept, proven.
    @Test func aRowWhoseNeighbourKeptItsPlaceIsKept() {
        let survivors = [Survivor(at: 1, oldIndex: 150, newIndex: 40), Survivor(at: 2, oldIndex: 151, newIndex: 41)]
        let pick = ListAnchorLedger.restorePick(survivors: survivors, candidates: [1, 2, 0])
        #expect(pick?.index == 0)
        #expect(pick?.proven == true)
    }

    /// A row moved to another part of the list (re-sorted) is passed over for one that kept its place.
    @Test func aMovedRowIsPassedOverForOneThatKeptItsPlace() {
        let survivors = [
            Survivor(at: 0, oldIndex: 10, newIndex: 290),
            Survivor(at: 1, oldIndex: 11, newIndex: 11),
            Survivor(at: 2, oldIndex: 12, newIndex: 12),
        ]
        let pick = ListAnchorLedger.restorePick(survivors: survivors, candidates: [0, 1, 2])
        #expect(pick?.index == 1)
        #expect(pick?.proven == true)
    }

    /// The 742 pt path: the row being read is the anchor's lone survivor. It is still restored (the
    /// row the frame-shift measure follows), not dropped.
    @Test func aLoneSurvivorOfAManyRowAnchorIsStillRestored() {
        let pick = ListAnchorLedger.restorePick(survivors: [Survivor(at: 1, oldIndex: 150, newIndex: 40)], candidates: [1, 2, 3, 0])
        #expect(pick?.index == 0)
        #expect(pick?.proven == false)
    }

    /// No survivor at all: nothing to restore.
    @Test func noSurvivorRestoresNothing() {
        #expect(ListAnchorLedger.restorePick(survivors: [], candidates: [0, 1]) == nil)
    }

    /// Frame by frame at the fleet's cadences: a fling toward older rows, then the update that
    /// recenters the window lands in one frame. UIKit moves the offset 594 pt and rows above the reader
    /// size by 148 pt; only the row being read survives in the anchor. With every path restoring, the
    /// reader stays where the frame drew it, less the fling's own step.
    @Test(arguments: ListFrameClockShiftTests.cadences)
    func anUpdateThatRecentersTheWindowKeepsTheReader(frameSeconds: Double) {
        var clock = ListFrameClockShiftTests.FrameClock(frameSeconds: frameSeconds)
        var offset: CGFloat = 40_000
        var readerContentY = offset + 300
        var drawnReader = readerContentY - offset
        var velocity: CGFloat = -3000
        var worst: CGFloat = 0
        var landed = false
        while clock.now < 0.6 {
            clock.tick()
            // The fling: the person's move, not a shift.
            let step = velocity * CGFloat(frameSeconds)
            offset += step
            velocity *= 0.95
            if !landed, clock.now >= 0.2 {
                // The anchor as the update takes it: the row being read on screen, with rows around it.
                let anchoredWindowY = readerContentY - offset
                // The window recenters: rows above the reader change, UIKit moves the offset.
                readerContentY += 742
                offset += 594
                let survivors = [Survivor(at: 1, oldIndex: 150, newIndex: 40)]
                if ListAnchorLedger.restorePick(survivors: survivors, candidates: [1, 2, 3, 0]) != nil {
                    offset += (readerContentY - offset) - anchoredWindowY
                }
                landed = true
            }
            let reader = readerContentY - offset
            worst = max(worst, abs((reader - drawnReader) + step))
            drawnReader = reader
        }
        #expect(landed)
        #expect(worst <= 0.5, "frame shift \(worst) pt at \(frameSeconds * 1000) ms a frame")
    }
}
