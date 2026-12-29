import AppKit
@testable import CmuxNextBrowser
import Testing

/// Verifies that ``PageInfoChipButton`` skips label measurement when its label is hidden and shares cached
/// text metrics across ``labeledWidth``, ``intrinsicContentSize``, and ``layout()``.
@MainActor @Suite struct PageInfoChipMetricsCacheTests {
    @Test func skipsHiddenLabelMeasurementAndCachesVisibleLabelMetrics() throws {
        let chip = PageInfoChipButton(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        chip.indicator = PageInfoIndicator(symbol: PageInfoIndicator.secureSymbol, isTriggerable: true)
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedTextMetrics == nil)

        chip.indicator = PageInfoIndicator(symbol: PageInfoIndicator.notSecureSymbol, label: .notSecure,
                                           tone: .danger, isTriggerable: true)
        let width = chip.labeledWidth
        let first = try #require(chip.cachedTextMetrics)
        #expect(width > 32)
        #expect(first.metrics.naturalSize.width >= first.metrics.intrinsicWidth)

        chip.frame = NSRect(x: 0, y: 0, width: width, height: 24)
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedTextMetrics?.key == first.key)
        #expect(chip.cachedTextMetrics?.metrics == first.metrics)

        chip.indicator = PageInfoIndicator(symbol: PageInfoIndicator.dangerousSymbol, label: .dangerous,
                                           tone: .danger, isTriggerable: true)
        _ = chip.intrinsicContentSize
        let second = try #require(chip.cachedTextMetrics)
        #expect(second.key.text != first.key.text)
    }
}
