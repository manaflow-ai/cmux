#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// Web bodies are measured before they scroll in (the renderer's one off-screen measurer, from the table's
/// prefetch), so a row comes in at its own height and its web view's paint never resizes it. Before, a web row
/// came in at an estimate (`FeedRowLayout.webEstimate`) and changed height when its web view painted: 200.3 pt to
/// 174.3 pt for a two-line math body, moving every row under it. In the bound suite (serialized with it: its
/// teardown check counts every Feed the suite made).
extension FeedWebEngineBoundTests {
    /// A web row the table prefetches (about a screen ahead of a scroll) is measured then, so it scrolls in at
    /// its own height: when its web view attaches and paints, the row does not change height.
    @Test func aRowPrefetchedAheadScrollsInAtItsHeight() async throws {
        await Self.withRig(rows: 60, "prefetch") { rig in
            let table = rig.table
            Self.renderer.resetPeak()
            let target = 40
            let paths = (34 ... 46).map { IndexPath(row: $0, section: 1) }
            rig.list.tableView(table, prefetchRowsAt: paths)
            // The measurer works through them while the reader stays where they are.
            await Self.idle(rig.window, seconds: 4)
            let measuredPeak = Self.renderer.census
            rig.list.scrollTo(id: "m\(target)", animated: false)
            await Self.idle(rig.window, seconds: 0.05)
            let path = IndexPath(row: target, section: 1)
            let arrived = table.rectForRow(at: path).height
            // It settles, its web view attaches, renders and reports its height.
            await Self.idle(rig.window, seconds: 2.5)
            let attached = table.cellForRow(at: path).map(Self.holdsWebView) ?? false
            let settledHeight = table.rectForRow(at: path).height
            Self.report("prefetch", "arrived=\(arrived) settled=\(settledHeight) attached=\(attached) measure{\(measuredPeak)}")
            #expect(attached, "the row on screen holds no web view after it settled")
            #expect(abs(arrived - settledHeight) <= 0.5, "the row scrolled in at \(arrived) pt and changed to \(settledHeight) pt when its web body painted")
            #expect(measuredPeak.peak <= Self.bound)
        }
    }
}
#endif
