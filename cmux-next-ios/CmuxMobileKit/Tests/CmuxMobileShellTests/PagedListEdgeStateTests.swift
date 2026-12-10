#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The paging edge changing state while it is on screen. Its states are not one height: the spinner
/// and the end label fit in 52 pt, the failed state (the message, then Try Again) is taller
/// (``PagedListEdgeView``). In an `.up` list read at its oldest end the edge sits above the rows, so
/// a taller edge would push every row the reader sees down (review r3 of #45778, finding M4). The
/// list keeps the rows being read instead, at rest and mid-drag: the edge grows upward, its Try Again
/// (its lowest part) stays in view.
@MainActor
@Suite(.serialized) struct PagedListEdgeStateTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }
    }

    /// The edge as tall as each state draws: 52 pt for the spinner and the end, 120 for a failure.
    struct EdgeView: View {
        let edge: PagedListEdge
        var body: some View {
            let height: CGFloat = if case .failed = edge { 120 } else { 52 }
            Color.clear.frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let rows = (0 ..< 30).map { Row(id: $0) }
        var list: PagedListCollectionView { controller.collectionView }

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .up, row: { RowView(row: $0) },
                                             edgeView: { edge, _ in AnyView(EdgeView(edge: edge)) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            controller.update(items: rows, edge: .more)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// The window y of item `item`'s top in the list's order: the edge (0), then the rows, oldest
        /// first (1...).
        func top(_ item: Int) -> CGFloat? {
            guard let attributes = list.layoutAttributesForItem(at: path(item)) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
        }

        func height(_ item: Int) -> CGFloat? {
            list.layoutAttributesForItem(at: path(item))?.frame.height
        }

        /// The edge is a section of its own above the rows' section (an `.up` list's older edge is
        /// on top, `PagedListSectionKey.edge`), so item 0 is the edge and item n the rows' n-1.
        private func path(_ item: Int) -> IndexPath {
            item == 0 ? IndexPath(item: 0, section: 0) : IndexPath(item: item - 1, section: 1)
        }

        /// Drags to the oldest end (the edge in view at the top), as a finger does; `holding` keeps the
        /// finger down after.
        func dragToOldest(holding: Bool) {
            list.tracksInTests = true
            for _ in 0 ..< 3 {
                list.contentOffset.y = -list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = holding
            settle()
        }

        func close() {
            list.tracksInTests = false
            window.isHidden = true
        }
    }

    private func edgeTurnsFailedKeepsTheRows(holding: Bool) throws {
        let host = Host()
        defer { host.close() }
        host.dragToOldest(holding: holding)
        let edgeTop = try #require(host.top(0))
        let rowTop = try #require(host.top(1))
        try #require(rowTop - edgeTop > 40 && rowTop - edgeTop < 64, "the edge (\(rowTop - edgeTop) pt) is in view above the oldest row")
        host.controller.update(items: host.rows, edge: .failed("Couldn't load older rows."))
        host.settle()
        let grown = try #require(host.height(0))
        #expect(abs(grown - 120) < 0.5, "the failed edge measured \(grown) pt")
        let after = try #require(host.top(1))
        #expect(abs(after - rowTop) <= 0.5, "the oldest row moved \(after - rowTop) pt when the edge failed")
        // Back to a spinner (Try Again): the rows stay put again.
        host.controller.update(items: host.rows, edge: .loading)
        host.settle()
        let back = try #require(host.top(1))
        #expect(abs(back - rowTop) <= 0.5, "the oldest row moved \(back - rowTop) pt when the edge went back to a spinner")
    }

    @Test func anEdgeThatFailsOnScreenAtRestMovesNoRow() throws {
        try edgeTurnsFailedKeepsTheRows(holding: false)
    }

    @Test func anEdgeThatFailsOnScreenUnderAFingerMovesNoRow() throws {
        try edgeTurnsFailedKeepsTheRows(holding: true)
    }
}
#endif
