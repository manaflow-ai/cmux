import AppKit
@testable import CmuxNextDesign
import SwiftUI
import Testing

@MainActor
struct ThemedHostingViewInkCacheTests {
    @Test func cachesFittedInksAcrossRepeatedRefreshesAndInvalidatesOnThemeChange() throws {
        let host = ThemedHostingView(rootView: Text("Hello"))
        let scope = ThemeScope(level: .room)
        scope.root(host)

        let dark = ThemeInput(background: ThemeRGB(hex: 0x10151C), foreground: ThemeRGB(hex: 0xE8EEF5))
        scope.setOverride(try #require(ThemeSpec("Hosting Dark")), input: dark, animated: false)
        host.refreshInks()
        let baseline = host.inksFitCount
        #expect(baseline >= 1)
        #expect(host.inks != nil)

        // Repeated refreshes under identical scope tokens and ground hit cache.
        host.refreshInks()
        host.viewDidChangeEffectiveAppearance()
        #expect(host.inksFitCount == baseline)

        // Theme change invalidates and refits inks.
        let light = ThemeInput(background: ThemeRGB(hex: 0xF5F7FA), foreground: ThemeRGB(hex: 0x18202A))
        scope.setOverride(try #require(ThemeSpec("Hosting Light")), input: light, animated: false)
        host.refreshInks()
        #expect(host.inksFitCount == baseline + 1)

        // Unchanged follow-up under the new theme hits cache again.
        host.refreshInks()
        #expect(host.inksFitCount == baseline + 1)
    }
}
