import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies text metric caching in ``SidebarPullRequestBadgeView`` and ``SidebarKeycapView``.
@MainActor @Suite struct SidebarSessionTreeMetricsCacheTests {
    @Test func pullRequestBadgeCachesCountMetricsAcrossIntrinsicSizeAndLayout() throws {
        let badge = SidebarPullRequestBadgeView(frame: NSRect(x: 0, y: 0, width: 48, height: 18))
        badge.configure(SidebarPullRequestBadge(count: 3, status: .passing))

        let size = badge.intrinsicContentSize
        let first = try #require(badge.cachedCountSize)
        #expect(size.width > 0)
        #expect(first.key.text == "3")

        badge.frame = NSRect(origin: .zero, size: size)
        badge.layoutSubtreeIfNeeded()
        #expect(badge.cachedCountSize?.key == first.key)
        #expect(badge.cachedCountSize?.size == first.size)

        badge.configure(SidebarPullRequestBadge(count: 14, status: .failing))
        _ = badge.intrinsicContentSize
        #expect(badge.cachedCountSize?.key.text == "14")
    }

    @Test func keycapViewCachesDigitHeightAndSkipsEmptyDigit() throws {
        let keycap = SidebarKeycapView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        keycap.layoutSubtreeIfNeeded()
        #expect(keycap.cachedDigitHeight == nil)

        keycap.configure(4)
        keycap.layoutSubtreeIfNeeded()
        let first = try #require(keycap.cachedDigitHeight)
        #expect(first.key.text == "4")
        #expect(first.height > 0)

        keycap.needsLayout = true
        keycap.layoutSubtreeIfNeeded()
        #expect(keycap.cachedDigitHeight?.key == first.key)
        #expect(keycap.cachedDigitHeight?.height == first.height)
    }
}
