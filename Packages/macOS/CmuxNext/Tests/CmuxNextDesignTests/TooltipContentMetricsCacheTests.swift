import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies that ``TooltipContentView`` shares cached text and keycap metrics across ``fittingSurfaceSize``
/// and ``layout()`` and refreshes when text or shortcut changes.
@MainActor @Suite struct TooltipContentMetricsCacheTests {
    @Test func cachesTextAndKeycapMetricsAcrossFittingAndLayout() throws {
        let view = TooltipContentView(frame: .zero)
        view.set(text: "Open command palette", shortcut: "⌘K")

        let fit = view.fittingSurfaceSize()
        let firstText = try #require(view.cachedTextSize)
        let firstKeycap = try #require(view.cachedKeycapSize)
        #expect(fit.width > 0)
        #expect(firstText.key.text == "Open command palette")
        #expect(firstKeycap.size.width > 0)

        view.frame = NSRect(origin: .zero, size: fit)
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedTextSize?.key == firstText.key)
        #expect(view.cachedTextSize?.size == firstText.size)
        #expect(view.cachedKeycapSize?.key == firstKeycap.key)
        #expect(view.cachedKeycapSize?.size == firstKeycap.size)

        view.set(text: "Close tab", shortcut: nil)
        #expect(view.cachedKeycapSize == nil)
        _ = view.fittingSurfaceSize()
        #expect(view.cachedTextSize?.key.text == "Close tab")
        #expect(view.cachedKeycapSize == nil)
    }
}
