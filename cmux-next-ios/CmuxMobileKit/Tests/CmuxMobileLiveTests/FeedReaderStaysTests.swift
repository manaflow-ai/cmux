#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// FEED-15 (SH-11: "the user would hate any shift in what they're seeing unless it has to do with the
/// content they're actually seeing in the viewport"): a row that changes height above the reader's
/// screen, or across its top edge, and a row the table measures late, never move the rows on it. Each
/// case places the list mid-list at rest, makes one change, lets every table update end (a
/// non-animated batch update ends a main-queue turn later by setting back the offset it began with:
/// #66322), and reads the reader's row (the first event row whose top was on screen) where it was,
/// within half a point.
@MainActor @Suite(.serialized) struct FeedReaderStaysTests {
    static let rows = 120

    /// Event `index`, one to four lines (plus `extra`), each in its own tab: the Feed folds a chat's run
    /// of events into one row and a fold line, so rows of one tab would fold into one stack.
    static func item(_ index: Int, extra: Int = 0, id: String? = nil) -> FeedItem {
        var item = FeedVisibleRowsTests.item(index, extra: extra)
        if let id { item.id = id }
        item.tabID = "t-\(item.id)"
        return item
    }

    @MainActor struct Rig {
        let list: FeedListController
        let window: UIWindow
        var items: [FeedItem]
        var table: UITableView { list.collectionView! }

        func show() async {
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
            await FeedVisibleRowsTests.settle(window, list, rows: items.count)
            await Self.endUpdates(window)
        }

        mutating func change(_ index: Int, extra: Int) async {
            let id = items[index].id
            items[index] = FeedReaderStaysTests.item(index, extra: extra, id: id)
            await show()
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
    static func rig(reader: Int, across above: CGFloat = 0, extra: [Int: Int] = [:]) async throws -> Rig {
        let items = (0 ..< rows).map { item($0, extra: extra[$0] ?? 0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        let rig = Rig(list: list, window: window, items: items)
        await rig.show()
        try #require(rig.table.numberOfSections > 1 && rig.table.numberOfRows(inSection: 1) == rows,
                     "the list shows \(rig.table.numberOfSections > 1 ? rig.table.numberOfRows(inSection: 1) : 0) rows, not \(rows)")
        // As when the person scrolled down to it: every row above the reader was on screen, so the
        // table holds its height (a jump there would leave them at the 140 pt guess).
        for row in 0 ..< reader { _ = rig.table.rectForRow(at: IndexPath(row: row, section: 1)) }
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
        let placed = Self.reader(rig.table)
        try #require(placed?.id == "e\(reader)", "placed at \(placed?.id ?? "nil"), not e\(reader)")
        return rig
    }

    /// The event id a cell on screen shows.
    static func id(at path: IndexPath, _ table: UITableView) -> String? {
        (table.cellForRow(at: path) as? FeedRowCell)?.layout?.key.item.id
    }

    /// The first event row whose top is on screen, and its top's distance from the top of the screen.
    static func reader(_ table: UITableView) -> (id: String, y: CGFloat)? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        let rows = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.sorted()
        guard let path = rows.first(where: { table.rectForRow(at: $0).minY >= top - 0.5 }), let id = id(at: path, table) else { return nil }
        return (id, table.rectForRow(at: path).minY - top)
    }

    /// Where `id`'s top is now, from the top of the screen (nil when it is no longer on screen).
    static func y(of id: String, _ table: UITableView) -> CGFloat? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        let path = (table.indexPathsForVisibleRows ?? []).first { $0.section == 1 && Self.id(at: $0, table) == id }
        return path.map { table.rectForRow(at: $0).minY - top }
    }

    /// The reader's row (read before the change, followed by its id) moved by at most half a point.
    static func expectStays(_ before: (id: String, y: CGFloat)?, _ table: UITableView, _ what: String) {
        guard let before else { return }
        let after = y(of: before.id, table)
        #expect(abs((after ?? .infinity) - before.y) <= 0.5, "\(what) and the reader's row \(before.id) moved \((after ?? .infinity) - before.y) pt")
    }

    /// The rows wholly above the screen: before the first row the table shows. Read from the rows it
    /// shows, never from a row's rect above them: `rectForRow(at:)` measures the row (no guess).
    static func rowsAbove(_ table: UITableView) -> [IndexPath] {
        guard let first = (table.indexPathsForVisibleRows ?? []).filter({ $0.section == 1 }).min() else { return [] }
        return (0 ..< first.row).map { IndexPath(row: $0, section: 1) }
    }

    /// The table measures the rows above the screen, as an accessibility walk or a scroll up does: each
    /// row's rect, with no guess (`rectForRow(at:)`), nearest first, then a layout pass.
    static func measureAbove(_ rig: Rig) async {
        let table = rig.table
        for path in rowsAbove(table).reversed() { _ = table.rectForRow(at: path) }
        table.setNeedsLayout()
        table.layoutIfNeeded()
        await Rig.endUpdates(rig.window)
    }

    // MARK: Restore after the update ends

    /// A row two screens of rows above the reader grows three lines: the rows on screen stay.
    @Test func aRowAboveTheScreenGrows() async throws {
        var rig = try await Self.rig(reader: 60)
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        await rig.change(50, extra: 3)
        Self.expectStays(before, rig.table, "a row above the screen grew")
    }

    /// The list rests 12 pt below its true top (FeedArrivalShiftUITests' RestJustBelowTop) and rows
    /// arrive on top: the reader's row stays, the list does not go to the top (aee7db2c: the restore was
    /// undone by the table ending the insert's update, "offset -455.3 to -104", and every row moved down).
    @Test func rowsArrivingJustBelowTheTopKeepTheReader() async throws {
        var rig = try await Self.rig(reader: 0)
        defer { rig.window.isHidden = true }
        let table = rig.table
        let top = -table.adjustedContentInset.top
        table.contentOffset.y = top + 12
        await FeedVisibleRowsTests.settle(rig.window, rig.list, rows: Self.rows)
        await Rig.endUpdates(rig.window)
        let before = Self.reader(table)
        try #require(before != nil, "no row on screen 12 pt below the top")
        try #require(abs(table.contentOffset.y - (top + 12)) <= 0.5, "the list is at \(table.contentOffset.y), not 12 pt below the top \(top)")
        for round in 0 ..< 3 {
            rig.items.insert(Self.item(300 + round, extra: 2, id: "new-\(round)"), at: 0)
            await rig.show()
        }
        let trace = (table.accessibilityValue ?? "").suffix(1500)
        Self.expectStays(before, table, "rows arrived while the list rested 12 pt below the top (trace: \(trace))")
        #expect(table.contentOffset.y > top + 12.5, "the list stayed at or went to the top (\(table.contentOffset.y)) as rows arrived above the reader")
    }

    // MARK: The row across the top edge (b)

    /// The row across the top edge grows three lines: its part on screen and the rows below it stay;
    /// it grows up, above the screen.
    @Test func theRowAcrossTheTopGrows() async throws {
        var rig = try await Self.rig(reader: 60, across: 30)
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        await rig.change(59, extra: 3)
        Self.expectStays(before, rig.table, "the row across the top grew")
    }

    /// The row across the top edge shrinks three lines: the rows below it stay.
    @Test func theRowAcrossTheTopShrinks() async throws {
        var rig = try await Self.rig(reader: 60, across: 30, extra: [59: 3])
        defer { rig.window.isHidden = true }
        let before = Self.reader(rig.table)
        await rig.change(59, extra: 0)
        Self.expectStays(before, rig.table, "the row across the top shrank")
    }

    // MARK: Rows above the screen hold their own height (c, the cause)

    /// Every row above the screen: the table's figure for it (the estimate) and its height. A row the
    /// list never laid out holds the 140 pt estimate, and the table takes its height later.
    static func wrongEstimatesAbove(_ rig: Rig) -> [String] {
        let table = rig.table
        let list = rig.list
        let above = rowsAbove(table)
        // Estimates first: a height query lays the row out and records it.
        let estimates = above.map { list.tableView(table, estimatedHeightForRowAt: $0) }
        return zip(above, estimates).compactMap { path, estimate in
            let height = list.tableView(table, heightForRowAt: path)
            return abs(estimate - height) > 0.5 ? "row \(path.row): estimate \(Int(estimate)), height \(Int(height))" : nil
        }
    }

    /// A row far above the screen changes (three more lines): the list lays it out before it shows, so
    /// the table never holds it at a guess, and a later look at the rows above moves nothing.
    @Test func aRowFarAboveTheScreenChangesAtItsHeight() async throws {
        var rig = try await Self.rig(reader: 60)
        defer { rig.window.isHidden = true }
        try #require(Self.wrongEstimatesAbove(rig).isEmpty, "a row above the screen held a guess before the change")
        let before = Self.reader(rig.table)
        await rig.change(10, extra: 3)
        Self.expectStays(before, rig.table, "a row far above the screen changed")
        let wrong = Self.wrongEstimatesAbove(rig)
        #expect(wrong.isEmpty, "rows above the screen held a guess, not their height: \(wrong.prefix(4))")
        await Self.measureAbove(rig)
        Self.expectStays(before, rig.table, "the table measured the rows above")
    }

    /// Rows arrive at the top, far above the reader: each is laid out before it shows.
    @Test func rowsArrivingFarAboveTheScreenComeAtTheirHeight() async throws {
        var rig = try await Self.rig(reader: 60)
        defer { rig.window.isHidden = true }
        try #require(Self.wrongEstimatesAbove(rig).isEmpty, "a row above the screen held a guess before the arrivals")
        let before = Self.reader(rig.table)
        rig.items.insert(contentsOf: (0 ..< 3).map { Self.item(200 + $0, extra: 3, id: "new-\($0)") }, at: 0)
        await rig.show()
        Self.expectStays(before, rig.table, "rows arrived above the screen")
        let wrong = Self.wrongEstimatesAbove(rig)
        #expect(wrong.isEmpty, "rows above the screen held a guess, not their height: \(wrong.prefix(4))")
        await Self.measureAbove(rig)
        Self.expectStays(before, rig.table, "the table measured the rows above")
    }

    // MARK: Any height the table takes in on its own (the class)

    /// A rotation lays out only the rows on screen at the new width: the rows above hold a guess until
    /// the table measures them (an accessibility walk, a scroll up). That measure moves no row on screen.
    @Test func aLateMeasureAboveTheScreenMovesNothing() async throws {
        let (rig, before) = try await Self.lateMeasure()
        defer { rig.window.isHidden = true }
        Self.expectStays(before, rig.table, "the table measured rows above the screen held at a guess")
    }

    /// The late-measure case: the list rotated with the reader mid-list, then the table measures every
    /// row above the screen (each held at the 140 pt guess) and lays out. The rig and where the reader's
    /// row was before the measure.
    static func lateMeasure(configure: (FeedListController) -> Void = { _ in }) async throws -> (Rig, (id: String, y: CGFloat)) {
        let rig = try await Self.rig(reader: 60)
        configure(rig.list)
        rig.window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        await FeedVisibleRowsTests.settle(rig.window, rig.list, rows: rows)
        await Rig.endUpdates(rig.window)
        guard let before = Self.reader(rig.table) else {
            rig.window.isHidden = true
            throw RigError("no row on screen after the rotation")
        }
        // The guess is there to be corrected: at least one row above holds the estimate.
        try #require(!Self.wrongEstimatesAboveNoLayout(rig).isEmpty, "every row above already held its height: the case tests nothing")
        await Self.measureAbove(rig)
        return (rig, before)
    }

    /// The layout pass is what keeps the reader in `aLateMeasureAboveTheScreenMovesNothing`: with its
    /// guard off (``FeedListController/keepsReaderInLayout``) the same case moves the reader's row by
    /// the rows' heights less their 140 pt guesses, so that test fails without the guard.
    @Test func withoutTheLayoutGuardALateMeasureMovesTheReader() async throws {
        let (rig, before) = try await Self.lateMeasure { $0.keepsReaderInLayout = false }
        defer { rig.window.isHidden = true }
        let after = Self.y(of: before.id, rig.table)
        #expect(abs((after ?? .infinity) - before.y) > 0.5, "without the guard the late measure moved the reader's row \((after ?? .infinity) - before.y) pt")
    }

    struct RigError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Rows above the screen whose estimate is a guess (no height recorded), read without laying any out.
    static func wrongEstimatesAboveNoLayout(_ rig: Rig) -> [Int] {
        let table = rig.table
        return rowsAbove(table)
            .filter { rig.list.tableView(table, estimatedHeightForRowAt: $0) == FeedListController.estimatedRowHeight }
            .map(\.row)
    }
}
#endif
