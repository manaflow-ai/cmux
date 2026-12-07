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

    /// While the Feed moves (a drag, a fling, an animated jump such as the screenshot rig's `scrollTo(id:)`), a row
    /// the table already sized keeps its height when its body's measured height arrives; it takes it once the Feed
    /// is still, the reader's row held. Before, each measured height resized its row under the moving list: UIKit's
    /// animated jump to stress-4 then ended rows past it in 5 of 8 launches (base, and the bound without measuring
    /// ahead: 0 of 14).
    @Test func aSizedRowKeepsItsHeightWhileTheFeedMoves() async throws {
        // Bodies the renderer has not measured (no earlier test's height), so they are measured while it moves.
        await Self.withRig(rows: 60, "moving", salt: " (\(UUID().uuidString.prefix(8)))") { rig in
            let table = rig.table
            // The rows on screen have painted (a web view's own height is not what this is about).
            await Self.wait(seconds: 8) { Self.onScreenCells(table).allSatisfy { Self.webHost(in: $0)?.isPainted == true } }
            await Self.idle(rig.window, seconds: 0.3)
            // Rows below the screen, sized now at their estimates, then prefetched: their bodies are measured while
            // the Feed moves a point a frame, as a slow drag does.
            let rows = (8 ..< 32).map { IndexPath(row: $0, section: 1) }
            func heights() -> [CGFloat] { rows.map { table.rectForRow(at: $0).height } }
            let sized = heights()
            rig.list.tableView(table, prefetchRowsAt: rows)
            var changed: [String] = []
            var movingFrames = 0
            for _ in 0 ..< 90 {
                table.contentOffset.y += 1
                rig.window.layoutIfNeeded()
                // The list settles 150 ms after the last move on media time, which a test cannot move yet (T38 left
                // it): a frame a starved simulator stretches past that lets it settle mid-drag.
                try? await Task.sleep(for: .milliseconds(16)) // test: a frame of the slow drag the test plays (iOS simulator only)
                guard !rig.list.rowsSettled else { continue }
                movingFrames += 1
                for (i, (a, b)) in zip(sized, heights()).enumerated() where abs(a - b) > 0.25 && !changed.contains(where: { $0.hasPrefix("m\(i + 8) ") }) {
                    changed.append("m\(i + 8) \(a)->\(b) at frame \(movingFrames)")
                }
            }
            // Still: the held heights go in.
            await Self.idle(rig.window, seconds: 1.5)
            let resized = zip(sized, heights()).filter { abs($0 - $1) > 0.25 }.count
            Self.report("moving", "movingFrames=\(movingFrames) changedWhileMoving=\(changed.count) resizedOnceStill=\(resized) \(changed.prefix(4).joined(separator: "; "))")
            #expect(movingFrames > 60, "the Feed was not moving (\(movingFrames) frames)")
            #expect(changed.isEmpty, "\(changed.count) sized rows changed height while the Feed moved: \(changed.prefix(6).joined(separator: "; "))")
            #expect(resized > 0, "no measured height went in once the Feed was still")
        }
    }

    /// Lets the run loop turn (layout, the list's settle task, web view callbacks) for `seconds`, laying the window
    /// out every display frame.
    static func idle(_ window: UIWindow, seconds: Double) async {
        await wait(seconds: seconds, in: window) { false }
    }
}
#endif
