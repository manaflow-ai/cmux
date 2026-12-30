import AppKit
import CmuxNextBrowserCore
import CmuxNextDesign
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct LoadErrorViewCacheTests {
    @Test func skipsRedundantShowResetsDetailsAndCachesResolvedThemeColors() {
        let view = LoadErrorView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var showWrites = 0
        var colorUpdates = 0
        view.onShowWrite = { showWrites += 1 }
        view.onUpdateColors = { colorUpdates += 1 }

        let certError = BrowserLoadError(
            domain: NSURLErrorDomain,
            code: NSURLErrorServerCertificateUntrusted,
            message: "Untrusted certificate",
            failingURL: URL(string: "https://example.test")
        )
        view.show(certError)
        #expect(showWrites == 1)
        #expect(colorUpdates == 1)
        #expect(view.isCertificateInterstitial)
        #expect(!view.showsDetails)

        // Repeat show with identical error and unchanged state skips writes.
        view.show(certError)
        view.viewDidChangeEffectiveAppearance()
        #expect(showWrites == 1)
        #expect(colorUpdates == 1)

        // Opening details and re-calling show resets details cleanly instead of being skipped.
        view.detailsButton.performClick(nil)
        #expect(view.showsDetails)
        view.show(certError)
        #expect(showWrites == 2)
        #expect(!view.showsDetails)

        // Switching theme invalidates the cached theme key once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == 2)

        // Switching to a regular load failure updates labels and visibility.
        let netError = BrowserLoadError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            message: "Host not found",
            failingURL: URL(string: "https://missing.test")
        )
        view.show(netError)
        #expect(showWrites == 3)
        #expect(!view.isCertificateInterstitial)
    }
}
