#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The reader's place when the row cut by the list's top edge changes height (1fe6e275, from the
/// stack's PagedListAnchorDirectTests), driven on the controller itself with no probe, as the app's
/// lists run.
@MainActor
@Suite(.serialized) struct PagedListCutRowAnchorTests {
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

    private func settle(_ list: UICollectionView) {
        for _ in 0 ..< 6 {
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func top(_ list: UICollectionView, _ item: Int) -> CGFloat? {
        guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
        return list.convert(attributes.frame.origin, to: nil).y
    }

    /// The window y of the list's visible top edge (the list's own coordinates start at its offset).
    private func topEdge(_ list: UICollectionView) -> CGFloat {
        list.convert(CGPoint(x: 0, y: list.bounds.minY + list.adjustedContentInset.top), to: nil).y
    }

    /// The row cut by the top edge grows: the rows below it, all the reader sees, stay put. Keeping
    /// the cut row's top still instead moved every row under it by the change, the list at rest
    /// (#47121 step d20b5519, video frames 351-352: the cut row grew a line and the rows read moved
    /// down 20 pt).
    @Test func aRowCutByTheTopEdgeGrowingKeepsTheRowsBelowStill() throws {
        var rows = (0 ..< 200).map { Row(id: $0) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
        root.view.addSubview(holder)
        let controller = PagedListController<Row, RowView>(direction: .down, row: { RowView(row: $0) },
                                                           edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        let list = controller.collectionView
        list.frame = holder.bounds
        holder.addSubview(list)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.update(items: rows, edge: .end)
        settle(list)

        // The person scrolls past row 10 (its rows measure on the way), then to 20 pt into it, and lets
        // go: row 10 is cut 20 pt by the top edge (as a person scrolls: the test stands in for the finger).
        list.tracksInTests = true
        for _ in 0 ..< 2 {
            let row10 = try #require(list.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame.minY)
            list.contentOffset.y = row10 + 20 - list.adjustedContentInset.top
            settle(list)
        }
        list.tracksInTests = false
        settle(list)
        let cut = topEdge(list) - (try #require(top(list, 10)))
        try #require(abs(cut - 20) < 0.5, "row 10 is cut \(cut) pt by the top edge, not 20")

        let before = try #require(top(list, 11))
        rows[10].height = 82
        controller.update(items: rows, edge: .end)
        settle(list)
        let grown = try #require(list.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame.height)
        #expect(abs(grown - 82) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let after = try #require(top(list, 11))
        #expect(abs(after - before) <= 0.5, "the row under the cut row moved \(after - before) pt")
    }
}
#endif
