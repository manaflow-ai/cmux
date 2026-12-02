#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit

/// FEED-15's cost. Rows arriving above the reader are laid out off the main thread before the table
/// has them (so it never holds them at a 140 pt guess), and the table's layout pass keeps the reader's
/// row. That costs the rows that arrived, never the rows above: 1, 20 and 200 arrivals above a reader
/// 150 rows down, with both off (the list before FEED-15's fix) and on, then each alone, 20 runs each,
/// interleaved. Prints a `FEED-APPLY-COST` line per count (before, after) and a `FEED-APPLY-COST-SPLIT`
/// line (each layer alone) with the median and p90 of: the main thread's CPU time in the list's apply
/// path (the layout passes it forces included, shown as `inApply`) and in the table's other layout
/// passes until the list has applied everything (its own CPU time, so preemption and waits are not
/// counted; the `feed-list` signposts `FeedApply` and `FeedLayout` show the same spans in Instruments),
/// the time from the store's update until the commit (the table has the rows: the off-main layouts
/// are waited for here, never by the main thread), the rows laid out, the layout passes and the cells
/// the table made.
///
/// Opt-in (`CMUX_FEED_APPLY_COST=1`): its 240 lists take 4 to 6.5 minutes of main-thread work, and in the
/// kit's full run that work landed in FeedWebEngineBoundTests' scroll-in frames, which count all of the main
/// thread's CPU against 16.7 ms (21 and 33 frames over, ios-fast 46651974696 and 46651671611). Run it alone:
/// `scripts/ci/cmux-next-ios-sim.sh test only=CmuxMobileLiveTests/FeedApplyCostTests` (the filter sets the
/// flag; `ios-live test` and `scripts/ci/ios-sim-run` take the same arguments), or by hand
/// `TEST_RUNNER_CMUX_FEED_APPLY_COST=1 xcodebuild test-without-building ... -only-testing:CmuxMobileLiveTests/FeedApplyCostTests`.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_FEED_APPLY_COST"] == "1",
                                        "runs alone: CMUX_FEED_APPLY_COST=1"))
struct FeedApplyCostTests {
    static let runs = 20

    struct Cost {
        var applyMs = 0.0, inApplyMs = 0.0, layoutMs = 0.0, toCommitMs = 0.0, laidOut = 0, passes = 0, made = 0
        var mainMs: Double { applyMs + layoutMs }
    }

    /// `cause`: the rows above laid out before they show; `guarded`: the layout pass keeps the reader.
    static func measure(arrivals: Int, cause: Bool, guarded: Bool) async throws -> Cost {
        var items = (0 ..< 300).map { FeedReaderStaysTests.item($0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        list.laysOutRowsAboveScreen = cause
        list.keepsReaderInLayout = guarded
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let update = { list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0)) }
        update()
        await FeedVisibleRowsTests.settle(window, list, rows: items.count)
        // A screen down first: the table has the cells a reader who scrolled down has (a list that only
        // jumped holds one screen's, and a pass that needs one more makes it, about 1.5 ms a cell,
        // whatever the change was). Rows far above the reader only, never the ones next to it.
        for id in ["e8", "e150"] {
            list.scrollTo(id: id, animated: false)
            await FeedVisibleRowsTests.settle(window, list, rows: items.count)
        }
        await FeedReaderStaysTests.Rig.endUpdates(window)
        try #require(list.collectionView.flatMap { FeedReaderStaysTests.reader($0)?.id } == "e150", "the reader is not at e150")
        let apply0 = list.applyCPU, inApply0 = list.layoutInApplyCPU, layout0 = list.layoutCPU
        let laid0 = list.rowsLaidOut, passes0 = list.layoutPasses, made0 = list.newCells
        items.insert(contentsOf: (0 ..< arrivals).map { FeedReaderStaysTests.item(1_000 + $0, extra: $0 % 3, id: "new-\($0)") }, at: 0)
        let t0 = CACurrentMediaTime()
        update()
        await FeedVisibleRowsTests.settle(window, list, rows: items.count)
        await FeedReaderStaysTests.Rig.endUpdates(window)
        return Cost(applyMs: (list.applyCPU - apply0) * 1000, inApplyMs: (list.layoutInApplyCPU - inApply0) * 1000,
                    layoutMs: (list.layoutCPU - layout0) * 1000, toCommitMs: (list.lastCommitAt - t0) * 1000,
                    laidOut: list.rowsLaidOut - laid0, passes: list.layoutPasses - passes0, made: list.newCells - made0)
    }

    /// The value at `fraction` (0.5: the median) of `values`, nearest rank.
    static func quantile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)]
    }

    static func summary(_ costs: [Cost]) -> String {
        func both(_ values: [Double]) -> String { String(format: "%.2f/%.2f", quantile(values, 0.5), quantile(values, 0.9)) }
        func count(_ values: [Int]) -> Int { Int(quantile(values.map(Double.init), 0.5)) }
        return "main=\(both(costs.map(\.mainMs)))ms (apply \(both(costs.map(\.applyMs))) inApply \(both(costs.map(\.inApplyMs))), "
            + "layout \(both(costs.map(\.layoutMs)))) toCommit=\(both(costs.map(\.toCommitMs)))ms "
            + "laidOut=\(count(costs.map(\.laidOut))) passes=\(count(costs.map(\.passes))) cellsMade=\(count(costs.map(\.made)))"
    }

    @Test func arrivalsAboveTheReaderCostTheRowsThatArrived() async throws {
        for arrivals in [1, 20, 200] {
            var before: [Cost] = [], after: [Cost] = [], causeOnly: [Cost] = [], guardOnly: [Cost] = []
            // Interleaved, so a slow stretch of the host weighs on every mode.
            for _ in 0 ..< Self.runs {
                before.append(try await Self.measure(arrivals: arrivals, cause: false, guarded: false))
                after.append(try await Self.measure(arrivals: arrivals, cause: true, guarded: true))
                causeOnly.append(try await Self.measure(arrivals: arrivals, cause: true, guarded: false))
                guardOnly.append(try await Self.measure(arrivals: arrivals, cause: false, guarded: true))
            }
            print("FEED-APPLY-COST arrivals=\(arrivals) runs=\(Self.runs) median/p90 before{\(Self.summary(before))} after{\(Self.summary(after))}")
            print("FEED-APPLY-COST-SPLIT arrivals=\(arrivals) runs=\(Self.runs) median/p90 causeOnly{\(Self.summary(causeOnly))} guardOnly{\(Self.summary(guardOnly))}")
            // The rows that arrived, plus the rows on screen and near it: never the 150 rows above.
            let laidOut = after.map(\.laidOut).max() ?? 0
            #expect(laidOut <= arrivals + FeedVisibleRowsTests.layoutBudget, "\(arrivals) arrivals laid out \(laidOut) rows")
        }
    }
}
#endif
