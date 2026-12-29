import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingControlsCacheTests {
    @Test func onboardingButtonCachesTitleWidthAndShadowPath() throws {
        let button = HomeChiefOnboardingButton(style: .segment, title: "Balanced")
        let firstWidth = button.fittingWidth
        let cached = try #require(button.cachedTitleWidth)
        #expect(cached.text == "Balanced")
        #expect(button.fittingWidth == firstWidth)

        button.isOn = true
        button.frame = NSRect(x: 0, y: 0, width: firstWidth, height: button.height)
        button.layoutSubtreeIfNeeded()
        let shadowKey = try #require(button.cachedShadowKey)
        #expect(shadowKey.size == button.bounds.size)

        button.title = "Maximum Speed"
        let updatedWidth = button.fittingWidth
        #expect(updatedWidth > firstWidth)
        #expect(button.cachedTitleWidth?.text == "Maximum Speed")
    }

    @Test func onboardingPopupCachesTitleWidthAcrossQueries() throws {
        let popup = HomeChiefOnboardingPopup(frame: NSRect(x: 0, y: 0, width: 200, height: HomeChiefOnboardingPopup.height))
        popup.show(items: [], selected: nil, title: "Default Model")
        let firstWidth = popup.fittingWidth
        let cached = try #require(popup.cachedTitleWidth)
        #expect(cached.text == "Default Model")
        #expect(popup.fittingWidth == firstWidth)
    }
}
