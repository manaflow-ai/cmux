#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A `.down` list follows its newest rows only at its resting top (verify/paged-list.md, "The newest
/// end"): a reader resting a few points below it, or further, keeps the rows they read while rows
/// arrive above them, at rest, under a resting finger and in a coast, and the newest-rows indicator
/// counts the arrivals. Nothing off screen moves what the reader sees, and the list does not slide
/// to the new rows when the finger lifts or the coast ends. Exactly at the top, the new rows slide in.
@MainActor
@Suite(.serialized) struct PagedListDownFollowTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)")
                .font(.body)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    enum Motion: CaseIterable {
        case rest, restingFinger, coast
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var rows = (0 ..< 80).map { Row(id: $0) }

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
        }

        isolated deinit {
            window.isHidden = true
        }

        func settle(seconds: TimeInterval = 0.12) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            } while Date() < end
        }

        func show() {
            controller.update(items: rows, edge: .end)
        }

        /// The list's resting top (under its top inset), in window coordinates.
        var listTop: CGFloat {
            list.convert(CGPoint(x: 0, y: list.contentOffset.y + list.adjustedContentInset.top), to: nil).y
        }

        func top(_ id: Int) -> CGFloat? {
            for item in 0 ..< list.numberOfItems(inSection: 0) {
                let path = IndexPath(item: item, section: 0)
                guard controller.rowID(at: path) == id, let attributes = list.layoutAttributesForItem(at: path) else { continue }
                return list.convert(attributes.frame.origin, to: nil).y
            }
            return nil
        }

        /// The person scrolls the list to `below` points under its resting top and lets go there.
        func rest(below: CGFloat) {
            list.tracksInTests = true
            list.contentOffset.y = -list.adjustedContentInset.top + below
            settle()
            list.tracksInTests = false
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
            settle()
        }

        func begin(_ motion: Motion) {
            switch motion {
            case .rest: break
            case .restingFinger: list.tracksInTests = true
            case .coast: list.deceleratesInTests = true
            }
        }

        func end(_ motion: Motion) {
            switch motion {
            case .rest: break
            case .restingFinger:
                list.tracksInTests = false
                controller.scrollViewDidEndDragging(list, willDecelerate: false)
            case .coast:
                list.deceleratesInTests = false
                controller.scrollViewDidEndDecelerating(list)
            }
        }
    }

    /// 2 pt and 60 pt under the top, at rest, under a resting finger and in a coast: two rows arrive
    /// above the reader. The row read stays put through the arrival and after the finger lifts or the
    /// coast ends, and the indicator counts both rows.
    @Test(arguments: [CGFloat(2), 60])
    func aReaderOffTheTopKeepsTheirRowsAsRowsArriveAbove(below: CGFloat) throws {
        for motion in Motion.allCases {
            let host = Host()
            host.show()
            host.settle()
            host.rest(below: below)
            #expect(!host.controller.followsNewest, "\(motion), \(below) pt: the list follows its top from \(below) pt under it")
            let before = try #require(host.top(3))
            host.begin(motion)
            host.rows.insert(contentsOf: [Row(id: -2), Row(id: -1)], at: 0)
            host.show()
            host.settle()
            let during = try #require(host.top(3))
            #expect(abs(during - before) <= 0.5, "\(motion), \(below) pt: the row read moved \(during - before) pt as rows arrived above it")
            host.end(motion)
            // Long enough for a slide to the new rows to run, were there one.
            host.settle(seconds: 1)
            let after = try #require(host.top(3))
            #expect(abs(after - before) <= 0.5, "\(motion), \(below) pt: the row read moved \(after - before) pt after the arrival (a slide to the new rows)")
            #expect(host.controller.newest.arrived == 2, "\(motion), \(below) pt: the indicator counts \(host.controller.newest.arrived), not the 2 rows that arrived")
            #expect(!host.controller.followsNewest)
        }
    }

    /// Exactly at the top, at rest: the new rows slide in, and the list ends at its new top.
    @Test func atTheTopNewRowsSlideIn() throws {
        let host = Host()
        host.show()
        host.settle()
        #expect(host.controller.followsNewest)
        let top = host.listTop
        host.rows.insert(contentsOf: [Row(id: -2), Row(id: -1)], at: 0)
        host.show()
        host.settle(seconds: 1)
        let newest = try #require(host.top(-2))
        #expect(abs(newest - top) <= 0.5, "the newest row is \(newest - top) pt under the list's top: the list did not slide to it")
        #expect(host.controller.followsNewest)
        #expect(host.controller.newest.arrived == 0, "the indicator counts rows the list slid to")
    }

    /// The person scrolls back to the very top after rows arrived: the list follows its top again and
    /// the indicator clears.
    @Test func backAtTheTopTheListFollowsAgain() {
        let host = Host()
        host.show()
        host.settle()
        host.rest(below: 60)
        host.rows.insert(contentsOf: [Row(id: -2), Row(id: -1)], at: 0)
        host.show()
        host.settle()
        #expect(host.controller.newest.arrived == 2)
        host.rest(below: 0)
        #expect(host.controller.followsNewest, "back at the top, the list does not follow it")
        #expect(host.controller.newest.arrived == 0, "back at the top, the indicator still counts")
    }
}
#endif
