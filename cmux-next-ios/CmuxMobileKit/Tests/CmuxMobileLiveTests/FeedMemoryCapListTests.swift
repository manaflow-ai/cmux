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

    /// The status bar from deep is UIKit's own scroll (its curve, as shipped): the newest go in above the
    /// window with the reader's row kept, and nothing of the list's sets the offset while UIKit moves it
    /// (fleet 776f834e: a place kept for an arrival stopped the scroll mid-list), a live event landing
    /// meanwhile included; at the top it lands on the newest. UIKit's scroll is played here a frame at a
    /// time (its tap path is not public): the offset it sets each frame must be the one the list keeps.
    @Test func theStatusBarScrollsWithUIKitToTheNewest() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        let table = rig.table
        let before = try #require(rig.reader())
        #expect(rig.list.scrollViewShouldScrollToTop(table), "the list refused UIKit's scroll to the top")
        #expect(rig.store.showsHead, "the status bar did not bring the newest in")
        #expect(rig.place(of: before.id).map { abs($0 - before.y) <= 0.5 } == true, "the head's insert moved the reader's row")
        // The insert's table update ends (a turn or two later): the reader's row is still where it was.
        for _ in 0..<2 {
            try? await Task.sleep(for: .milliseconds(16)) // test: a window in which the reader's row must not move; load only shortens it
            rig.window.layoutIfNeeded()
        }
        #expect(rig.place(of: before.id).map { abs($0 - before.y) <= 0.5 } == true,
                "the end of the head's insert moved the reader's row to \(rig.place(of: before.id).map { "\($0)" } ?? "gone")")
        let top = -table.adjustedContentInset.top
        let start = table.contentOffset.y
        var frame = 0, moved: [String] = []
        while true {
            frame += 1
            // UIKit's scroll to the top approaches it as a deceleration does (fleet 4fee59ad's frames).
            let left = (start - top) * exp(-Double(frame) / 60 / 0.1)
            let y = left < 0.5 ? top : top + left
            table.contentOffset.y = y
            rig.window.layoutIfNeeded()
            if frame == 3 {
                rig.store.insert(FeedReadBackPillTests.item(3000), atTop: true)
            }
            rig.update()
            rig.window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: one display frame of UIKit's scroll, played by the test
            if abs(table.contentOffset.y - y) > 0.5 { moved.append("\(frame): \(Int(y))->\(Int(table.contentOffset.y))") }
            // UIKit's own offset again (as its next frame sets it), so one move does not end the scroll.
            table.contentOffset.y = y
            if y == top { break }
        }
        #expect(moved.isEmpty, "the list moved the offset under UIKit's scroll: \(moved.prefix(5))")
        rig.list.scrollViewDidScrollToTop(table)
        rig.list.scrollViewDidEndScrollingAnimation(table)
        var deadline = AwakeDeadline(.seconds(60))
        while !(rig.atOffsetTop && rig.store.newerOnDisk == 0 && !rig.store.isLoadingNewer && !rig.list.hasPendingWork), deadline.hasTimeLeft() {
            rig.update()
            try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
            rig.window.layoutIfNeeded()
        }
        await rig.quiet()
        #expect(rig.atOffsetTop, "the list left the top: y=\(Int(table.contentOffset.y - top)); trace: \(table.accessibilityValue ?? "")")
        #expect(FeedReadBackPillTests.topRow(table) == "e3000", "the top shows \(FeedReadBackPillTests.topRow(table) ?? "none"), not the newest")
        #expect(rig.control.atTop)
        #expect(!rig.store.showsHead, "the return to the newest never finished")
        #expect(rig.control.newAbove + rig.store.unseenNewIDs.count == 0, "the pill's count stayed at the top")
        #expect(rig.store.rowsHeld() <= FeedStore.memoryCap)
    }

    /// The net under the status bar's scroll from deep: if UIKit's scroll stops short of the top (the
    /// list moves no more after the tap), the list scrolls the rest of the way to the newest itself.
    @Test func aStatusBarScrollThatStopsShortStillReachesTheNewest() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        let table = rig.table
        try await rig.jump(startedBy: "status bar scroll stopped") {
            #expect(rig.list.scrollViewShouldScrollToTop(table), "the list refused UIKit's scroll to the top")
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

    /// A filter chosen at the top after a jump from deep shows exactly what the shipped Feed showed there:
    /// the return leaves the shipped window (`memoryLimit` newest events, no page read for rows the list
    /// still showed from before), and the filter read to its end through the list reaches the same last
    /// event with the same count. Shipped read a page (the spill's partial page first, then whole pages)
    /// while it held fewer than `filteredReachLimit` events.
    @Test func aFilterAfterAJumpFromDeepReadsToTheShippedEnd() async throws {
        let rig = try await Rig.deep()
        defer { rig.close() }
        for index in 3000..<3005 { rig.store.insert(FeedReadBackPillTests.item(index), atTop: true) }
        rig.update()
        await rig.quiet()
        try await rig.jump(newest: "e3004") { rig.control.scrollToTop() }
        // A few more frames at the top: nothing reads a page for rows the return took away.
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(16)) // test: a window for a page read that must not come; load only shortens it
            rig.window.layoutIfNeeded()
            rig.update()
        }
        await rig.quiet()
        #expect(rig.store.items.count == FeedStore.memoryLimit, "the window at the top after the return holds \(rig.store.items.count) events, shipped \(FeedStore.memoryLimit)")
        #expect(rig.store.newerOnDisk == 0)
        // Shipped from here: the spill's partial page, then whole pages, while under the reach limit.
        let total = 3005, onDisk = rig.store.olderOnDisk
        var shippedCount = rig.store.items.count + onDisk % 100
        while shippedCount < FeedStore.filteredReachLimit { shippedCount += 100 }
        shippedCount = min(shippedCount, total)
        let shippedLast = "e\(total - shippedCount)"

        rig.store.filter = .finished
        rig.update()
        await rig.quiet()
        var seen = Set(rig.store.visibleItems.map(\.id)), last = "", same = 0, steps = 0
        while same < 3, steps < 300 {
            steps += 1
            let top = -rig.table.adjustedContentInset.top
            rig.table.contentOffset.y = max(top, rig.table.contentSize.height - rig.table.bounds.height + rig.table.adjustedContentInset.bottom)
            rig.window.layoutIfNeeded()
            await rig.quiet()
            seen.formUnion(rig.store.visibleItems.map(\.id))
            let now = rig.store.visibleItems.last?.id ?? ""
            same = now == last ? same + 1 : 0
            last = now
        }
        #expect(last == shippedLast, "the filter ended at \(last), shipped at \(shippedLast)")
        #expect(seen.count == shippedCount, "the filter showed \(seen.count) events, shipped \(shippedCount)")
        #expect(rig.store.rowsHeld() <= FeedStore.memoryCap)
    }

    /// A fast fling through the cap with no rest (about 18,000 pt/s, a frame at a time): the pages are
    /// read ahead and land in motion, with no row on screen moving in a frame one lands, so the list meets its end with older
    /// events on disk no more than the shipped Feed did (it held every event in memory) and the Feed
    /// never holds more than the cap. Shipped (4bdd809e) in this loop, on the same simulator host as the
    /// MEM-CAP head (fleet 175597ff and 5517e07c, a fleet host): 18 frames at the end, the longest run 5.
    @Test func aFastFlingPastTheCapMeetsTheEdgeNoMoreThanShipped() async throws {
        let rig = try await Rig.make(events: 3000)
        defer { rig.close() }
        let table = rig.table
        var stalled = 0, worstRun = 0, run = 0, maxHeld = 0, frames = 0
        var drift: CGFloat = 0, worst = ""
        // What the list did before each time it met its end (the failure says why a page was not in).
        var stalls: [String] = []
        while frames < 3000, rig.store.olderOnDisk > 0 || rig.store.isLoadingOlder {
            frames += 1
            let end = max(-table.adjustedContentInset.top, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
            if table.contentOffset.y >= end - 1, rig.store.olderOnDisk > 0 {
                stalled += 1
                run += 1
                worstRun = max(worstRun, run)
                if run == 1 {
                    stalls.append("frame \(frames) rows=\(table.numberOfRows(inSection: 1)) old=\(rig.store.olderOnDisk) loading=\(rig.store.isLoadingOlder) held: \(rig.list.lastHold) edges: \(rig.list.edgeLog.suffix(3))")
                }
            } else {
                run = 0
            }
            table.contentOffset.y = min(end, table.contentOffset.y + 300)
            rig.window.layoutIfNeeded()
            // Between this frame and the next only the list acts: a page landing in motion moves no row on screen.
            let reader = rig.reader()
            let landed = rig.list.pagesLandedInMotion
            // The page reads race these frames in real time, so a starved simulator can count more stalls than
            // shipped: the list's clock is media time, which a test cannot move yet (T38 left it).
            try? await Task.sleep(for: .milliseconds(16)) // test: a frame of the fling the test plays (iOS simulator only)
            rig.window.layoutIfNeeded()
            if let reader, rig.list.pagesLandedInMotion != landed {
                let moved = rig.place(of: reader.id).map { abs($0 - reader.y) } ?? .infinity
                if moved > drift {
                    drift = moved
                    worst = "\(reader.id) moved \(moved) at frame \(frames); edges: \(rig.list.edgeLog.suffix(4))"
                }
            }
            rig.update()
            maxHeld = max(maxHeld, rig.store.rowsHeld())
        }
        #expect(rig.store.olderOnDisk == 0, "the fling stopped with \(rig.store.olderOnDisk) older events on disk after \(frames) frames")
        #expect(stalled <= Self.shippedFlingStalls.frames && worstRun <= Self.shippedFlingStalls.longest,
                "the fling met the list's end \(stalled) frames (longest \(worstRun)) with older events on disk, shipped \(Self.shippedFlingStalls); stalls: \(stalls.prefix(4))")
        #expect(rig.list.pagesLandedInMotion > 0, "no page landed while the list moved; edges: \(rig.list.edgeLog.suffix(8))")
        #expect(drift <= 0.5, "a page landing in motion moved a row on screen: \(worst)")
        #expect(maxHeld <= FeedStore.memoryCap, "the Feed held \(maxHeld) rows")
    }

    /// The shipped Feed's count in ``aFastFlingPastTheCapMeetsTheEdgeNoMoreThanShipped()``'s loop (measured).
    static let shippedFlingStalls = (frames: 18, longest: 5)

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
        /// goes in with the reader's row kept, the list asks UIKit for an animated scroll (never a cut to
        /// the top), and every frame at the top shows `newest` first.
        ///
        /// The kit's unit host runs no scroll animation (fleet 5517e07c, JUMP-TICK: an animated
        /// `setContentOffset` on a bare table in a key window never moved and never ended), so UIKit's
        /// frames are played here, as for the status bar's scroll, and its end is reported as UIKit
        /// reports it (`scrollViewDidEndScrollingAnimation`).
        func jump(newest: String = "e2999", startedBy line: String? = nil, sourceLocation: SourceLocation = #_sourceLocation,
                  _ start: () -> Void) async throws {
            let before = try #require(reader(), sourceLocation: sourceLocation)
            let tapStart = CACurrentMediaTime()
            start()
            // The tap's turn (the head's insert): what the main thread spends before the jump can start.
            print(String(format: "MEMCAP-JUMP-TAP ms=%.1f rows=%ld", (CACurrentMediaTime() - tapStart) * 1000, table.numberOfRows(inSection: 1)))
            // In the turn of the tap: the newest are in above, and nothing on screen moved.
            #expect(store.showsHead, "the jump did not bring the newest in", sourceLocation: sourceLocation)
            let kept = place(of: before.id)
            #expect(kept.map { abs($0 - before.y) <= 0.5 } == true,
                    "the head's insert moved the reader's row \(before.id) from \(before.y) to \(kept.map { "\($0)" } ?? "gone")",
                    sourceLocation: sourceLocation)
            // The jump starts (the status bar's net starts it a few frames after a scroll that does not move).
            var waited = AwakeDeadline(.seconds(60))
            while !control.jumpingToTop, waited.hasTimeLeft() {
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the jump to start
                window.layoutIfNeeded()
            }
            #expect(control.jumpingToTop, "the jump never started", sourceLocation: sourceLocation)
            // Left to itself for a few frames, the list stays where it was: an animated scroll, not a cut.
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(16)) // test: a window in which the list must not cut to the top; load only shortens it
                window.layoutIfNeeded()
            }
            let trace = table.accessibilityValue ?? ""
            #expect(trace.contains("animated=true"), "the jump did not ask for an animated scroll; trace: \(trace)", sourceLocation: sourceLocation)
            if let line { #expect(trace.contains(line), "no \"\(line)\" in the trace: \(trace)", sourceLocation: sourceLocation) }
            #expect(!atOffsetTop, "the jump landed in one frame (no scroll)", sourceLocation: sourceLocation)
            // UIKit's frames, approaching the top as its animated scroll does.
            let top = -table.adjustedContentInset.top
            let startY = table.contentOffset.y
            var frame = 0, framesAtTop = 0
            var older: [String] = []
            func lookAtTop() {
                guard atOffsetTop else { return }
                framesAtTop += 1
                let first = FeedReadBackPillTests.topRow(table)
                if first != newest {
                    let visible = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.count
                    older.append(first ?? "none(rows=\(table.numberOfRows(inSection: 1)) visible=\(visible) room=\(Int(list.topSpacer)))")
                }
            }
            while control.jumpingToTop, frame < 600 {
                frame += 1
                let left = (startY - top) * exp(-Double(frame) / 60 / 0.1)
                let y = left < 0.5 ? top : top + left
                table.contentOffset.y = y
                window.layoutIfNeeded()
                update()
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame of UIKit's scroll, played by the test
                window.layoutIfNeeded()
                lookAtTop()
                if y == top {
                    list.scrollViewDidEndScrollingAnimation(table)
                    break
                }
            }
            // Then at rest until the return to the newest is in: the store's writes reach the list, the list applies
            // them in the frame's turn, then the frame is looked at.
            var deadline = AwakeDeadline(.seconds(60))
            var calm = 0
            while calm < 20, deadline.hasTimeLeft() {
                update()
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
                window.layoutIfNeeded()
                lookAtTop()
                let rests = atOffsetTop && store.newerOnDisk == 0 && !store.isLoadingNewer && !list.hasPendingWork && !control.jumpingToTop
                calm = rests ? calm + 1 : 0
            }
            #expect(calm >= 20, "the jump never came to rest at the newest: y=\(Int(table.contentOffset.y + table.adjustedContentInset.top)) newer=\(store.newerOnDisk); trace: \(table.accessibilityValue ?? "")", sourceLocation: sourceLocation)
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
            var deadline = AwakeDeadline(.seconds(60))
            var calm = 0
            while calm < 6, deadline.hasTimeLeft() {
                update()
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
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
