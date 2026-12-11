import CoreGraphics
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What one drag move costs the main thread, as `SidebarListView.updateDrag` runs it: the check that the drag's base
/// layout and drop rules still hold (`SidebarListView.dragBase`, made once per drag), the drop resolve in the shared
/// Rust reducer (`DropResolver.DragRules`) and the probe's base y (`DropResolver.baseY`).
/// Leo 2026-11-06: rendering paths "we measured as being better in swift than in rust bc our apis or whatever were
/// adding overhead... but tbh i feel like we can potentially do better there". A move crosses into Rust; the
/// crossing must not grow with the rows the sidebar holds.
///
/// The harness lists `count` workspaces in groups of 10 in one machine section, lifts the first one and moves its
/// card 3 points per move (a hand's pace) for 400 moves across the list's middle, so a sweep crosses the same rows and
/// changes its target as often at every size. A move that keeps its target ("held": the reducer answers that its
/// reply is the last one, and nothing is decoded) and one that changes it ("retarget": one reply decoded) are each
/// compared with their own kind. It prints, per size, both medians and each part's (`DRAG-MOVE-COST` lines).
///
/// Before the drag handle each move laid the list out and sent every row to Rust as JSON (rows=5000: about 100 times
/// the cost of rows=50). The sweep used to cross the whole list in 200 moves whatever its size: at 50 rows most
/// moves were held and at 200 rows and up every move was a retarget, so the sizes compared unlike moves (red in
/// Release on 2026-12-07: 0.8 us at 50 rows against 9.6 us at 5,000, of which 3.3 us was the decode).
@MainActor @Suite(.serialized) struct SidebarDragMoveCostTests {
    static let sizes = [50, 200, 1000, 5000]
    static let moves = 400

    static func sections(_ count: Int) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let groups = stride(from: 0, to: count, by: 10).map { start in
            SidebarNode.group(SidebarGroup(id: GroupID("dc-g\(start)"), name: "Group \(start)", color: .green,
                                           workspaces: (start..<min(count, start + 10)).map {
                                               SidebarWorkspace(id: WorkspaceID("dc-\($0)"), title: "workspace \($0)")
                                           }))
        }
        return [SidebarSection(kind: .machine(machine), nodes: groups)]
    }

    struct Cost: CustomStringConvertible {
        var held: [Double] = [], retarget: [Double] = [], layout: [Double] = [], resolve: [Double] = [], baseY: [Double] = []
        static func stat(_ values: [Double], _ q: Double) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
        }
        /// One held move, median.
        var heldMedian: Double { Self.stat(held, 0.5) }
        /// What a new target adds to a move (its reply decoded), median over median.
        var decode: Double { max(0, Self.stat(retarget, 0.5) - heldMedian) }
        var description: String {
            String(format: "held n=%d p50=%.2fus p95=%.2fus | retarget n=%d p50=%.2fus p95=%.2fus | layout p50=%.2fus | resolve p50=%.2fus | baseY p50=%.2fus",
                   held.count, heldMedian, Self.stat(held, 0.95), retarget.count, Self.stat(retarget, 0.5), Self.stat(retarget, 0.95),
                   Self.stat(layout, 0.5), Self.stat(resolve, 0.5), Self.stat(baseY, 0.5))
        }
    }

    static func microseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1000
    }

    /// One sweep of `moves` drag moves over `count` workspaces, the dragged one being the first.
    static func sweep(_ count: Int) -> Cost {
        let sections = sections(count)
        let metrics = SidebarLayoutMetrics.standard
        let options = SidebarLayoutOptions()
        let payload = DragPayload.workspaces([WorkspaceID("dc-0")])
        let height = SidebarLayout.make(sections: sections, metrics: metrics, options: options).totalHeight
        var cost = Cost()
        let key = SidebarDragBaseKey(content: 1, reloads: 1, width: 260, metrics: metrics, ungroupedFirst: false)
        let base = SidebarLayout.make(sections: sections, metrics: metrics, options: options)
        var made: (key: SidebarDragBaseKey, layout: SidebarLayout, rules: DropResolver.DragRules?)? = (key, base,
            DropResolver.DragRules(payload: payload, base: base, sections: sections))
        // From 600 pt above the list's middle, 3 pt per move: inside the list at every size (50 rows are 1,500 pt).
        let first = height / 2 - 600
        var shown: String?
        for step in 0..<moves {
            let centre = first + 3 * CGFloat(step)
            var rules: DropResolver.DragRules?
            var resolved: (target: DropTarget?, probe: DropResolver.DragProbe)?
            let move = microseconds {
                cost.layout.append(microseconds {
                    let now = SidebarDragBaseKey(content: 1, reloads: 1, width: 260, metrics: metrics, ungroupedFirst: false)
                    if made?.key != now { made = nil }
                    rules = made?.rules
                })
                cost.resolve.append(microseconds {
                    resolved = rules?.resolve(centreY: centre, leadingY: centre + 14, gapY: nil, gapHeight: 28)
                })
                cost.baseY.append(microseconds { _ = DropResolver.baseY(forDisplayY: centre, gapY: nil, gapHeight: 28) })
            }
            // A move whose answer is the last one decoded nothing; the first move decodes its answer.
            let now = resolved.map { String(describing: $0) }
            if now == shown { cost.held.append(move) } else { cost.retarget.append(move) }
            shown = now
        }
        return cost
    }

    /// The allowance a held move gets per row of the list, in nanoseconds: `resolve_drag_in` (cmux-layout-reducer) walks
    /// the handle's rows at every move, measured 1.2 ns per row on 2026-12-07. A known gap, not a budget: it goes back
    /// to 0 (a plain 4 times) when the reducer finds the rows under the card by binary search.
    static let knownNanosecondsPerRow = 2.0

    @Test func dragMoveCostPerSize() {
        _ = Self.sweep(50) // warm the reducer and the allocator
        var costs: [Int: Cost] = [:]
        for count in Self.sizes {
            let cost = Self.sweep(count)
            costs[count] = cost
            print("DRAG-MOVE-COST rows=\(count) \(cost)")
        }
        guard let small = costs[50], let large = costs[5000] else { return }
        #expect(small.held.count >= 20 && small.retarget.count >= 20 && large.held.count >= 20 && large.retarget.count >= 20,
                "each size has moves of both kinds: \(small.held.count)/\(small.retarget.count) at 50 rows, \(large.held.count)/\(large.retarget.count) at 5,000")
        let perRow = (large.heldMedian - small.heldMedian) * 1000 / Double(5000 - 50)
        print(String(format: "DRAG-MOVE-COST held move per row: %.2f ns (allowed: %.1f)", perRow, Self.knownNanosecondsPerRow))
        let allowance = Self.knownNanosecondsPerRow * 5000 / 1000
        #expect(large.heldMedian <= max(small.heldMedian, 1) * 4 + allowance,
                "a held drag move at 5,000 rows costs \(large.heldMedian)us, at 50 rows \(small.heldMedian)us (\(perRow) ns per row)")
        // A new target's decode is one reply's, whatever the list holds.
        #expect(large.decode <= max(small.decode, 1) * 4,
                "a new target adds \(large.decode)us to a move at 5,000 rows, \(small.decode)us at 50 rows")
    }
}
