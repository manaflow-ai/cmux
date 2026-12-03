#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// Events read back from disk (`loadOlder`) are old events, never new ones: the "N new" pill does
/// not count them. Their ids were never shown (the window spilled them first), so the pill's
/// count took them for new: the apply's (the window keeps an open ask past its 500 events,
/// at its time near the end, so a page read back lands above that ask and above a reader there:
/// "100 new").
@MainActor @Suite(.serialized) struct FeedReadBackPillTests {
    static func item(_ index: Int, ask: Bool = false) -> FeedItem {
        var item = FeedSpillTests.item(index, ask: ask)
        // Each event from its own chat.
        item.tabID = "t\(index)"
        return item
    }

    /// The first event row on screen.
    static func topRow(_ table: UITableView) -> String? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        let rows = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        guard let row = rows.first(where: { table.rectForRow(at: $0).maxY > top + 0.5 }) else { return nil }
        return (table.cellForRow(at: row) as? FeedRowCell)?.layout?.key.item.id
    }

    @Test func aPageReadBackAboveTheReaderIsNotNew() async throws {
        let store = FeedStore(items: [])
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
        // 40 open asks, then 700 newer events: the window keeps the newest 500 and the asks, and
        // the 200 between them go to disk (two pages of 100).
        for index in 0..<40 { store.insert(Self.item(index, ask: true), atTop: true) }
        for index in 100..<800 { store.insert(Self.item(index), atTop: true) }
        #expect(store.visibleItems.count == 540)
        #expect(store.olderOnDisk == 200)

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
        await FeedListSettle.settle(window, list, rows: 540)

        // The reader reaches the asks at the end, and the next page comes back from disk: the list
        // asks for it as the rows near its end show (`loadOlder`), or the test reads it.
        list.scrollTo(id: "e30", animated: false)
        await FeedListSettle.settle(window, list, rows: 540)
        let table = try #require(list.collectionView)
        // The asks are the list's last rows, so the offset is clamped at its end: the row at the top is
        // one of them (e31 on an iPhone 17 Pro), whichever it is.
        let before = Self.topRow(table)
        try #require(before.flatMap { Int($0.dropFirst()) }.map { $0 < 40 } == true, "the reader is not at the asks: \(before ?? "none") at the top")
        let deadline = Date().addingTimeInterval(10)
        while store.olderOnDisk == 200 || store.isLoadingOlder, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(16))
        }
        if store.olderOnDisk == 200 { await store.loadOlderPage() }
        // One page or both: this list gives its rows exact heights, so the rows near its end show
        // in one layout pass and more than one of them can ask for a page before the first is read.
        let readBack = 200 - store.olderOnDisk
        #expect(readBack == 100 || readBack == 200)
        #expect(store.visibleItems.count == 540 + readBack)
        // The pages (e299 down) are older than the window's events and newer than the asks.
        let lastReadBack = store.visibleItems.lastIndex { (Int($0.id.dropFirst()) ?? 0) >= 100 && (Int($0.id.dropFirst()) ?? 0) < 300 }
        #expect(lastReadBack.map { $0 < store.visibleItems.firstIndex { $0.id == "e39" } ?? 0 } == true)

        update()
        await FeedListSettle.settle(window, list, rows: 540 + readBack)
        #expect(control.newAbove == 0, "the pill counts \(control.newAbove) events read back from disk as new")
        #expect(Self.topRow(table) == before, "the reader's row moved: \(Self.topRow(table) ?? "none") at the top, not \(before ?? "none")")
    }
}
#endif
