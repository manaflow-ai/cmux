import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct IncognitoBadgeViewFastPathTests {
    @Test func cachesChipFittingWidthAndLayoutKeyAcrossRepeatPasses() throws {
        let badge = IncognitoBadgeView(title: "Incognito", help: "Incognito window")
        let fullWidth = badge.fittingSize.width
        badge.setFrameSize(NSSize(width: fullWidth + 20, height: 22))
        badge.layoutSubtreeIfNeeded()

        let cachedWidth = try #require(badge.cachedChipFittingWidth)
        #expect(cachedWidth == fullWidth)
        let firstLayout = try #require(badge.cachedLayoutKey)
        #expect(!firstLayout.compact)

        // Repeat layout at identical bounds preserves LayoutKey.
        badge.needsLayout = true
        badge.layoutSubtreeIfNeeded()
        #expect(badge.cachedLayoutKey == firstLayout)

        // Shrinking below fitting width switches compact mode and updates LayoutKey while preserving fitting width cache.
        badge.setFrameSize(NSSize(width: 24, height: 24))
        badge.layoutSubtreeIfNeeded()
        let compactLayout = try #require(badge.cachedLayoutKey)
        #expect(compactLayout.compact)
        #expect(badge.cachedChipFittingWidth == cachedWidth)
    }
}
