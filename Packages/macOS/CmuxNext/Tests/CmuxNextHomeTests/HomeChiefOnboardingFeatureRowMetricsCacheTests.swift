import AppKit
@testable import CmuxNextHome
import Testing

/// Verifies that ``HomeChiefOnboardingFeatureRow`` shares cached title and detail heights between
/// ``height(for:)`` and ``layout()`` and refreshes when width or scale changes.
@MainActor @Suite struct HomeChiefOnboardingFeatureRowMetricsCacheTests {
    @Test func sharesCachedMetricsBetweenHeightQueryAndLayout() throws {
        let row = HomeChiefOnboardingFeatureRow(
            icon: .agentChat,
            title: "Works with your agents",
            detail: "Starts tasks, tracks progress, and summarizes results across workspaces."
        )
        let height = row.height(for: 300)
        let first = try #require(row.cachedTextMetrics)
        #expect(height > 0)
        #expect(first.metrics.titleHeight > 0)
        #expect(first.metrics.detailHeight > 0)

        row.frame = NSRect(x: 0, y: 0, width: 300, height: height)
        row.layoutSubtreeIfNeeded()
        #expect(row.cachedTextMetrics?.key == first.key)
        #expect(row.cachedTextMetrics?.metrics == first.metrics)

        let narrowHeight = row.height(for: 140)
        let narrow = try #require(row.cachedTextMetrics)
        #expect(narrow.key.width != first.key.width)
        #expect(narrowHeight >= height)
    }
}
