#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// FEED-15 (SH-11: "the user would hate any shift in what they're seeing unless it has to do with the
/// content they're actually seeing in the viewport"): a row that changes height above the reader's
/// screen, or across its top edge, never moves the rows on it. Each case places the list mid-list at
/// rest, changes one row, lets every table update end (a non-animated batch update ends a main-queue
/// turn later by setting back the offset it began with: #66322), and reads the reader's row (the first
/// event row whose top is on screen) where it was, within half a point.
@MainActor @Suite(.serialized) struct FeedReaderStaysTests {
    static let rows = 120

    @MainActor struct Rig {
        let list: FeedListController
        let window: UIWindow
        var items: [FeedItem]
        var table: UITableView { list.collectionView! }

        mutating func change(_ index: Int, extra: Int) async {
            items[index] = FeedVisibleRowsTests.item(index, extra: extra)
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
            await FeedVisibleRowsTests.settle(window, list, rows: items.count)
            await Self.endUpdates(window)
        }

        /// Main-queue turns enough for every table update to end (each ends one turn after it began).
        static func endUpdates(_ window: UIWindow) async {
            for _ in 0 ..< 8 {
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// The list at rest with `reader` the first row whose top is on screen, `above` points of the row
    /// before it left across the top edge (0: the reader's top at the top edge).
    static func rig(reader: Int, across above: CGFloat = 0, extra: [Int: Int] = [:]) async -> Rig {
        let items = (0 ..< rows).map { FeedVisibleRowsTests.item($0, extra: extra[$0] ?? 0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        let rig = Rig(list: list, window: window, items: items)
        list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        await FeedVisibleRowsTests.settle(window, list, rows: rows)
        list.scrollTo(id: "e\(reader)", animated: false)
        await FeedVisibleRowsTests.settle(window, list, rows: rows)
        if above > 0 {
            // The row before the reader straddles the top edge: `above` points of it are above the screen.
            let table = rig.table
            let path = IndexPath(row: reader - 1, section: 1)
            let top = table.contentOffset.y + table.adjustedContentInset.top
            table.contentOffset.y += table.rectForRow(at: path).minY + above - top
            await FeedVisibleRowsTests.settle(window, list, rows: rows)
        }
        await Rig.endUpdates(window)
        return rig
    }

    /// The first event row whose top is on screen, and its top's distance from the top of the screen.
    static func reader(_ table: UITableView) -> (id: String, y: CGFloat)? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        let rows = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        guard let path = rows.first(where: { table.rectForRow(at: $0).minY >= top - 0.5 }) else { return nil }
        return ("e\(path.row)", table.rectForRow(at: path).minY - top)
    }

    /// Where `id`'s top is now, from the top of the screen: the same row read before, followed by its
    /// id as FeedShiftProbe follows it (a row above that shrinks may bring its own top on screen).
    static func y(of id: String, _ table: UITableView) -> CGFloat? {
        guard let row = Int(id.dropFirst()), table.numberOfSections > 1, row < table.numberOfRows(inSection: 1) else { return nil }
        return table.rectForRow(at: IndexPath(row: row, section: 1)).minY - (table.contentOffset.y + table.adjustedContentInset.top)
    }

    /// The reader's row (read before the change) moved by at most half a point.
    static func expectStays(_ before: (id: String, y: CGFloat)?, _ table: UITableView, _ what: String) {
        guard let before else { return }
        let after = y(of: before.id, table)
        #expect(abs((after ?? .infinity) - before.y) <= 0.5, "\(what) and the reader's row \(before.id) moved \((after ?? .infinity) - before.y) pt")
    }

    /// A row two screens of rows above the reader grows three lines: the rows on screen stay.
    @Test func aRowAboveTheScreenGrows() async {
        var rig = await Self.rig(reader: 60)
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        #expect(before?.id == "e60", "placed at \(before?.id ?? "nil"), not e60")
        await rig.change(56, extra: 3)
        Self.expectStays(before, rig.table, "a row above the screen grew")
    }

    /// The row across the top edge grows three lines: its part on screen and the rows below it stay;
    /// it grows up, above the screen.
    @Test func theRowAcrossTheTopGrows() async {
        var rig = await Self.rig(reader: 60, across: 30)
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        #expect(before?.id == "e60", "placed at \(before?.id ?? "nil"), not e60")
        await rig.change(59, extra: 3)
        Self.expectStays(before, rig.table, "the row across the top grew")
    }

    /// The row across the top edge shrinks three lines: the rows below it stay.
    @Test func theRowAcrossTheTopShrinks() async {
        var rig = await Self.rig(reader: 60, across: 30, extra: [59: 3])
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        #expect(before?.id == "e60", "placed at \(before?.id ?? "nil"), not e60")
        await rig.change(59, extra: 0)
        Self.expectStays(before, rig.table, "the row across the top shrank")
    }
}
#endif
