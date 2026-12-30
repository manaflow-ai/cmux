import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import Testing

@MainActor
struct GalleryStageViewCacheTests {
    @Test func cachesThemeAndScaleAcrossRepeatedAppliesAndInvalidatesOnReload() throws {
        let url = try #require(URL(string: "about:blank"))
        let view = GalleryStageView(url: url)
        let scope = ThemeScope(level: .room)
        scope.root(view)

        let dark = ThemeInput(background: ThemeRGB(hex: 0x12161E), foreground: ThemeRGB(hex: 0xE9EEF4))
        scope.setOverride(try #require(ThemeSpec("Gallery Dark")), input: dark, animated: false)

        view.applyTheme()
        let themeBaseline = view.themeApplyCount
        let scaleBaseline = view.scaleApplyCount
        #expect(themeBaseline >= 1)
        #expect(scaleBaseline >= 1)

        // Repeated theme and scale applies hit both caches.
        view.applyTheme()
        view.applyScale()
        #expect(view.themeApplyCount == themeBaseline)
        #expect(view.scaleApplyCount == scaleBaseline)

        // Theme change invalidates theme cache while unchanged scale remains cached.
        let light = ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x1B222C))
        scope.setOverride(try #require(ThemeSpec("Gallery Light")), input: light, animated: false)
        view.applyTheme()
        #expect(view.themeApplyCount == themeBaseline + 1)
        #expect(view.scaleApplyCount == scaleBaseline)

        // Metric override change invalidates scale cache even when uiScale and Typography scales are unchanged.
        let previousPadding = DesignSettings.shared.overrides[.composerPadding]
        defer { DesignSettings.shared.setOverride(.composerPadding, previousPadding) }
        DesignSettings.shared.setOverride(.composerPadding, (previousPadding ?? 10) + 4)
        view.applyScale()
        #expect(view.scaleApplyCount == scaleBaseline + 1)
        view.applyScale()
        #expect(view.scaleApplyCount == scaleBaseline + 1)

        // Navigation reload clears both theme and scale caches.
        view.applyTheme(reload: true)
        #expect(view.themeApplyCount == themeBaseline + 2)
        #expect(view.scaleApplyCount == scaleBaseline + 2)

        // Layout syncs webView frame to bounds.
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        view.layout()
        #expect(view.webView.frame == view.bounds)
    }
}
