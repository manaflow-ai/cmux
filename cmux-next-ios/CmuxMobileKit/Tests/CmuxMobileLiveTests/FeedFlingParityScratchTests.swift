#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit

/// Scratch (not for landing): the MEM-CAP fast fling, run the same way on shipped (4bdd809e) and on the
/// head, so the two counts compare. Each test fails on purpose to print its numbers.
@MainActor @Suite(.serialized) struct FeedFlingParityScratchTests {
    @MainActor struct Rig {
        let store: FeedStore
        let list: FeedListController
        let window: UIWindow
        let table: UITableView
        func update() {
            list.update(items: store.visibleItems, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }
        static func make(events: Int) async throws -> Rig {
            let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
            store.useSpill(FeedSpillTests.spill())
            for start in stride(from: 0, to: events, by: 500) {
                store.mergeHistory((start..<min(events, start + 500)).map { FeedReadBackPillTests.item($0) })
            }
            let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: FeedListControl())
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            let table = try #require(list.collectionView)
            let rig = Rig(store: store, list: list, window: window, table: table)
            rig.update()
            let deadline = Date().addingTimeInterval(30)
            var calm = 0
            while calm < 6, Date() < deadline {
                rig.update()
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                calm = list.hasPendingWork || store.isLoadingOlder ? 0 : calm + 1
            }
            return rig
        }
        var end: CGFloat {
            max(-table.adjustedContentInset.top, table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom)
        }
    }

    /// The MEM-CAP test's own loop: 300 pt every 16 ms, never resting.
    @Test(arguments: [300.0, 200.0, 100.0]) func continuousFling(step: Double) async throws {
        let rig = try await Rig.make(events: 3000)
        defer { rig.window.isHidden = true; rig.store.useSpill(nil) }
        let table = rig.table
        let start = rig.store.olderOnDisk
        var stalled = 0, worstRun = 0, run = 0, maxHeld = 0, frames = 0, runs = 0
        var drift: CGFloat = 0
        var stalls: [String] = []
        let t0 = Date()
        while frames < 3000, rig.store.olderOnDisk > 0 || rig.store.isLoadingOlder {
            frames += 1
            let end = rig.end
            if table.contentOffset.y >= end - 1, rig.store.olderOnDisk > 0 {
                if run == 0 {
                    runs += 1
                    if stalls.count < 6 { stalls.append("f\(frames) rows=\(table.numberOfRows(inSection: 1)) old=\(rig.store.olderOnDisk) \(rig.list.edgeLog.suffix(4))") }
                }
                stalled += 1
                run += 1
                worstRun = max(worstRun, run)
            } else {
                run = 0
            }
            table.contentOffset.y = min(end, table.contentOffset.y + step)
            rig.window.layoutIfNeeded()
            let top = FeedReadBackPillTests.topRow(table)
            let topY = top.flatMap { id in (table.dataSource as? UITableViewDiffableDataSource<FeedListController.Section, String>)?.indexPath(for: id) }
                .map { table.rectForRow(at: $0).minY - table.contentOffset.y }
            try? await Task.sleep(for: .milliseconds(16))
            rig.window.layoutIfNeeded()
            if let top, let topY, let path = (table.dataSource as? UITableViewDiffableDataSource<FeedListController.Section, String>)?.indexPath(for: top) {
                drift = max(drift, abs(table.rectForRow(at: path).minY - table.contentOffset.y - topY))
            }
            rig.update()
            maxHeld = max(maxHeld, rig.store.visibleItems.count)
        }
        let line = "FLING-PARITY drift=\(drift) continuous step=\(Int(step)) startOnDisk=\(start) frames=\(frames) stalledFrames=\(stalled) stalls=\(runs) longest=\(worstRun) olderOnDisk=\(rig.store.olderOnDisk) maxHeld=\(maxHeld) seconds=\(String(format: "%.1f", Date().timeIntervalSince(t0))) stalls=\(stalls)"
        print(line)
        #expect(Bool(false), "\(line)")
    }

    /// Flings the way UIKit decelerates one (0.998 per ms, from `speed` pt/s), each to rest (six quiet
    /// frames), then the next, until nothing is left on disk.
    @Test(arguments: [18000.0, 9000.0]) func flingsToRest(speed: Double) async throws {
        let rig = try await Rig.make(events: 3000)
        defer { rig.window.isHidden = true; rig.store.useSpill(nil) }
        let table = rig.table
        var stalled = 0, runs = 0, run = 0, frames = 0, flings = 0, maxHeld = 0
        while frames < 6000, flings < 200, rig.store.olderOnDisk > 0 || rig.store.isLoadingOlder {
            flings += 1
            var v = speed
            while v > 20, frames < 6000 {
                frames += 1
                let end = rig.end
                if table.contentOffset.y >= end - 1, rig.store.olderOnDisk > 0 {
                    if run == 0 { runs += 1 }
                    stalled += 1
                    run += 1
                    // UIKit stops a deceleration at the end (a bounce): the fling is over.
                    break
                } else {
                    run = 0
                }
                table.contentOffset.y = min(end, table.contentOffset.y + v * 0.016)
                v *= pow(0.998, 16)
                rig.window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                rig.update()
                maxHeld = max(maxHeld, rig.store.visibleItems.count)
            }
            run = 0
            for _ in 0..<6 {
                frames += 1
                rig.window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                rig.update()
                maxHeld = max(maxHeld, rig.store.visibleItems.count)
            }
        }
        let line = "FLING-PARITY toRest speed=\(Int(speed)) flings=\(flings) frames=\(frames) flingsCutAtTheEnd=\(runs) olderOnDisk=\(rig.store.olderOnDisk) maxHeld=\(maxHeld)"
        print(line)
        #expect(Bool(false), "\(line)")
    }
}
#endif
