import AppKit
@testable import CmuxNextCookieImport
@testable import CmuxNextDesign
import Testing

@Suite("CookieImportConsentPanel cache")
@MainActor
struct CookieImportConsentPanelCacheTests {
    @Test func skipsDuplicateInkApplyAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x161619),
            foreground: ThemeRGB(hex: 0xF1F1F3)
        )
        let request = CookieImportRequest(
            requester: CookieImportRequester(
                kind: .agentChat,
                name: "Agent",
                workspace: "Main",
                latestMessage: "Opening GitHub"
            ),
            reason: "Sign in to GitHub",
            source: "Google Chrome · Work",
            sourceIsSafari: false,
            domains: ["github.com"],
            target: "Default"
        )
        let consent = CookieImportConsentPanel(request: request, onShowRequester: nil)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(consent.body)

        var applies = 0
        consent.onApplyInks = { applies += 1 }

        consent.applyInks()
        let afterFirst = applies
        consent.applyInks()
        #expect(applies == afterFirst)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        consent.applyInks()
        #expect(applies == afterFirst + 1)

        consent.applyInks()
        #expect(applies == afterFirst + 1)
    }
}
