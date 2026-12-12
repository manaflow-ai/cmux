#if os(iOS)
@testable import CmuxMobileFeed
import QuartzCore
import SwiftUI
import Testing
import UIKit

/// What the list holds for rest is pending work until it lands. A change that comes within `restQuiet` of a
/// scroll callback waits for rest (FEED-15: a drag, a deceleration or a programmatic move all count), and the
/// rest check applies it about 0.1 s later. `hasPendingWork` read only the scheduled apply and the layout batch,
/// so while a change waited for rest the list read idle with the change not applied: a test's settle
/// returned there and read a rotation that had laid out nothing, its rows still at the old width's heights
/// (r15fix2: resize laidOut 0 reconfigured 0 configured 0 heights 8, rows e23 and e24 at 266 and 134 pt for
/// layouts of 178 and 112).
@MainActor @Suite(.serialized) struct FeedHeldApplyTests {
    /// A rotation right after a 1 pt programmatic move (one scroll callback): the relayout waits for rest, and the
    /// settle that waits on `hasPendingWork` returns once it has landed, with every row on screen at its layout's
    /// height for the new width.
    ///
    /// Its last check times the landing on the wall clock (`waited < 2`), so it runs alone (`CMUX_KIT_MEASURED_ALONE=1`,
    /// scripts/ci/ios_kit_measured_alone.py): in the main pass of a whole kit, beside the other `@MainActor` suites of
    /// CmuxMobileLiveTests, the rest check's release came 3,193 ms in, and in the eight kits before it, the test passed (T54).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "times the held relayout on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func aRelayoutHeldForRestIsPendingWorkUntilItLands() async throws {
        let n = 1_000
        let items = (0 ..< n).map { FeedListSettle.item($0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        await FeedListSettle.settle(window, list, rows: n)
        list.scrollTo(id: "e20", animated: false)
        await FeedListSettle.settle(window, list, rows: n)
        let table = try #require(list.collectionView)
        let before = list.rowsReconfigured
        let t0 = CACurrentMediaTime()

        table.contentOffset.y += 1
        window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        await FeedListSettle.settle(window, list, rows: n)

        let waited = CACurrentMediaTime() - t0
        let reconfigured = list.rowsReconfigured - before
        #if DEBUG
        // The case this test is about: the relayout did wait for rest (else it proves nothing about held work).
        let trace = table.accessibilityValue ?? ""
        #expect(trace.contains("held while scrolling"), "the rotation's relayout did not wait for rest: \(trace.suffix(400))")
        #endif
        #expect(!list.hasPendingWork)
        #expect(reconfigured > 0,
                "settle returned after \(Int(waited * 1000)) ms with the rotation's relayout not applied (\(reconfigured) rows reconfigured)")
        #expect(FeedListSettle.staleRows(list).isEmpty,
                "rows on screen at a height not their layout's: \(FeedListSettle.staleRows(list))")
        // Released by the rest check, with no further event, well inside settle's bound.
        #expect(waited < 2, "the held relayout took \(Int(waited * 1000)) ms to land")
    }
}
#endif
