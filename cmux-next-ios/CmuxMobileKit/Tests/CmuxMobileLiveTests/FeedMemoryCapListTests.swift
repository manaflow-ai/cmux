#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit

/// MEM-CAP in the list (FEED-15): however deep the reader goes, the Feed behaves as the shipped one
/// does (every event in memory), while it holds at most `FeedStore.memoryCap` rows. Pages read from
/// disk at either edge of the window land with the reader's row where it was; the pill and the
/// status bar scroll, animated, to the Feed's newest; resting at the window's top moves nothing.
@MainActor @Suite(.serialized) struct FeedMemoryCapListTests {
    /// A reader walking 3,000 events down a few screens at a time, then back up: at each stop, while
    /// the pages the list asks for land (above it and below it), the row at the top of the screen does
    /// not move, and the Feed never holds more than the cap. Nothing returns to the newest on its own.
    @Test func aReaderGoingDeepAndBackNeverMovesAndStaysCapped() async throws {
        let rig = try await Rig.make(events: 3000)
        defer { rig.close() }
        let down = await rig.walk(by: 3000, until: { rig.store.newerOnDisk >= 300 })
        #expect(rig.store.newerOnDisk >= 300, "the walk never slid the window: \(rig.store.newerOnDisk) newer on disk")
        #expect(down.drift <= 0.5, "a page moved the reader's row \(down.drift) pt on the way down: \(down.worst)")
        #expect(down.maxHeld <= FeedStore.memoryCap, "the Feed held \(down.maxHeld) rows")
        let up = await rig.walk(by: -3000, until: { rig.store.newerOnDisk == 0 && rig.atOffsetTop })
        #expect(up.drift <= 0.5, "a page moved the reader's row \(up.drift) pt on the way up: \(up.worst)")
        #expect(up.maxHeld <= FeedStore.memoryCap, "the Feed held \(up.maxHeld) rows")
        #expect(up.returns == 0, "the Feed returned to its newest \(up.returns) times on its own (no jump)")
        #expect(rig.store.newerOnDisk == 0)
        #expect(FeedReadBackPillTests.topRow(rig.table) == "e2999")
    }

    /// At rest on the window's first row while newer events wait on disk: the reader stays where they
    /// are (the newer pages land above them, unseen), with no return to the newest.
    @Test func restingAtTheWindowsTopDoesNotMoveTheReader() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        let table = rig.table
        // To the window's first row, as a slow drag up there would.
        table.contentOffset.y = -table.adjustedContentInset.top
        rig.window.layoutIfNeeded()
        let before = try #require(rig.reader())
        await rig.quiet()
        let after = rig.place(of: before.id)
        #expect(after.map { abs($0 - before.y) <= 0.5 } == true,
                "the reader's row \(before.id) moved from \(before.y) to \(after.map { "\($0)" } ?? "gone")")
        #expect(!rig.store.showsHead, "resting at the window's top brought the newest in")
        #expect(!rig.control.atTop, "the window's first row counted as the Feed's top")
    }

    /// The pill's jump from deep scrolls, animated as at any depth, to the Feed's newest: the newest go
    /// in above the window in the turn of the tap with the reader's row kept, the jump never lands in
    /// one frame, and no frame at the top shows a row older than the newest.
    @Test func thePillScrollsAnimatedToTheNewest() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        try await rig.jump { rig.control.scrollToTop() }
    }

    /// The status bar from deep: the newest go in above the window, then the same animated scroll to
    /// the top as UIKit's, which the list starts itself once the insert's table update has ended (an
    /// update ending stops a scroll begun with it), to the Feed's newest.
    @Test func theStatusBarScrollsWithUIKitToTheNewest() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        let table = rig.table
        try await rig.jump {
            #expect(!rig.list.scrollViewShouldScrollToTop(table), "UIKit's scroll would start with the insert's update and stop")
        }
    }

    /// At the Feed's top the status bar is UIKit's own scroll, as shipped: the list lets it run.
    @Test func theStatusBarAtTheTopIsUIKits() async throws {
        let rig = try await Rig.make(events: 3000)
        defer { rig.close() }
        rig.table.contentOffset.y += 2000
        rig.window.layoutIfNeeded()
        await rig.quiet()
        #expect(rig.store.newerOnDisk == 0)
        #expect(rig.list.scrollViewShouldScrollToTop(rig.table))
        #expect(!rig.store.showsHead)
    }

    /// Live events while the reader is deep: the reader's row stays, the pill counts each (as the
    /// shipped Feed counts rows landing above the reader), and the jump lands on the newest of them.
    @Test func arrivalsWhileDeepCountInThePillAndLandAtTheTop() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        let before = try #require(rig.reader())
        for index in 3000..<3005 { rig.store.insert(FeedReadBackPillTests.item(index), atTop: true) }
        rig.update()
        await rig.quiet()
        #expect(rig.place(of: before.id).map { abs($0 - before.y) <= 0.5 } == true, "an arrival moved the reader's row")
        #expect(rig.control.newAbove + rig.store.unseenNewIDs.count == 5, "the pill counts \(rig.control.newAbove + rig.store.unseenNewIDs.count), not 5")
        try await rig.jump(newest: "e3004") { rig.control.scrollToTop() }
        #expect(rig.control.newAbove + rig.store.unseenNewIDs.count == 0, "the pill's count stayed after the jump")
    }

    /// DIAG: the window after a jump from deep, frame by frame.
    @Test func diagWindowAfterTheJump() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        for index in 3000..<3005 { rig.store.insert(FeedReadBackPillTests.item(index), atTop: true) }
        rig.update()
        await rig.quiet()
        var trace: [String] = ["deep items=\(rig.store.items.count) old=\(rig.store.olderOnDisk) new=\(rig.store.newerOnDisk)"]
        rig.control.scrollToTop()
        trace.append("tap items=\(rig.store.items.count)")
        var last = -1
        for frame in 0..<300 {
            try? await Task.sleep(for: .milliseconds(16))
            rig.window.layoutIfNeeded()
            rig.update()
            let n = rig.store.items.count
            if n != last {
                trace.append("f\(frame) items=\(n) old=\(rig.store.olderOnDisk) new=\(rig.store.newerOnDisk) head=\(rig.store.showsHead) lo=\(rig.store.isLoadingOlder) ln=\(rig.store.isLoadingNewer) y=\(Int(rig.table.contentOffset.y + rig.table.adjustedContentInset.top)) rows=\(rig.table.numberOfSections > 1 ? rig.table.numberOfRows(inSection: 1) : -1)")
                last = n
            }
        }
        await rig.quiet()
        trace.append("end items=\(rig.store.items.count) edges: \(rig.list.edgeLog.suffix(20))")
        #expect(rig.store.items.count == FeedStore.memoryLimit, "\(trace.joined(separator: " | "))")
        rig.store.filter = .finished
        rig.update()
        await rig.quiet()
        #expect(rig.store.visibleItems.count == FeedStore.memoryLimit, "filtered \(rig.store.visibleItems.count) last \(rig.store.visibleItems.last?.id ?? "-")")
    }

    /// DIAG: the probe's rounds: status bar, pill, window top then pill, each from deep; then .finished.
    @Test func diagRoundsLikeTheProbe() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        var trace: [String] = []
        var live = 3000
        func arrive(_ n: Int) {
            for _ in 0..<n { rig.store.insert(FeedReadBackPillTests.item(live), atTop: true); live += 1 }
            rig.update()
        }
        func settle(_ name: String) async {
            var last = -1
            for frame in 0..<240 {
                try? await Task.sleep(for: .milliseconds(16))
                rig.window.layoutIfNeeded()
                if frame % 30 == 0 { arrive(1) }
                rig.update()
                let n = rig.store.items.count
                if n != last {
                    trace.append("\(name) f\(frame) items=\(n) old=\(rig.store.olderOnDisk) new=\(rig.store.newerOnDisk) head=\(rig.store.showsHead) y=\(Int(rig.table.contentOffset.y + rig.table.adjustedContentInset.top))")
                    last = n
                }
            }
            await rig.quiet()
            trace.append("\(name) end items=\(rig.store.items.count) old=\(rig.store.olderOnDisk) edges: \(rig.list.edgeLog.suffix(8))")
        }
        arrive(3)
        await rig.quiet()
        _ = rig.list.scrollViewShouldScrollToTop(rig.table)
        await settle("status")
        _ = await rig.walk(by: 3000, until: { rig.store.newerOnDisk >= 300 })
        arrive(3)
        await rig.quiet()
        rig.control.scrollToTop()
        await settle("pill")
        _ = await rig.walk(by: 3000, until: { rig.store.newerOnDisk >= 300 })
        rig.table.contentOffset.y = -rig.table.adjustedContentInset.top
        rig.window.layoutIfNeeded()
        await settle("windowtop")
        arrive(3)
        await rig.quiet()
        rig.control.scrollToTop()
        await settle("pill2")
        #expect(rig.store.items.count == FeedStore.memoryLimit, "\(trace.joined(separator: " | "))")
        rig.store.filter = .finished
        rig.update()
        await rig.quiet()
        #expect(rig.store.visibleItems.count == FeedStore.memoryLimit, "filtered \(rig.store.visibleItems.count)")
    }

    /// A list over a store of `events`, and what a reader sees of it.
    @MainActor struct Rig {
        let store: FeedStore
        let control: FeedListControl
        let list: FeedListController
        let window: UIWindow
        let table: UITableView

        static func make(events: Int) async throws -> Rig {
            let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
            store.useSpill(FeedSpillTests.spill())
            for start in stride(from: 0, to: events, by: 500) {
                store.mergeHistory((start..<min(events, start + 500)).map { FeedReadBackPillTests.item($0) })
            }
            let control = FeedListControl()
            let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: control)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            let table = try #require(list.collectionView)
            let rig = Rig(store: store, control: control, list: list, window: window, table: table)
            rig.update()
            await rig.quiet()
            return rig
        }

        /// A reader past the cap: the window slid, the newest wait on disk.
        static func deep() async throws -> Rig {
            let rig = try await make(events: 3000)
            _ = await rig.walk(by: 3000, until: { rig.store.newerOnDisk >= 300 })
            #expect(rig.store.newerOnDisk >= 300)
            return rig
        }

        var atOffsetTop: Bool { table.contentOffset.y + table.adjustedContentInset.top <= 0.5 }

        /// The first event row on screen and its top on screen.
        func reader() -> (id: String, y: CGFloat)? {
            guard let id = FeedReadBackPillTests.topRow(table) else { return nil }
            return place(of: id).map { (id, $0) }
        }

        /// Where row `id` starts on screen, if the list has it.
        func place(of id: String) -> CGFloat? {
            guard table.numberOfSections > 1 else { return nil }
            let rows = table.numberOfRows(inSection: 1)
            let source = table.dataSource as? UITableViewDiffableDataSource<FeedListController.Section, String>
            guard let path = source?.indexPath(for: id), path.row < rows else { return nil }
            return table.rectForRow(at: path).minY - table.contentOffset.y
        }

        struct Walk {
            var drift: CGFloat = 0
            var worst = ""
            var maxHeld = 0
            var returns = 0
        }

        /// Scrolls `step` points at a time until `done` (at most 120 stops); at each stop the pages land
        /// while the reader rests, and the reader's row is measured before and after.
        func walk(by step: CGFloat, until done: () -> Bool) async -> Walk {
            var walk = Walk()
            for _ in 0..<120 where !done() {
                let top = -table.adjustedContentInset.top
                let end = max(top, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
                table.contentOffset.y = min(max(table.contentOffset.y + step, top), end)
                window.layoutIfNeeded()
                let showedHead = store.showsHead
                guard let before = reader() else { continue }
                await quiet()
                walk.maxHeld = max(walk.maxHeld, store.rowsHeld())
                if !showedHead, store.showsHead { walk.returns += 1 }
                let after = place(of: before.id) ?? .infinity
                let moved = abs(after - before.y)
                if moved > walk.drift {
                    walk.drift = moved
                    walk.worst = "\(before.id) \(before.y)->\(after) new=\(store.newerOnDisk) old=\(store.olderOnDisk) edges: \(list.edgeLog.suffix(6))"
                }
            }
            return walk
        }

        /// A jump from deep (`start`), measured frame by frame until it rests at the newest: the head
        /// goes in with the reader's row kept, the list scrolls over several frames, and every frame at
        /// the top shows `newest` first. `landed` runs once the list is at its top (UIKit's callback).
        func jump(newest: String = "e2999", sourceLocation: SourceLocation = #_sourceLocation,
                  _ start: () -> Void, landed: () -> Void = {}) async throws {
            let before = try #require(reader(), sourceLocation: sourceLocation)
            let startY = table.contentOffset.y
            start()
            // In the turn of the tap: the newest are in above, and nothing on screen moved.
            #expect(store.showsHead, "the jump did not bring the newest in", sourceLocation: sourceLocation)
            let kept = place(of: before.id)
            #expect(kept.map { abs($0 - before.y) <= 0.5 } == true,
                    "the head's insert moved the reader's row \(before.id) from \(before.y) to \(kept.map { "\($0)" } ?? "gone")",
                    sourceLocation: sourceLocation)
            var frames = 0, framesAtTop = 0, calledLanded = false
            var older: [String] = []
            var firstMove: CGFloat?
            let deadline = Date().addingTimeInterval(20)
            var calm = 0
            while calm < 20, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                window.layoutIfNeeded()
                frames += 1
                if firstMove == nil, abs(table.contentOffset.y - startY) > 0.5 { firstMove = table.contentOffset.y }
                if atOffsetTop {
                    framesAtTop += 1
                    if !calledLanded {
                        calledLanded = true
                        landed()
                    }
                    let top = FeedReadBackPillTests.topRow(table)
                    if top != newest { older.append(top ?? "none") }
                }
                update()
                let rests = atOffsetTop && store.newerOnDisk == 0 && !store.isLoadingNewer && !list.hasPendingWork && !control.jumpingToTop
                calm = rests ? calm + 1 : 0
            }
            #expect(calm >= 20, "the jump never came to rest at the newest: y=\(Int(table.contentOffset.y + table.adjustedContentInset.top)) newer=\(store.newerOnDisk); trace: \(table.accessibilityValue ?? "")", sourceLocation: sourceLocation)
            // Animated: the first frame that moved the list did not put it at the top.
            let top = -table.adjustedContentInset.top
            #expect(firstMove.map { abs($0 - top) > 0.5 } == true, "the jump landed in one frame (no scroll)", sourceLocation: sourceLocation)
            #expect(older.isEmpty, "frames at the top showed \(Set(older).sorted().prefix(5)) first, not the newest (\(older.count) of \(framesAtTop) frames)", sourceLocation: sourceLocation)
            #expect(FeedReadBackPillTests.topRow(table) == newest, sourceLocation: sourceLocation)
            #expect(control.atTop, sourceLocation: sourceLocation)
            #expect(!store.showsHead, "the return to the newest never finished", sourceLocation: sourceLocation)
            #expect(store.rowsHeld() <= FeedStore.memoryCap, sourceLocation: sourceLocation)
        }

        func update() {
            list.update(items: store.visibleItems, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }

        /// Until nothing is on its way for six frames: no page load, no apply, no held change.
        func quiet() async {
            let deadline = Date().addingTimeInterval(30)
            var calm = 0
            while calm < 6, Date() < deadline {
                update()
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                calm = list.hasPendingWork || store.isLoadingOlder || store.isLoadingNewer ? 0 : calm + 1
            }
        }

        func close() {
            window.isHidden = true
            store.useSpill(nil)
        }
    }
}
#endif
