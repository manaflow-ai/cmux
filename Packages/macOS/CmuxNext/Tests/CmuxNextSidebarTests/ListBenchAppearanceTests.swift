#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The list bench's dark runs drew the light look: it set the bench window's `appearance`, which the theme scopes do
/// not follow, so every dark record and still was the light sidebar. A look the bench asks for is the look its view
/// draws in, through the app's appearance or, when the config theme has one look, the bench window's own scope.
@MainActor
struct ListBenchAppearanceTests {
    @Test func theViewDrawsInTheLookTheBenchAskedFor() {
        let scope = ThemeScope(level: .room)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        scope.root(view)
        for appearance in ["dark", "light", "dark"] {
            let look = ListBenchAppearance.settle(appearance, view: view)
            #expect(look.dark == (appearance == "dark"))
            #expect(view.themeTokens.isDark == (appearance == "dark"))
            #expect(look.route == "system" || look.route == "fallback")
        }
    }

    @Test func theAppScopeIsNeverRecolored() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let before = ThemeScope.app.tokens.isDark
        let look = ListBenchAppearance.settle(before ? "light" : "dark", view: view)
        #expect(ThemeScope.app.tokens.isDark == before)
        #expect(look.route == "unmatched")
    }
}
#endif
