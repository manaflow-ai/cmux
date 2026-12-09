#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import Testing
import UIKit

/// Waits for a Feed list in a test window to show `rows` event rows with no snapshot or layout batch
/// on its way, laying the window out each frame (the list's tests read frames only once it is still).
@MainActor
enum FeedListSettle {
    static func settle(_ window: UIWindow, _ list: FeedListController, rows: Int,
                       sourceLocation: SourceLocation = #_sourceLocation) async {
        var deadline = AwakeDeadline(.seconds(120))
        var quiet = 0, idleWrong = 0, shown = 0
        while quiet < 4, idleWrong < 120, deadline.hasTimeLeft() {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
            let table = list.collectionView
            shown = (table?.numberOfSections ?? 0) > 1 ? table?.numberOfRows(inSection: 1) ?? 0 : 0
            let idle = !list.hasPendingWork
            quiet = idle && shown == rows ? quiet + 1 : 0
            idleWrong = idle && shown != rows ? idleWrong + 1 : 0
        }
        #expect(shown == rows, "the list settled showing \(shown) event rows, not \(rows)", sourceLocation: sourceLocation)
    }

    /// Event `e<index>`, its body one to four lines (plus `extra`), so rows differ in height.
    static func item(_ index: Int, extra: Int = 0) -> FeedItem {
        let lines = (0 ... (index % 4) + extra).map { "Line \($0) of event \(index): the agent finished a step." }
        var item = FeedListPlanTests.item("e\(index)", lines.joined(separator: "\n"), ago: Double(index))
        item.tabID = "t\(index)"
        return item
    }

    /// Rows on screen whose height is not their layout's at the table's width.
    static func staleRows(_ list: FeedListController) -> [String] {
        guard let table = list.collectionView else { return ["no table"] }
        let width = Int(table.bounds.width.rounded())
        return (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.compactMap { (indexPath: IndexPath) -> String? in
            guard let cell = table.cellForRow(at: indexPath) as? FeedRowCell, let layout = cell.layout else { return "e\(indexPath.row):no cell" }
            let height = table.rectForRow(at: indexPath).height
            guard layout.key.width != width || abs(height - layout.height) > 0.5 else { return nil }
            return "e\(indexPath.row):\(Int(height))/\(Int(layout.height))@\(layout.key.width)"
        }
    }
}
#endif
