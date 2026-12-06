import CoreGraphics
@testable import CmuxNextSidebar
import Foundation
import Testing

/// RFD 0226 section 5, item 1: one row whose new content changes its height (`SidebarListView.spliceHeights`) must cost
/// the same at 11,000 listed rows as at 50. The splice takes the shown layout, gives the row its height and moves every
/// row under it; before the prefix-sum positions it copied every row (the shown layout still holds them) and rewrote
/// each later row's y: O(rows) per height change. Positions now come from a prefix sum over chunked rows, so the change
/// copies one chunk and steps a tree of chunk shifts: O(chunk + log rows).
///
/// The harness lists `count` loose workspaces in one machine section, holds the layout as the list holds `displayed`,
/// and gives row 1 a taller then a shorter height 101 times, each on a fresh copy of the shown layout, as the splice
/// does. It prints the median and p95 of one height change per size (`HEIGHT-SPLICE-COST` lines).
@MainActor @Suite(.serialized) struct SidebarHeightSpliceCostTests {
    static let sizes = [50, 200, 1_100, 5_000, 11_000]
    static let changes = 101

    static func layout(_ count: Int) -> SidebarLayout {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = (0..<count).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("hs-\($0)"), title: "workspace \($0)")) }
        return SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: .standard,
                                  options: SidebarLayoutOptions())
    }

    static func microseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1000
    }

    static func stat(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    /// One height change per run, each on a copy of the shown layout (kept alive, as `displayed` is through the apply).
    static func sweep(_ count: Int) -> [Double] {
        var shown = layout(count)
        let position = 1
        let tall = WorkspaceRowContent(detail: "a preview line")
        let short = WorkspaceRowContent()
        let heights = (SidebarLayoutMetrics.standard.height(for: tall), SidebarLayoutMetrics.standard.height(for: short))
        var times: [Double] = []
        for run in 0..<changes {
            let content = run.isMultiple(of: 2) ? tall : short
            let height = run.isMultiple(of: 2) ? heights.0 : heights.1
            var next = shown
            times.append(microseconds { next.resizeRow(at: position, to: height, content: content) })
            shown = next
        }
        return times
    }

    @Test func oneHeightChangeCostsTheSameAtAnyRowCount() {
        _ = Self.sweep(50) // warm the allocator
        var medians: [Int: Double] = [:]
        for count in Self.sizes {
            let times = Self.sweep(count)
            medians[count] = Self.stat(times, 0.5)
            print(String(format: "HEIGHT-SPLICE-COST rows=%d p50=%.2fus p95=%.2fus", count, Self.stat(times, 0.5), Self.stat(times, 0.95)))
        }
        let small = medians[50] ?? 0, large = medians[11_000] ?? .infinity
        #expect(large <= max(small, 1) * 4, "one height change at 11,000 rows costs \(large)us, at 50 rows \(small)us")
    }

    /// The rows under a changed row move by the difference, the rows above stay, and hit testing finds each row at its
    /// new place, after changes at many places and of both signs.
    @Test(arguments: [50, 1_100])
    func heightChangesMoveTheRowsUnderThem(_ count: Int) {
        var shown = Self.layout(count)
        let made = shown
        let tall = WorkspaceRowContent(detail: "a preview line")
        let grow = SidebarLayoutMetrics.standard.height(for: tall)
        var expected = made.rows.map(\.y), heights = made.rows.map(\.height)
        for position in stride(from: count - 1, through: 0, by: -max(1, count / 37)) where made.rows[position].content != nil {
            let next = position.isMultiple(of: 3) ? WorkspaceRowContent() : tall
            let height = position.isMultiple(of: 3) ? SidebarLayoutMetrics.standard.height(for: next) : grow
            let dy = height - heights[position]
            shown.resizeRow(at: position, to: height, content: next)
            heights[position] = height
            for i in (position + 1)..<count { expected[i] += dy }
        }
        #expect(shown.rows.map(\.y) == expected)
        #expect(shown.rows.map(\.height) == heights)
        #expect(shown.totalHeight == made.totalHeight + (heights.reduce(0, +) - made.rows.map(\.height).reduce(0, +)))
        for (i, row) in shown.rows.enumerated() {
            #expect(shown.row(at: row.y + row.height / 2)?.key == row.key, "row \(i)")
            #expect(shown.row(for: row.key)?.y == row.y, "row \(i)")
        }
        #expect(made.rows.map(\.y) == Self.layout(count).rows.map(\.y), "the copy the change started from moved")
    }
}
