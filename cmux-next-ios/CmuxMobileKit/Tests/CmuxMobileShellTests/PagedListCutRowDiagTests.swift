#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Diagnosis only (never lands): which setup lets a visible row's growth land in the unit host
/// (0ed39f9c: row 10 measured 60 after asking for 82, as the stack's direct suite did at 1a53607a
/// and d2852097). Every reading goes out through Issue.record.
@MainActor
@Suite(.serialized) struct PagedListCutRowDiagTests {
    typealias Row = PagedListCutRowAnchorTests.Row
    typealias RowView = PagedListCutRowAnchorTests.RowView

    private func settle(_ list: UICollectionView, turns: Int = 6, wait: TimeInterval = 0.02) {
        for _ in 0 ..< turns {
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(wait))
        }
    }

    private func top(_ list: UICollectionView, _ item: Int) -> CGFloat {
        guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return .nan }
        return list.convert(attributes.frame.origin, to: nil).y
    }

    private func fits(_ list: UICollectionView, _ item: Int) -> CGFloat {
        guard let cell = list.cellForItem(at: IndexPath(item: item, section: 0)) else { return -1 }
        return cell.contentView.systemLayoutSizeFitting(CGSize(width: list.bounds.width, height: 0),
                                                        withHorizontalFittingPriority: .required,
                                                        verticalFittingPriority: .fittingSizeLevel).height
    }

    private func height(_ list: UICollectionView, _ item: Int) -> CGFloat {
        list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame.height ?? -1
    }

    private func run(_ label: String, caches: Bool, longSettle: Bool, reapply: Bool) -> String {
        var rows = (0 ..< 200).map { Row(id: $0) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
        root.view.addSubview(holder)
        let controller = PagedListController<Row, RowView>(direction: .down, row: { RowView(row: $0) },
                                                           edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        controller.cachesHeights = caches
        let list = controller.collectionView
        list.frame = holder.bounds
        holder.addSubview(list)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.update(items: rows, edge: .end)
        settle(list)
        list.tracksInTests = true
        for _ in 0 ..< 2 {
            let row10 = list.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame.minY ?? 0
            list.contentOffset.y = row10 + 20 - list.adjustedContentInset.top
            settle(list)
        }
        list.tracksInTests = false
        settle(list)
        let edge = list.convert(CGPoint(x: 0, y: list.bounds.minY + list.adjustedContentInset.top), to: nil).y
        let cut = edge - top(list, 10)
        let before = top(list, 11)
        rows[10].height = 82
        controller.update(items: rows, edge: .end)
        let inUpdate = height(list, 10)
        if longSettle { settle(list, turns: 10, wait: 0.1) } else { settle(list) }
        if reapply {
            // The same value again, as a second model tick would send: nothing changed, so no reconfigure.
            controller.update(items: rows, edge: .end)
            settle(list)
        }
        let grown = height(list, 10)
        let after = top(list, 11)
        return "\(label): follows=\(controller.followsNewest) cut=\(cut) heightInUpdate=\(inUpdate) grown=\(grown) "
            + "contentFits=\(fits(list, 10)) row11 moved=\(after - before) visible=\(list.indexPathsForVisibleItems.map(\.item).sorted().prefix(4))"
    }

    @Test func diagCutRowGrowth() {
        let lines = [
            run("cache on", caches: true, longSettle: false, reapply: false),
            run("cache off", caches: false, longSettle: false, reapply: false),
            run("cache off, long settle", caches: false, longSettle: true, reapply: false),
            run("cache on, long settle", caches: true, longSettle: true, reapply: false),
        ]
        Issue.record(Comment(rawValue: "DIAG-CUTROW\n" + lines.joined(separator: "\n")))
    }
}
#endif
