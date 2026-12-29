import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenStatsPanelCacheTests {
    @Test func reusesStatsParagraphStyleAcrossValueTicksAndCachesFittingSize() throws {
        let panel = MacScreenStatsPanel(frame: .zero)
        panel.show([("Rate", "120 fps"), ("Latency", "8 ms")], strained: false)

        let firstStyle = try #require(panel.cachedStatsParagraphStyle?.style)
        let firstSize = panel.fittingSize
        #expect(panel.cachedFittingSize == firstSize)
        #expect(panel.fittingSize == firstSize)

        // Updating only values reuses the exact same cached NSParagraphStyle and refreshes fittingSize.
        panel.show([("Rate", "119 fps"), ("Latency", "9 ms")], strained: true)
        let secondStyle = try #require(panel.cachedStatsParagraphStyle?.style)
        #expect(firstStyle === secondStyle)
        #expect(panel.cachedFittingSize == nil)
        let updatedSize = panel.fittingSize
        #expect(panel.cachedFittingSize == updatedSize)

        // Changing labels rebuilds the paragraph style with updated tab stops.
        panel.show([("Frame Rate", "120 fps"), ("Round Trip Latency", "8 ms")], strained: false)
        let thirdStyle = try #require(panel.cachedStatsParagraphStyle?.style)
        #expect(thirdStyle !== firstStyle)
        #expect((thirdStyle.tabStops.first?.location ?? 0) > (firstStyle.tabStops.first?.location ?? 0))
    }
}
