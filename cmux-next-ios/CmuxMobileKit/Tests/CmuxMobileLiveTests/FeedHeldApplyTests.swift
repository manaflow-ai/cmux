#if os(iOS)
@testable import CmuxMobileFeed
import QuartzCore
import SwiftUI
import Testing
import UIKit

/// What the list holds for rest is pending work until it lands. A change that comes within `restQuiet` of a
/// scroll callback waits for rest (FEED-15: a drag, a deceleration or a programmatic move all count), and the
/// rest check applies it about 0.1 s later. `hasPendingWork` read only the scheduled apply and the layout batch,
/// so while a change waited for rest the list read idle with the change not applied: `FeedVisibleRowsTests`'
/// settle returned there and read a rotation that had laid out nothing, its rows still at the old width's heights
/// (r15fix2: resize laidOut 0 reconfigured 0 configured 0 heights 8, rows e23 and e24 at 266 and 134 pt for
/// layouts of 178 and 112).
@MainActor @Suite(.serialized) struct FeedHeldApplyTests {
    /// A rotation while a finger is on the list (after a 1 pt move): the relayout waits for rest, and the
    /// settle that waits on `hasPendingWork` returns once it has landed, with every row on screen at its layout's
    /// height for the new width.
    @Test func aRelayoutHeldForRestIsPendingWorkUntilItLands() async throws {
        let n = 1_000
        let items = (0 ..< n).map { FeedVisibleRowsTests.item($0) }
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(), control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        await FeedVisibleRowsTests.settle(window, list, rows: n)
        list.scrollTo(id: "e20", animated: false)
        await FeedVisibleRowsTests.settle(window, list, rows: n)
        let table = try #require(list.collectionView)
        let before = FeedVisibleRowsTests.counts(list)

        // A finger on the list while the phone turns: the relayout waits for rest. Held by the seam, not
        // by the clock (a nudge's `restQuiet` ran out before the apply when other suites kept the main
        // actor busy, fleet run at c6153b61).
        list.fingerOnList = { _ in true }
        table.contentOffset.y += 1
        window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        let heldBy = Date().addingTimeInterval(10)
        while !list.hasPendingWork || !(table.accessibilityValue ?? "").contains("held while scrolling"), Date() < heldBy {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
        // The finger lifts with no further event: the rest check releases what waited.
        list.fingerOnList = { _ in false }
        let t0 = CACurrentMediaTime()
        await FeedVisibleRowsTests.settle(window, list, rows: n)

        let waited = CACurrentMediaTime() - t0
        let resize = FeedVisibleRowsTests.counts(list) - before
        #if DEBUG
        // The case this test is about: the relayout did wait for rest (else it proves nothing about held work).
        let trace = table.accessibilityValue ?? ""
        #expect(trace.contains("held while scrolling"), "the rotation's relayout did not wait for rest: \(trace.suffix(400))")
        #endif
        #expect(!list.hasPendingWork)
        #expect(resize.reconfigured > 0 && resize.laidOut > 0,
                "settle returned after \(Int(waited * 1000)) ms with the rotation's relayout not applied: \(resize)")
        #expect(FeedVisibleRowsTests.staleRows(list).isEmpty,
                "rows on screen at a height not their layout's: \(FeedVisibleRowsTests.staleRows(list))")
        // Released by the rest check, with no further event, well inside settle's bound.
        #expect(waited < 2, "the held relayout took \(Int(waited * 1000)) ms to land")
    }
}
#endif
