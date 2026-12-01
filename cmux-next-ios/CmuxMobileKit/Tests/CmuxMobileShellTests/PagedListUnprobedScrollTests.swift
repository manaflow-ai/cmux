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

    /// The window y of the list's visible top edge. A scroll view's own coordinates are its bounds,
    /// whose origin is the offset: content y 0 is not the top edge once the list has scrolled.
    private func topEdge(_ list: UICollectionView) -> CGFloat {
        list.convert(CGPoint(x: 0, y: list.bounds.minY + list.adjustedContentInset.top), to: nil).y
    }

    /// The person scrolls to rows never drawn before, so the row cut by the top edge measures on its
    /// way into view, above the reader (the class ``PagedListLayout`` corrects: a new chat at the top of
    /// Agent Chats while the reader is down the list, a Dynamic Type change, a rotation). The layout
    /// keeps the rows below it still with an offset correction made inside the pass, which no offset
    /// move pays off. Left pending (with no probe nothing ended the ledger's interval), it took the
    /// person's next step the same way for UIKit's correction, and the next pass held the reader
    /// against it and undid the step: the list stuck under the finger.
    ///
    /// Not a row grown by an update: the row cut by the top edge is also the anchor's first row, and
    /// which row an update keeps still around it is the anchor's own rule, not the ledger's.
    @Test func aPersonsStepAfterARowAboveTheReaderMeasuredStands() throws {
        // Taller than the list's estimate, so each row measures when it first comes into view.
        let rows = (0 ..< 200).map { Row(id: $0, height: 100) }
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

        // The person scrolls far down the list, to rows not drawn yet, leaving row 50 cut by the top
        // edge, and lets go.
        let estimated = try #require(list.layoutAttributesForItem(at: IndexPath(item: 50, section: 0)))
        try #require(abs(estimated.frame.height - 100) > 1, "row 50 has its real height before it was drawn")
        list.tracksInTests = true
        list.contentOffset.y = estimated.frame.minY + 20 - list.adjustedContentInset.top
        settle(list)
        list.tracksInTests = false
        settle(list)
        let measured = try #require(list.layoutAttributesForItem(at: IndexPath(item: 50, section: 0))?.frame.height)
        try #require(abs(measured - 100) < 0.5, "row 50 measured \(measured) pt on its way into view, not 100")
        let cut = topEdge(list) - (try #require(top(list, 50)))
        try #require(cut > 1 && cut < 99, "row 50 is not cut by the top edge (its top is \(cut) pt above it)")

        // The person's next step down the list, the same way as the correction: it stands.
        list.tracksInTests = true
        defer { list.tracksInTests = false }
        let before = try #require(top(list, 52))
        list.contentOffset.y += 12
        list.setNeedsLayout()
        list.layoutIfNeeded()
        let after = try #require(top(list, 52))
        #expect(abs((after - before) + 12) <= 0.5, "the person's 12 pt step moved row 52 by \(after - before) pt")
    }
}
#endif
