import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A large-session check read every row `debug.sidebar_rows` returns as a realized row view: with about 1,500
/// workspaces listed it returned 1,515 rows, every one with a frame, and the probe took several times as long as on
/// a list of 345. Those rows are the layout's (every listed row has a frame, realized or not); the row views are
/// bounded by the visible rows plus the overscan however far the list was selected and scrolled. The probe still
/// walked, converted and serialized every listed row on the main actor, so a check that polls it holds the main
/// thread in proportion to the list. `realizedOnly` reports the rows that have a view, so a poll costs what the
/// screen shows.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRealizedRowsBoundTests {
    static let count = 1_500

    /// The rows the clip shows, and the rows a pass may keep a view for (the overscan and the prune margin around it).
    private static func window(_ bench: SidebarScrollBench) -> (visible: Int, keep: Int) {
        let clip = bench.clip.bounds
        let keepRect = clip.insetBy(dx: 0, dy: -(SidebarStyle.overscan + SidebarStyle.pruneMargin))
        let rows = bench.list.displayed.rows.map { bench.list.frame(for: $0) }
        return (rows.filter { clip.intersects($0) }.count, rows.filter { keepRect.intersects($0) }.count)
    }

    /// Selects workspaces down the whole list (each revealed), then scrolls to the end and back: the row views stay
    /// within twice the visible rows plus the overscan after every step, never growing with the rows ever shown.
    private static func walk(_ bench: SidebarScrollBench, check: (String) -> Void) {
        for index in Array(stride(from: 0, to: count, by: 150)) + [count - 1] {
            bench.model.apply(.select(bench.rows[index].id))
            bench.sidebar.revealSelection()
            bench.drawFrame()
            check("after selecting workspace \(index)")
        }
        var y: CGFloat = 0
        while y < bench.maxY {
            y = min(bench.maxY, y + 600)
            _ = bench.frame(to: y)
        }
        check("at the end of the list")
        while y > 0 {
            y = max(0, y - 600)
            _ = bench.frame(to: y)
        }
        check("back at the top")
    }

    @Test func rowViewsStayBoundedAcrossSelectingAndScrollingTheWholeList() throws {
        let bench = SidebarScrollBench(count: Self.count)
        defer { bench.close() }
        try #require(bench.clip.bounds.height > 0)
        try #require(bench.list.displayed.rows.count >= Self.count)
        var most = 0
        Self.walk(bench) { when in
            let (visible, keep) = Self.window(bench)
            let realized = bench.list.rowViews.count
            most = max(most, realized)
            #expect(realized <= visible * 2 + (keep - visible), "\(when): \(realized) row views for \(visible) visible, \(keep) kept")
            #expect(bench.rowViewsInList <= bench.list.rowPool.limit + keep * 2, "\(when): \(bench.rowViewsInList) row views in the list")
        }
        #expect(most < Self.count / 10, "the row views reached \(most) of \(Self.count) listed rows")
    }

    /// The probe's realized report lists the rows that have a view, in list order, each with its view's frame; the
    /// full report still lists every row of the layout.
    @Test func theRealizedReportHoldsOnlyTheRowsWithAView() throws {
        let bench = SidebarScrollBench(count: Self.count)
        defer { bench.close() }
        try #require(bench.clip.bounds.height > 0)
        Self.walk(bench) { _ in }
        bench.model.apply(.select(bench.rows[Self.count - 40].id))
        bench.sidebar.revealSelection()
        bench.drawFrame()
        let realized = bench.sidebar.debugRows(realizedOnly: true).rows
        let all = bench.sidebar.debugRows().rows
        #expect(all.count == bench.list.displayed.rows.count, "the full report listed \(all.count) of \(bench.list.displayed.rows.count) rows")
        #expect(realized.count == bench.list.rowViews.count, "the realized report listed \(realized.count) rows for \(bench.list.rowViews.count) row views")
        #expect(realized.allSatisfy { $0.viewFrame != nil }, "a realized row had no view frame")
        #expect(realized.map(\.frame.minY) == realized.map(\.frame.minY).sorted(), "the realized rows are not in list order")
        let selected = String(describing: SidebarRowKey.workspace(bench.rows[Self.count - 40].id))
        #expect(realized.contains { $0.key == selected }, "the revealed selected row is missing from the realized report")
        // The same rows, field for field, as the full report has for them.
        let byKey = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for row in realized {
            let full = try #require(byKey[row.key])
            #expect(row.frame == full.frame && row.windowFrame == full.windowFrame && row.viewFrame == full.viewFrame
                && row.title == full.title && row.selected == full.selected, "\(row.key) reports differently")
        }
        let report = bench.sidebar.debugReport(realizedOnly: true)
        #expect((report["rows"] as? [[String: Any]])?.count == bench.list.rowViews.count, "debugReport(realizedOnly:) rows")
    }
}
