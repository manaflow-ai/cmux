import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

/// Caches attributed title construction and uses an immutable copied paragraph style on ``HomeChiefSettingsTabs``.
@MainActor @Suite struct HomeChiefSettingsTabsCacheTests {
    @Test func settingsTabsUsesImmutableParagraphStyleAndSkipsRedundantSelect() throws {
        let tabs = HomeChiefSettingsTabs(segmented: true)
        tabs.select(.computer)
        let button = try #require(tabs.button(.computer))
        let first = button.attributedTitle
        let style = try #require(first.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(!(style is NSMutableParagraphStyle))

        // Repeat select and highlight no-op preserve attributed title cleanly.
        tabs.select(.computer)
        button.highlight(false)
        #expect(button.attributedTitle.isEqual(to: first))
    }
}
