#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The list's height cache (``PagedListController/cachesHeights``, on in every list the app draws:
/// Agent Chats, Cloud chats, the lab) and a row whose value changes while it is on screen: the row
/// takes its new height. Keyed by the row alone, a measure of the cell still drawing the old value
/// sized the new one, and the row kept its old height for good (kit units 0ed39f9c, diag a9924408:
/// asked for 82 pt, its content fit 82, laid out at 60).
@MainActor
@Suite(.serialized) struct PagedListHeightCacheTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 60
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var rows = (0 ..< 200).map { Row(id: $0) }
        var list: UICollectionView { controller.collectionView }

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
            controller.update(items: rows, edge: .end)
            settle()
        }

        func apply(_ change: (inout [Row]) -> Void) {
            change(&rows)
            controller.update(items: rows, edge: .end)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func height(of item: Int) -> CGFloat {
            list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height ?? -1
        }

        func close() { window.isHidden = true }
    }

    /// A row on screen grows, then shrinks back: each value lays out at its own height.
    @Test func aRowOnScreenWhoseValueChangesTakesItsNewHeight() throws {
        let host = Host()
        defer { host.close() }
        try #require(host.controller.cachesHeights, "the cache is on, as in every app list")
        try #require(host.list.indexPathsForVisibleItems.contains(IndexPath(item: 3, section: 0)), "row 3 is on screen")
        try #require(abs(host.height(of: 3) - 60) < 0.5, "row 3 measured \(host.height(of: 3)) pt before the change")
        host.apply { $0[3].height = 82 }
        #expect(abs(host.height(of: 3) - 82) < 0.5, "row 3 grew to 82 pt and lays out at \(host.height(of: 3)) pt")
        host.apply { $0[3].height = 60 }
        #expect(abs(host.height(of: 3) - 60) < 0.5, "row 3 shrank back to 60 pt and lays out at \(host.height(of: 3)) pt")
    }

    /// A row scrolled away and back with the same value keeps the height measured for it, and one
    /// whose value changed while it was away comes back at its new height. The update no longer drops
    /// a changed row's cached height (the cache's own value check is the one rule), so this fails
    /// with a cache keyed by the row alone (review r3 of #45778, finding L5: it passed either way).
    @Test func aRowThatChangedWhileAwayComesBackAtItsNewHeight() throws {
        let host = Host()
        defer { host.close() }
        let list = host.list
        try #require(abs(host.height(of: 3) - 60) < 0.5, "row 3 measured \(host.height(of: 3)) pt")
        func scroll(toTopOf item: Int) {
            list.layoutIfNeeded()
            let y = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.minY ?? 0
            list.setContentOffset(CGPoint(x: 0, y: y - list.adjustedContentInset.top), animated: false)
            host.settle()
        }
        scroll(toTopOf: 80)
        try #require(!list.indexPathsForVisibleItems.contains(IndexPath(item: 3, section: 0)), "row 3 is off screen")
        host.apply { $0[3].height = 82 }
        scroll(toTopOf: 0)
        #expect(abs(host.height(of: 3) - 82) < 0.5, "row 3 changed to 82 pt while away and lays out at \(host.height(of: 3)) pt")
    }
}
#endif
