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

    /// The window's newest rows are unfolded and the rest fold into one chat's stack: a hundred events
    /// are a hundred rows at the top but one row below. A reader at the list's end reads the next
    /// page; the slide drops only events above the reader's bound, never the rows they are on (FEED-15).
    @Test func aSlideNeverDropsTheReadersRows() async throws {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
        func item(_ index: Int) -> FeedItem { index >= 2900 ? FeedReadBackPillTests.item(index) : FeedSpillTests.item(index) }
        for start in stride(from: 0, to: 3000, by: 500) { store.mergeHistory((start..<(start + 500)).map(item)) }
        for _ in 0..<5 { await store.loadOlderPage() }
        #expect(store.items.count == FeedStore.memoryCap)

        let control = FeedListControl()
        let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: control)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let update = {
            list.update(items: store.visibleItems, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }
        func quiet() async {
            let deadline = Date().addingTimeInterval(30)
            var calm = 0
            while calm < 6, Date() < deadline {
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                calm = list.hasPendingWork || store.isLoadingOlder || store.isLoadingNewer ? 0 : calm + 1
            }
        }
        update()
        await quiet()
        let table = try #require(list.collectionView)
        // To the list's end: the rows near it ask for the next page (the list's own request, which
        // lands after this turn: the reader's row is read before it).
        let disk = store.olderOnDisk
        let last = try #require(store.visibleItems.last?.id)
        list.scrollTo(id: last, animated: false)
        window.layoutIfNeeded()
        let before = try #require(FeedReadBackPillTests.topRow(table), "no row at the top")
        await quiet()
        // The list asks again as it shows what the store holds; a few rounds of that.
        var states: [String] = []
        for _ in 0..<4 {
            update()
            await quiet()
            list.scrollViewDidEndDecelerating(table)
            await quiet()
            states.append("\(store.olderOnDisk)/\(store.newerOnDisk)/\(store.items.first?.id ?? "-")")
        }
        #expect(store.olderOnDisk < disk, "the list never read the next page")
        // The reader is still: the window settles (no page back and forth between the two edges).
        #expect(states.suffix(2).count == 2 && states.suffix(2).first == states.last, "the window kept moving: \(states)")
        #expect(store.items.count <= FeedStore.memoryCap)
        #expect(store.item(id: before) != nil, "the slide dropped \(before), the reader's row")
        #expect(FeedReadBackPillTests.topRow(table) == before, "the reader's row moved: \(FeedReadBackPillTests.topRow(table) ?? "none") at the top, not \(before)")
    }
}
#endif
