#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// The list as the app ships it: no frame-shift probe (Agent Chats and Cloud chats set none). Every
/// lab, gallery and stress case installs one, and its sample ended the shift ledger's interval each
/// pass, so they could not see what the ledger does without it (review of 39dd5d0c on #45778).
@MainActor
@Suite(.serialized) struct PagedListUnprobedScrollTests {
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

    /// Lays the list out and commits the frame, turning the run loop between passes.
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

    /// A row cut by the reader's top edge grows: the layout keeps the rows below it still with an
    /// offset correction made inside the pass, which no offset move pays off. Left pending (with no
    /// probe nothing ended the ledger's interval), it took the person's next step the same way for
    /// UIKit's correction, and the next pass held the reader against it and undid the step: the list
    /// stuck under the finger for the row's growth.
    @Test func aPersonsStepAfterARowAboveTheReaderGrewStands() throws {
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
        try #require(controller.probe == nil, "the app's lists set no probe")
        controller.update(items: rows, edge: .end)
        settle(list)

        // The person scrolls mid-list, leaving row 10 cut by the top edge, and lets go (rows that size
        // from the layout's estimate on the way may move where it is cut: any cut will do).
        list.tracksInTests = true
        let row10 = try #require(list.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame.minY)
        list.contentOffset.y = row10 + 20 - list.adjustedContentInset.top
        settle(list)
        list.tracksInTests = false
        settle(list)
        let cutTop = try #require(top(list, 10))
        let listTop = list.convert(CGPoint(x: 0, y: list.adjustedContentInset.top), to: nil).y
        try #require(listTop - cutTop > 1 && listTop - cutTop < 59, "row 10 is not cut by the top edge (\(listTop - cutTop) pt above it)")

        // Row 10 grows 30 pt above the reader's top edge.
        let below = try #require(top(list, 11))
        rows[10].height = 90
        controller.update(items: rows, edge: .end)
        settle(list)
        let grown = try #require(list.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame.height)
        try #require(abs(grown - 90) < 0.5, "row 10 measured \(grown) pt: the growth did not land")
        let still = try #require(top(list, 11))
        try #require(abs(still - below) <= 0.5, "the row under the grown row moved \(still - below) pt")

        // The person's next step down the list, the same way as the correction: it stands.
        list.tracksInTests = true
        defer { list.tracksInTests = false }
        let before = try #require(top(list, 12))
        list.contentOffset.y += 12
        list.setNeedsLayout()
        list.layoutIfNeeded()
        let after = try #require(top(list, 12))
        #expect(abs((after - before) + 12) <= 0.5, "the person's 12 pt step moved row 12 by \(after - before) pt")
    }
}
#endif
