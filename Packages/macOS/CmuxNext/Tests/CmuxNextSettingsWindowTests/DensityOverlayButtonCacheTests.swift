import AppKit
@testable import CmuxNextSettingsWindow
import Testing

@MainActor @Suite struct DensityOverlayButtonCacheTests {
    @Test func densityOverlayButtonCachesAttributedTitleAcrossRepeatedRefresh() throws {
        let button = DensityOverlayButton(title: "Capture", target: nil, action: #selector(NSObject.description))
        let firstKey = try #require(button.cachedTitleKey)
        let firstAttr = button.attributedTitle

        button.refresh()
        #expect(button.attributedTitle === firstAttr)
        #expect(button.cachedTitleKey?.font == firstKey.font)
        #expect(button.cachedTitleKey?.color == firstKey.color)
    }
}
