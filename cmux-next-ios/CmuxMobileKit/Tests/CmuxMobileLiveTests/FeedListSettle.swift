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
        let deadline = Date().addingTimeInterval(120)
        var quiet = 0, idleWrong = 0, shown = 0
        while Date() < deadline, quiet < 4, idleWrong < 120 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
            let table = list.collectionView
            shown = (table?.numberOfSections ?? 0) > 1 ? table?.numberOfRows(inSection: 1) ?? 0 : 0
            let idle = !list.hasPendingWork
            quiet = idle && shown == rows ? quiet + 1 : 0
            idleWrong = idle && shown != rows ? idleWrong + 1 : 0
        }
        #expect(shown == rows, "the list settled showing \(shown) event rows, not \(rows)", sourceLocation: sourceLocation)
    }
}
#endif
