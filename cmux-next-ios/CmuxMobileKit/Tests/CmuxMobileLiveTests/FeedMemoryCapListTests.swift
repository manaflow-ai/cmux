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
        await FeedListSettle.settle(window, list, rows: store.visibleItems.count)
        list.scrollTo(id: "e2700", animated: false)
        await FeedListSettle.settle(window, list, rows: store.visibleItems.count)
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
            await FeedListSettle.settle(window, list, rows: store.visibleItems.count)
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
        await FeedListSettle.settle(window, list, rows: store.visibleItems.count)
        #expect(store.newerOnDisk == 100)
        #expect(store.items.first?.id == "e2899")
        #expect(FeedReadBackPillTests.topRow(table) == before, "the reader's row moved: \(FeedReadBackPillTests.topRow(table) ?? "none") at the top, not \(before)")
        #expect(control.newAbove == 0, "the pill counts \(control.newAbove) rows read back from disk as new")
    }

    /// A reader at the list's end reads the next page; the slide drops only events above the
    /// reader's bound, never the rows they are on (FEED-15), and the window settles (no page back
    /// and forth between the edges).
    @Test func aSlideNeverDropsTheReadersRows() async throws {
        try await slideAtTheEnd { FeedReadBackPillTests.item($0) }
    }

    /// At the window's first row while newer events wait on disk the list is not at the Feed's top:
    /// the pill stays. A status-bar tap jumps as the pill does and brings the newest back, at the top.
    @Test func aStatusBarTapWhileDeepReturnsToTheNewest() async throws {
        let rig = try await Rig.deep({ FeedReadBackPillTests.item($0) }, reader: "e2700")
        defer { rig.close() }
        let table = rig.table
        table.contentOffset.y = -table.adjustedContentInset.top
        #expect(!rig.control.atTop, "the window's first row counts as the Feed's top with \(rig.store.newerOnDisk) newer events on disk")
        await rig.quiet()
        #expect(!rig.list.scrollViewShouldScrollToTop(table), "UIKit's own scroll to the top ran")
        try await rig.newest()
    }

    /// A jump from deep (the pill, or a status-bar tap) lands on the newest: no frame from the tap until
    /// the list rests shows the list at its top with any row but the Feed's newest first, and that row
    /// does not move once there (the jump went up first and showed the window's old top for up to a
    /// third of a second before the newest from disk replaced it).
    @Test(arguments: [false, true])
    func aJumpFromDeepShowsOnlyTheNewestAtTheTop(statusBar: Bool) async throws {
        let rig = try await Rig.deep({ FeedReadBackPillTests.item($0) }, reader: "e2700")
        defer { rig.close() }
        let table = rig.table
        #expect(rig.store.newerOnDisk == 200)
        if statusBar {
            #expect(!rig.list.scrollViewShouldScrollToTop(table), "UIKit's own scroll to the top ran")
        } else {
            rig.control.scrollToTop()
        }
        var wrong: [String] = []
        var rowY: [CGFloat] = []
        var calm = 0
        let deadline = Date().addingTimeInterval(20)
        while calm < 30, Date() < deadline {
            rig.update()
            rig.window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
            if table.contentOffset.y + table.adjustedContentInset.top <= 0.5 {
                let top = FeedReadBackPillTests.topRow(table)
                if top != "e2999" { wrong.append(top ?? "none") }
                if let index = table.indexPathsForVisibleRows?.filter({ $0.section == 1 }).min() {
                    rowY.append(table.rectForRow(at: index).minY - table.contentOffset.y)
                }
            }
            let rests = rig.store.newerOnDisk == 0 && !rig.store.isLoadingNewer && !rig.list.hasPendingWork
                && !rig.control.jumpingToTop && rig.control.atTop
            calm = rests ? calm + 1 : 0
        }
        #expect(calm >= 30, "the jump never came to rest at the newest: newer=\(rig.store.newerOnDisk) atTop=\(rig.control.atTop); trace: \(table.accessibilityValue ?? "")")
        #expect(wrong.isEmpty, "frames at the top showed \(Set(wrong).sorted().prefix(5)) first, not the newest (\(wrong.count) frames); trace: \(table.accessibilityValue ?? "")")
        let slide = (rowY.max() ?? 0) - (rowY.min() ?? 0)
        #expect(slide <= 0.5, "the first row moved \(slide) pt at the top")
        #expect(FeedReadBackPillTests.topRow(table) == "e2999")
        #expect(rig.store.items.count <= FeedStore.memoryCap)
    }

    /// A filter while deep (every tenth event an error): a newer page may add no row to show, so none
    /// is asked for; at the list's top, at rest, the Feed returns to its newest (review 10: the
    /// newest were out of reach).
    @Test func aFilteredListAtTheWindowsTopReturnsToTheNewest() async throws {
        let rig = try await Rig.deep({ Self.failing($0, when: $0 % 10 == 0) }, reader: "e2700")
        defer { rig.close() }
        rig.store.filter = .errors
        rig.update()
        await rig.quiet()
        let table = rig.table
        // A fling ends at the top: its end callback comes in the frame of its last move (review 12:
        // the list still counted as moving and never asked again).
        rig.toTop()
        rig.list.scrollViewDidEndDecelerating(table)
        try await rig.newest(top: "e2990")
    }

    /// A filter that matches nothing in the window while its matches wait on disk above it: the list
    /// shows no row (no cell asks for a page, no touch comes), and once it rests the Feed returns to
    /// its newest (review 11: "No matching events" with the matches on disk).
    @Test func aFilterWithNoMatchInTheWindowReturnsToTheNewest() async throws {
        let rig = try await Rig.deep({ Self.failing($0, when: $0 >= 2900) }, reader: "e2700")
        defer { rig.close() }
        rig.store.filter = .errors
        rig.update()
        try await rig.newest(top: "e2999")
    }

    private static func failing(_ index: Int, when fails: Bool) -> FeedItem {
        var item = FeedReadBackPillTests.item(index)
        if fails { item.kind = .failed }
        return item
    }

    /// A list over a store whose window slid seven pages: 200 newer events on disk.
    @MainActor struct Rig {
        let store: FeedStore
        let control: FeedListControl
        let list: FeedListController
        let window: UIWindow
        let table: UITableView

        /// `reader`: the list shows the newest and scrolls there before the window slides; nil: the
        /// list comes up over the slid window.
        static func deep(_ item: @escaping (Int) -> FeedItem, reader: String?) async throws -> Rig {
            let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
            store.useSpill(FeedSpillTests.spill())
            for start in stride(from: 0, to: 3000, by: 500) { store.mergeHistory((start..<(start + 500)).map(item)) }
            let control = FeedListControl()
            let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: control)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            if reader == nil { for _ in 0..<7 { await store.loadOlderPage() } }
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            let table = try #require(list.collectionView)
            let rig = Rig(store: store, control: control, list: list, window: window, table: table)
            rig.update()
            await rig.quiet()
            if let reader {
                list.scrollTo(id: reader, animated: false)
                await rig.quiet()
                for _ in 0..<7 {
                    await store.loadOlderPage()
                    rig.update()
                    await rig.quiet()
                }
                #expect(store.newerOnDisk == 200)
            }
            return rig
        }

        /// To the list's true top as a fling ends there: the rows coming on screen are measured on the
        /// way and the bounce holds the top (a single set from deep left rows measured after it).
        func toTop() {
            for _ in 0..<8 {
                table.contentOffset.y = -table.adjustedContentInset.top
                window.layoutIfNeeded()
                if table.contentOffset.y + table.adjustedContentInset.top <= 0.5 { break }
            }
        }

        func update() {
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

        /// The return to the newest runs to the end: the newest event is the list's first row, at the
        /// top, and the list is at the Feed's top.
        func newest(top: String = "e2999", sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let deadline = Date().addingTimeInterval(30)
            while store.newerOnDisk > 0 || store.isLoadingNewer, Date() < deadline {
                update()
                await quiet()
            }
            update()
            await quiet()
            #expect(store.newerOnDisk == 0, "the newest stayed on disk: \(store.newerOnDisk); y=\(Int(table.contentOffset.y + table.adjustedContentInset.top)) loading=\(store.isLoadingOlder)/\(store.isLoadingNewer) pending=\(list.hasPendingWork); edges: \(list.edgeLog.suffix(12)); trace: \(table.accessibilityValue ?? "")", sourceLocation: sourceLocation)
            #expect(store.items.first?.id == "e2999", sourceLocation: sourceLocation)
            #expect(store.items.count <= FeedStore.memoryCap, sourceLocation: sourceLocation)
            #expect(FeedReadBackPillTests.topRow(table) == top,
                    "the list shows \(FeedReadBackPillTests.topRow(table) ?? "none") at the top, not the newest", sourceLocation: sourceLocation)
            #expect(control.atTop, "the list is not at the Feed's top after the return", sourceLocation: sourceLocation)
        }

        func close() {
            window.isHidden = true
            store.useSpill(nil)
        }
    }

    private func slideAtTheEnd(_ item: @escaping (Int) -> FeedItem) async throws {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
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
        // The list came up at its top, so the window went back to the newest `memoryLimit` events
        // (`restoreWindow`). The reader goes to the list's end, again each round as a reader reads on
        //: the rows near
        // it ask for the next page, which grows the window to the cap, then slides it.
        let disk = store.olderOnDisk
        func toEnd() async {
            let rows = table.numberOfRows(inSection: 1)
            guard rows > 0 else { return }
            table.scrollToRow(at: IndexPath(row: rows - 1, section: 1), at: .bottom, animated: false)
            await quiet()
        }
        func round() async {
            update()
            await quiet()
            list.scrollViewDidEndDecelerating(table)
            await quiet()
        }
        var states: [String] = []
        var moved: [String] = []
        var dropped: [String] = []
        // The reader reads on for two rounds after the first slide: a second slide keeps their rows too.
        var afterSlide = 0
        for _ in 0..<14 where afterSlide < 3 {
            await toEnd()
            guard let top = FeedReadBackPillTests.topRow(table) else {
                states.append("no top")
                continue
            }
            // Only a round that read counts toward the rounds after the slide.
            if store.newerOnDisk > 0 { afterSlide += 1 }
            await round()
            states.append("\(store.olderOnDisk)/\(store.newerOnDisk)/\(store.items.first?.id ?? "-")")
            if store.item(id: top) == nil { dropped.append(top) }
            if let now = FeedReadBackPillTests.topRow(table), now != top { moved.append("\(top)->\(now)") }
        }
        #expect(store.olderOnDisk < disk, "the list never read the next page")
        #expect(store.newerOnDisk > 0, "nothing slid: the reader reached the end without a slide; \(states); edges: \(list.edgeLog.suffix(12))")
        #expect(store.items.count <= FeedStore.memoryCap)
        // The slide drops only events above the reader's bound: the rows the reader is on stay,
        // and their row never moves.
        #expect(dropped.isEmpty, "a slide dropped the reader's row: \(dropped)")
        #expect(moved.isEmpty, "the reader's row moved: \(moved)")
        // The reader is still: the window settles (no page back and forth between the edges).
        let before = FeedReadBackPillTests.topRow(table)
        var still: [String] = []
        for _ in 0..<3 {
            await round()
            still.append("\(store.olderOnDisk)/\(store.newerOnDisk)/\(store.items.first?.id ?? "-")")
        }
        #expect(still.suffix(2).first == still.last, "the window kept moving: \(still); edges: \(list.edgeLog.suffix(12))")
        #expect(FeedReadBackPillTests.topRow(table) == before, "the reader's row moved at rest: \(FeedReadBackPillTests.topRow(table) ?? "none"), not \(before ?? "none")")
    }
}
#endif
