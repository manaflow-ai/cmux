#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit

/// MEM-CAP in the list (FEED-15): as the window slides, rows leave and come back above the reader,
/// far off screen; the reader's row stays where it is and nothing counts as new.
@MainActor @Suite(.serialized) struct FeedMemoryCapListTests {
    @Test func rowsLeavingAndComingBackAboveTheReaderDoNotMoveIt() async throws {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
        // Each event from its own chat, so no run folds into a stack.
        for start in stride(from: 0, to: 3000, by: 500) {
            store.mergeHistory((start..<(start + 500)).map { FeedReadBackPillTests.item($0) })
        }
        #expect(store.visibleItems.count == FeedStore.memoryLimit)

        let control = FeedListControl()
        let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: control)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let update = {
            list.update(items: store.visibleItems, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }
        update()
        await FeedVisibleRowsTests.settle(window, list, rows: store.visibleItems.count)
        list.scrollTo(id: "e2700", animated: false)
        await FeedVisibleRowsTests.settle(window, list, rows: store.visibleItems.count)
        let table = try #require(list.collectionView)
        let before = try #require(FeedReadBackPillTests.topRow(table), "no row at the top")

        func idle() async {
            let deadline = Date().addingTimeInterval(10)
            while store.isLoadingOlder || store.isLoadingNewer, Date() < deadline { try? await Task.sleep(for: .milliseconds(16)) }
        }
        // Seven pages older: five fill the window to the cap, two slide it, sending the 200 newest
        // events (all above the reader) to disk.
        var moved: [String] = []
        for _ in 0..<7 {
            await idle()
            await store.loadOlderPage()
            update()
            await FeedVisibleRowsTests.settle(window, list, rows: store.visibleItems.count)
            if let top = FeedReadBackPillTests.topRow(table), top != before { moved.append(top) }
        }
        #expect(store.items.count == FeedStore.memoryCap)
        #expect(store.newerOnDisk == 200)
        #expect(store.item(id: "e2999") == nil)
        #expect(moved.isEmpty, "the reader's row moved as rows left above it: \(moved) at the top, not \(before)")

        // A page comes back above the reader: it stays put, and the rows are not new.
        await idle()
        await store.loadNewerPage()
        update()
        await FeedVisibleRowsTests.settle(window, list, rows: store.visibleItems.count)
        #expect(store.newerOnDisk == 100)
        #expect(store.items.first?.id == "e2899")
        #expect(FeedReadBackPillTests.topRow(table) == before, "the reader's row moved: \(FeedReadBackPillTests.topRow(table) ?? "none") at the top, not \(before)")
        #expect(control.newAbove == 0, "the pill counts \(control.newAbove) rows read back from disk as new")
    }
}
#endif
