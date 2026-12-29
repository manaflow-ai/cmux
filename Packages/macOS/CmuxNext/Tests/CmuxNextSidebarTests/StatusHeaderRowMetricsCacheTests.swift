import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies that ``StatusHeaderRowView`` caches name and count label metrics across repeated layout passes
/// and refreshes them when row content changes.
@MainActor @Suite struct StatusHeaderRowMetricsCacheTests {
    @Test func cachesMetricsAcrossRepeatedLayoutsAndRefreshesOnContentChange() throws {
        let view = StatusHeaderRowView(key: .status(.working))
        view.frame = NSRect(x: 0, y: 0, width: 260, height: 28)
        view.configure(SidebarRow(key: .status(.working), y: 0, height: 28, section: .pinned, siblingIndex: 0,
                                  isLastInGroup: true, isCollapsed: false, childCount: 12))

        view.layoutSubtreeIfNeeded()
        let first = try #require(view.cachedMetrics)
        #expect(first.key.countText == "12")
        #expect(first.metrics.height > 0)
        #expect(first.metrics.nameNaturalWidth >= first.metrics.nameIntrinsicWidth)
        #expect(first.metrics.countNaturalWidth > 0)

        view.frame.size.width = 220
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedMetrics?.key == first.key)
        #expect(view.cachedMetrics?.metrics == first.metrics)

        view.configure(SidebarRow(key: .status(.working), y: 0, height: 28, section: .pinned, siblingIndex: 0,
                                  isLastInGroup: true, isCollapsed: false, childCount: 128))
        view.layoutSubtreeIfNeeded()
        let second = try #require(view.cachedMetrics)
        #expect(second.key.countText == "128")
        #expect(second.metrics.countNaturalWidth > first.metrics.countNaturalWidth)
    }
}
