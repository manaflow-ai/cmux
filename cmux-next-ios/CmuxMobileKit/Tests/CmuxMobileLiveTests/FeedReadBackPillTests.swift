#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// Events read back from disk (`loadOlder`) are old events, never new ones: the "N new" pill does
/// not count them. Their ids were never shown (the window spilled them first), so both of the
/// pill's counts took them for new: the apply's (the window keeps an open ask past its 500 events,
/// at its time near the end, so a page read back lands above that ask and above a reader there:
/// "100 new"), and the count of rows held while the list moves (every row it never showed, wherever
/// it was: "100 new" while a fling to the end decelerated, taken back at rest).
@MainActor @Suite(.serialized) struct FeedReadBackPillTests {
    static func item(_ index: Int, ask: Bool = false) -> FeedItem {
        var item = FeedSpillTests.item(index, ask: ask)
        // Each event from its own chat: one chat's run folds into a stack (`FeedStacks`).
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
        // the 200 between them go to disk.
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
        await FeedVisibleRowsTests.settle(window, list, rows: 540)

        // The reader reaches the asks at the end, and the next page comes back from disk: the list
        // asks for it as the rows near its end show (`loadOlder`), or the test reads it.
        list.scrollTo(id: "e30", animated: false)
        await FeedVisibleRowsTests.settle(window, list, rows: 540)
        let table = try #require(list.collectionView)
        // The asks are the list's last rows, so the offset is clamped at its end: the row at the top is
        // one of them (e31 on an iPhone 17 Pro), whichever it is.
        let before = Self.topRow(table)
        // Typed steps, not one chain in the macro: the chain timed out the type checker in a combined build.
        let beforeName: String = before ?? "none"
        let beforeNumber: Int? = before.flatMap { (name: String) -> Int? in Int(name.dropFirst()) }
        let atTheAsks: Bool = beforeNumber.map { (number: Int) -> Bool in number < 40 } ?? false
        try #require(atTheAsks, "the reader is not at the asks: \(beforeName) at the top")
        let deadline = Date().addingTimeInterval(10)
        while store.olderOnDisk == 200 || store.isLoadingOlder, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(16))
        }
        if store.olderOnDisk == 200 { await store.loadOlderPage() }
        #expect(store.olderOnDisk == 100)
        // The page (e299 to e200) is older than the window's events and newer than the asks.
        #expect(store.visibleItems.count == 640)
        #expect(store.visibleItems.firstIndex { $0.id == "e200" }.map { $0 < store.visibleItems.firstIndex { $0.id == "e39" } ?? 0 } == true)

        update()
        await FeedVisibleRowsTests.settle(window, list, rows: 640)
        #expect(control.newAbove == 0, "the pill counts \(control.newAbove) events read back from disk as new")
        #expect(Self.topRow(table) == before, "the reader's row moved: \(Self.topRow(table) ?? "none") at the top, not \(before ?? "none")")
    }

    /// While the person scrolls, held rows count for the pill only above the reader's row: a page read
    /// back at the end comes in below the reader, and is not new to them.
    @Test func heldRowsCountOnlyAboveTheReader() {
        let shown = (0..<50).map { "e\($0)" }
        let known = Set(shown)
        let page = (100..<200).map { "old\($0)" }
        let next = shown + page
        #expect(FeedListPlan.heldNewAbove(next, anchor: "e40", known: known.contains) == 0,
                "a page read back below the reader counts as new")
        // Live events on top are new above the reader; a fold line is never new.
        #expect(FeedListPlan.heldNewAbove(["live1", "live2"] + next, anchor: "e40", known: known.contains) == 2)
        #expect(FeedListPlan.heldNewAbove([FeedStacks.foldID(head: "e0"), "live1"] + next, anchor: "e40", known: known.contains) == 1)
        // No row to be above (the reader's row left): the apply at rest counts.
        #expect(FeedListPlan.heldNewAbove(["live1"] + next, anchor: nil, known: known.contains) == 0)
        #expect(FeedListPlan.heldNewAbove(["live1"] + next, anchor: "gone", known: known.contains) == 0)
    }

    /// The held count's wiring (review round 3, L4): while a finger holds the list, rows the list never
    /// showed arrive both above the reader (live events) and below (older events the Mac reports again).
    /// The pill counts only the ones above while they wait, and the apply at rest keeps that count.
    @Test func whileHeldOnlyRowsAboveTheReaderCountAsNew() async throws {
        let control = FeedListControl()
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: control)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var items = (100..<160).reversed().map { Self.item($0) }
        let update = { list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0)) }
        update()
        await FeedVisibleRowsTests.settle(window, list, rows: 60)
        list.scrollTo(id: "e130", animated: false)
        await FeedVisibleRowsTests.settle(window, list, rows: 60)
        let table = try #require(list.collectionView)
        let before = try #require(Self.topRow(table), "no row at the top")
        try #require(control.newAbove == 0)

        // A finger holds the list: changes wait for rest (FEED-15).
        list.fingerOnList = { _ in true }
        let above = (200..<203).reversed().map { Self.item($0) }
        let below = (40..<45).reversed().map { Self.item($0) }
        items = above + items + below
        update()
        // The held apply runs on the next pass of the run loop.
        let deadline = Date().addingTimeInterval(2)
        while list.hasPendingWork, Date() < deadline { try? await Task.sleep(for: .milliseconds(16)) }
        #expect(control.newAbove == 3, "while held the pill counts \(control.newAbove), not the 3 rows above the reader")
        #expect(table.numberOfRows(inSection: 1) == 60, "the rows did not wait for rest")

        // At rest the held rows apply with the reader's row kept, and the count stays the rows above.
        list.fingerOnList = { _ in false }
        list.scrollViewDidEndDragging(table, willDecelerate: false)
        await FeedVisibleRowsTests.settle(window, list, rows: 68)
        #expect(control.newAbove == 3, "at rest the pill counts \(control.newAbove), not the 3 rows above the reader")
        #expect(Self.topRow(table) == before, "the reader's row moved: \(Self.topRow(table) ?? "none") at the top, not \(before)")
    }
}
#endif
