#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A move of the offset no one in the list made decides whether the list follows its newest row only
/// when it is the reader's (a scroll from code): UIKit's own move for a keyboard, a bottom inset or a
/// frame that changed is not, and a list at its newest end keeps following through it (a chat with
/// the keyboard opening, a transcript that sticks to its newest row).
@MainActor
@Suite(.serialized) struct PagedListFollowGeometryTests {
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

    enum Change: CaseIterable {
        case keyboard, frame
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var rows = (0 ..< 120).map { Row(id: $0) }

        init(direction: PagedListDirection) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 100, width: 402, height: 620))
            root.view.addSubview(holder)
            controller = PagedListController(direction: direction, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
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
    }

    /// At the newest end, the keyboard (a bottom inset) grows by 300 pt or the list's frame loses
    /// 200 pt: the list still follows its newest row, on `.down` and `.up`.
    @Test(arguments: [PagedListDirection.down, .up], Change.allCases)
    func aGeometryChangeAtTheNewestEndKeepsFollowing(_ direction: PagedListDirection, _ change: Change) {
        let host = Host(direction: direction)
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        #expect(host.controller.followsNewest, "\(direction): not following at the start")
        switch change {
        case .keyboard:
            host.list.contentInset.bottom += 300
        case .frame:
            host.list.frame.size.height -= 200
        }
        host.settle()
        #expect(host.controller.followsNewest, "\(direction), \(change): the list stopped following its newest row")
        // And it still takes new rows at its newest end.
        let arrived = Row(id: 1000)
        if direction == .down { host.rows.insert(arrived, at: 0) } else { host.rows.append(arrived) }
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        #expect(host.controller.followsNewest, "\(direction), \(change): a new row ended following")
    }

    /// A scroll from code away from the newest end (no geometry change) ends following, and one back
    /// to it follows again.
    @Test(arguments: [PagedListDirection.down, .up])
    func aScrollFromCodeDecidesFollowing(_ direction: PagedListDirection) {
        let host = Host(direction: direction)
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        let newest = host.list.contentOffset.y
        host.list.contentOffset.y += direction == .down ? 400 : -400
        #expect(!host.controller.followsNewest, "\(direction): a scroll from code away from the newest end still followed")
        host.settle()
        host.list.contentOffset.y = newest
        #expect(host.controller.followsNewest, "\(direction): a scroll from code back to the newest end did not follow")
    }
}
#endif
