#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit

/// FEED-15's cost. Rows arriving above the reader are laid out (off the main thread) before they show,
/// so the table never holds them at a 140 pt guess, and the table's layout pass keeps the reader's row.
/// That costs the rows that arrived, never the rows above: 1, 20 and 200 arrivals above a reader 150
/// rows down, with both off (the list before FEED-15's fix) and on. Prints one `FEED-APPLY-COST` line
/// per count: the main thread's time in the list's apply (`applySeconds`: applyPending, commit, the
/// background layouts' hop back) and in the table's layout passes until the list has applied
/// everything, the wall time until then, and the rows laid out.
@MainActor @Suite(.serialized) struct FeedApplyCostTests {
    struct Cost: CustomStringConvertible {
        var applyMs = 0.0, layoutMs = 0.0, settleMs = 0.0, laidOut = 0
        var description: String {
            String(format: "main=%.2fms (apply %.2f, layout %.2f) settle=%.0fms laidOut=%d", applyMs + layoutMs, applyMs, layoutMs, settleMs, laidOut)
        }
    }

    /// Layout passes until the list has applied everything and shows `rows` events (as
    /// FeedVisibleRowsTests.settle), returning the main thread's time inside them.
    static func settle(_ window: UIWindow, _ list: FeedListController, rows: Int) async -> CFTimeInterval {
        let deadline = Date().addingTimeInterval(120)
        var quiet = 0, inLayout: CFTimeInterval = 0
        while Date() < deadline, quiet < 4 {
            let t0 = CACurrentMediaTime()
            window.layoutIfNeeded()
            inLayout += CACurrentMediaTime() - t0
            try? await Task.sleep(for: .milliseconds(16))
            let table = list.collectionView
            let shown = (table?.numberOfSections ?? 0) > 1 ? table?.numberOfRows(inSection: 1) ?? 0 : 0
            quiet = !list.hasPendingWork && shown == rows ? quiet + 1 : 0
        }
        return inLayout
    }

    static func measure(arrivals: Int, fixed: Bool) async throws -> Cost {
        var items = (0 ..< 300).map { FeedReaderStaysTests.item($0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        list.laysOutRowsAboveScreen = fixed
        list.keepsReaderInLayout = fixed
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let update = { list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0)) }
        update()
        _ = await settle(window, list, rows: items.count)
        list.scrollTo(id: "e150", animated: false)
        _ = await settle(window, list, rows: items.count)
        await FeedReaderStaysTests.Rig.endUpdates(window)
        try #require(list.collectionView.flatMap { FeedReaderStaysTests.reader($0)?.id } == "e150", "the reader is not at e150")
        let apply0 = list.applySeconds, laid0 = list.rowsLaidOut
        let t0 = CACurrentMediaTime()
        items.insert(contentsOf: (0 ..< arrivals).map { FeedReaderStaysTests.item(1_000 + $0, extra: $0 % 3, id: "new-\($0)") }, at: 0)
        update()
        let layout = await settle(window, list, rows: items.count)
        return Cost(applyMs: (list.applySeconds - apply0) * 1000, layoutMs: layout * 1000,
                    settleMs: (CACurrentMediaTime() - t0) * 1000, laidOut: list.rowsLaidOut - laid0)
    }

    /// The median of `runs` measures, by main-thread time (one simulator run is noisy).
    static func median(arrivals: Int, fixed: Bool, runs: Int = 5) async throws -> Cost {
        var costs: [Cost] = []
        for _ in 0 ..< runs { costs.append(try await measure(arrivals: arrivals, fixed: fixed)) }
        return costs.sorted { $0.applyMs + $0.layoutMs < $1.applyMs + $1.layoutMs }[runs / 2]
    }

    @Test func arrivalsAboveTheReaderCostTheRowsThatArrived() async throws {
        for arrivals in [1, 20, 200] {
            let before = try await Self.median(arrivals: arrivals, fixed: false)
            let after = try await Self.median(arrivals: arrivals, fixed: true)
            print("FEED-APPLY-COST arrivals=\(arrivals) (median of 5) before{\(before)} after{\(after)}")
            // The rows that arrived, plus the rows on screen and near it: never the 150 rows above.
            #expect(after.laidOut <= arrivals + FeedVisibleRowsTests.layoutBudget, "\(arrivals) arrivals laid out \(after.laidOut) rows")
        }
    }
}
#endif
