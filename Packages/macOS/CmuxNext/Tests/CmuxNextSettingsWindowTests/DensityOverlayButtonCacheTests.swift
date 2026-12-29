import AppKit
@testable import CmuxNextSettingsWindow
import Testing

@MainActor @Suite struct DensityOverlayButtonCacheTests {
    @Test func refreshReusesAttributedTitleWhenFontAndPrimaryColorMatch() throws {
        let base = SettingsTheme.shared.tokens
        let button = DensityOverlayButton(title: "Capture", tokens: base, target: nil, action: #selector(NSView.display as (NSView) -> () -> Void))
        let firstTitle = button.attributedTitle
        let firstKey = try #require(button.cachedTitleKey)

        button.refresh()
        #expect(button.attributedTitle === firstTitle)
        #expect(button.cachedTitleKey?.textPrimary == firstKey.textPrimary)

        var updated = base
        updated.textPrimary = updated.accent
        if updated.textPrimary != base.textPrimary {
            button.tokens = updated
            #expect(button.cachedTitleKey?.textPrimary == updated.textPrimary)
            #expect(button.attributedTitle !== firstTitle)
        }
    }
}
