#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// No newest-rows slide runs under Reduce Motion (the newest rows jump).
private let noSlide: @Sendable () async -> Bool = { await MainActor.run { UIAccessibility.isReduceMotionEnabled } }

/// An offset move at rest that the list didn't make (a screen's or VoiceOver's scroll, a rig's display
/// link) is the reader's (I8-3): the list stops following its newest row when the move leaves it, and
/// keeps the place the move put it at.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListOutsideMoveTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var varied = false
        /// Varied rows are not the estimated height, so a pass sizes rows above and below the reader.
        var height: CGFloat { varied ? 36 + CGFloat(abs(row.id) % 5) * 29 : 60 }
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }

        init(varied: Bool = false) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0, varied: varied) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            controller.update(items: (0 ..< 200).map { Row(id: $0) }, edge: .end)
            settle()
        }

        isolated deinit {
            window.isHidden = true
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// Row `id`'s top in the window.
        func top(_ id: Int) -> CGFloat? {
            for item in 0 ..< list.numberOfItems(inSection: 0) {
                let path = IndexPath(item: item, section: 0)
                guard controller.rowID(at: path) == id, let attributes = list.layoutAttributesForItem(at: path) else { continue }
                return list.convert(attributes.frame.origin, to: nil).y
            }
            return nil
        }

        var topEdge: CGFloat { -list.adjustedContentInset.top }

        /// Starts the newest-rows slide the way a person does: the list read 1,500 pt down at rest, then
        /// the indicator's jump. (Rows arriving at the top of a `.down` list at rest no longer slide: it
        /// stays at its top, I8-7.)
        func startSlide() {
            controller.animatesNewest = true
            list.contentOffset.y = topEdge + 1500
            settle()
            controller.newest.jump()
        }
    }

    @Test func aMoveAtRestLeavesTheNewestRowAndRowsArrivingAboveKeepTheReader() throws {
        let host = Host()
        #expect(host.controller.followsNewest, "a .down list starts at its newest row")
        // A screen (or VoiceOver, or a rig) moves the list at rest: no finger, no fling.
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        #expect(!host.controller.followsNewest, "a move away from the newest row at rest left it following")
        let reader = try #require(host.top(10))
        let offset = host.list.contentOffset.y
        // Three rows arrive at the top.
        host.controller.update(items: (-3 ..< 200).map { Row(id: $0) }, edge: .end)
        host.settle()
        let after = try #require(host.top(10))
        #expect(abs(after - reader) <= 0.5, "the row being read moved \(after - reader) pt as rows arrived")
        #expect(host.list.contentOffset.y > offset + 100, "the offset did not grow by the arrived rows' height")
        #expect(host.controller.newest.arrived == 3)
        // A layout pass after does not put back the place kept before the move.
        host.controller.collectionView.setNeedsLayout()
        host.settle()
        let later = try #require(host.top(10))
        #expect(abs(later - reader) <= 0.5, "a layout pass moved the row being read \(later - reader) pt")
    }

    /// Away from the newest row, with a place kept: a second move at rest is the reader's too, and the
    /// next layout pass takes the new place rather than putting the old one back (review of #73462, M1).
    @Test func aLayoutPassAfterAMoveAwayFromTheNewestRowKeepsTheMove() throws {
        let host = Host()
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        #expect(!host.controller.followsNewest)
        let moved = host.list.contentOffset.y + 300
        host.list.contentOffset.y = moved
        host.list.setNeedsLayout()
        host.settle()
        #expect(abs(host.list.contentOffset.y - moved) <= 0.5,
                "a layout pass put the list back \(moved - host.list.contentOffset.y) pt toward the old place")
        #expect(!host.controller.followsNewest)
    }

    /// UIKit's own offset move for a geometry change (the list's size changed, then the offset moved
    /// before the next pass) is not the reader's: the pass keeps the row being read (M3).
    @Test func aMoveWithAGeometryChangeIsNotTheReaders() throws {
        let host = Host()
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        let reader = try #require(host.top(10))
        host.list.frame.size.height -= 120
        host.list.contentOffset.y += 50
        host.settle()
        let after = try #require(host.top(10))
        #expect(abs(after - reader) <= 0.5, "a size change and UIKit's move with it moved the row being read \(after - reader) pt")
        #expect(!host.controller.followsNewest)
    }

    /// A raw offset step while the newest-rows slide runs (UIKit settling a row mid-slide) is not the
    /// reader leaving the newest row.
    @Test(.disabled("Reduce Motion: the newest rows jump, no slide runs", noSlide))
    func aRawStepDuringTheNewestSlideIsNotTheReaders() throws {
        let host = Host()
        // The slide starts with the jump and runs over the next frames.
        host.startSlide()
        try #require(host.controller.isSliding, "the newest-rows slide did not start")
        host.list.contentOffset.y += 7
        #expect(host.controller.followsNewest, "a raw step during the list's own slide counted as the reader leaving")
        host.settle()
    }

    /// An outside push away from the newest row frame after frame while the slide runs (a rig's display
    /// link, an app's auto-scroll starting a pass at the top) stops the slide, which would otherwise fold
    /// each push in and hold the list near the top for as long as they continue (review r4 of #73462).
    /// `measured`: with the frame-shift measure (it reports none of the run); without, as in the app.
    @Test(.disabled("Reduce Motion: the newest rows jump, no slide runs", noSlide),
          arguments: zip([false, true, true], [true, true, false]))
    func pushesAwayDuringTheNewestSlideStopItAndAreTheReaders(varied: Bool, measured: Bool) throws {
        // Varied: rows not their estimated height, so passes correct the offset between pushes.
        let host = Host(varied: varied)
        host.startSlide()
        try #require(host.controller.isSliding, "the newest-rows slide did not start")
        // A busy simulator may take longer than a display frame per turn.
        host.controller.pushGap = 1
        // The run is the reader's scroll as a whole: the frame-shift measure reports none of it.
        let probe = PagedListProbe()
        var worst: CGFloat = 0
        probe.frameShift = { shift in if abs(shift) > abs(worst) { worst = shift } }
        if measured { host.controller.probe = probe }
        for _ in 0 ..< 20 {
            host.list.contentOffset.y += 10
            RunLoop.main.run(until: Date().addingTimeInterval(0.016))
        }
        let pushed = host.list.contentOffset.y
        host.settle()
        #expect(!host.controller.isSliding, "the slide kept running under the pushes")
        #expect(!host.controller.followsNewest, "pushes away from the newest row left the list following it")
        // With varied rows a pass may correct the offset for rows above that sized (keeping the reader).
        if !varied {
            #expect(abs(host.list.contentOffset.y - pushed) <= 0.5,
                    "the list moved \(host.list.contentOffset.y - pushed) pt from where the pushes left it")
        }
        #expect(abs(worst) <= 0.5, "the measure reported a \(worst) pt shift for the reader's pushes")
        // The slide ran from 1,500 pt toward the top: the pushes stopped it well short of the top.
        #expect(pushed > host.topEdge + 100, "the slide held the list near the top: \(pushed - host.topEdge) pt down")
    }

    /// Rows that are not their estimated height: a small move at rest is kept by the next pass (it
    /// holds as a scroll does, `willLayout`), and moves the row being read by exactly the move.
    @Test func aSmallMoveAtRestAmongRowsOfOtherHeightsIsKept() throws {
        let host = Host(varied: true)
        host.list.contentOffset.y = host.topEdge + 900
        host.settle()
        let reader = try #require(host.top(20))
        let offset = host.list.contentOffset.y
        host.list.contentOffset.y = offset + 5
        host.list.setNeedsLayout()
        host.settle()
        #expect(abs(host.list.contentOffset.y - (offset + 5)) <= 0.5,
                "a pass moved the list \(host.list.contentOffset.y - offset - 5) pt from where the move left it")
        let after = try #require(host.top(20))
        #expect(abs(after - (reader - 5)) <= 0.5, "the row being read moved \(after - reader) pt for a 5 pt move")
    }

    /// UIKit's follow-up move after an inset change above the list is not the reader's (the geometry
    /// is recorded only by the list's own pass).
    @Test func aMoveWithAnInsetChangeIsNotTheReaders() throws {
        let host = Host()
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        let reader = try #require(host.top(10))
        host.list.contentInset.top += 44
        host.list.contentOffset.y -= 44
        host.settle()
        let after = try #require(host.top(10))
        #expect(abs(after - reader) <= 0.5, "an inset change and UIKit's move with it moved the row being read \(after - reader) pt")
        #expect(!host.controller.followsNewest)
    }

    @Test func aMoveAtRestBackToTheNewestRowFollowsItAgain() {
        let host = Host()
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        #expect(!host.controller.followsNewest)
        host.list.contentOffset.y = host.topEdge
        host.settle()
        #expect(host.controller.followsNewest, "a move back to the newest row at rest did not follow it again")
    }
}
#endif
