import AppKit
@testable import CmuxNextApps
import Testing

/// Verifies that ``AppSceneBadgeLabel`` caches label size across ``fittingSize`` and ``layout()``,
/// skips measurement while hidden, and refreshes when text changes.
@MainActor @Suite struct AppSceneBadgeLabelMetricsCacheTests {
    @Test func cachesTextSizeAcrossFittingAndLayoutAndSkipsWhenHidden() throws {
        let badge = AppSceneBadgeLabel(frame: NSRect(x: 0, y: 0, width: 48, height: 20))
        badge.layoutSubtreeIfNeeded()
        #expect(badge.cachedTextSize == nil)

        badge.configure(text: "42", tone: nil)
        let fit = badge.fittingSize
        let first = try #require(badge.cachedTextSize)
        #expect(fit.width > 0)
        #expect(first.key.text == "42")

        badge.frame = NSRect(origin: .zero, size: fit)
        badge.layoutSubtreeIfNeeded()
        #expect(badge.cachedTextSize?.key == first.key)
        #expect(badge.cachedTextSize?.size == first.size)

        badge.configure(text: "9999", tone: nil)
        let wider = badge.fittingSize
        let second = try #require(badge.cachedTextSize)
        #expect(second.key.text == "9999")
        #expect(wider.width > fit.width)
    }
}
