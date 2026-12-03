#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// An offset move at rest that the list didn't make (a screen's or VoiceOver's scroll, a rig's display
/// link) is the reader's (I8-3): the list stops following its newest row when the move leaves it, and
/// keeps the place the move put it at.
@MainActor
@Suite(.serialized) struct PagedListOutsideMoveTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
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
        #expect(host.list.contentOffset.y > offset + 100, "the list went back to its newest row")
        #expect(host.controller.newest.arrived == 3)
        // A layout pass after does not put back the place kept before the move.
        host.controller.collectionView.setNeedsLayout()
        host.settle()
        let later = try #require(host.top(10))
        #expect(abs(later - reader) <= 0.5, "a layout pass moved the row being read \(later - reader) pt")
    }

    /// UIKit's own offset moves for a geometry change (an inset above the list, a size change) are not
    /// the reader's: the list keeps the row being read where it was, as before.
    @Test func aGeometryChangeAtRestStillKeepsTheReader() throws {
        let host = Host()
        host.list.contentOffset.y = host.topEdge + 600
        host.settle()
        let reader = try #require(host.top(10))
        // An inset above the list (a banner) and a smaller list (the keyboard).
        host.list.contentInset.top += 44
        host.settle()
        var after = try #require(host.top(10))
        #expect(abs(after - reader) <= 0.5, "an inset above the list moved the row being read \(after - reader) pt")
        host.list.frame.size.height -= 120
        host.settle()
        after = try #require(host.top(10))
        #expect(abs(after - reader) <= 0.5, "a smaller list moved the row being read \(after - reader) pt")
        #expect(!host.controller.followsNewest)
    }

    /// The newest-rows slide running: an offset step during it is the slide's, not the reader leaving.
    @Test func aMoveDuringTheNewestSlideIsNotTheReaders() {
        let host = Host()
        host.controller.animatesNewest = true
        host.controller.update(items: (-3 ..< 200).map { Row(id: $0) }, edge: .end)
        // Mid-slide (the spring runs over the next frames): the list still follows its newest row.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(host.controller.followsNewest, "a step of the list's own slide counted as the reader leaving")
        host.settle()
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
