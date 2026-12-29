import AppKit
@testable import CmuxNextAgentActivity
import CmuxNextDesign
import CmuxTheme
import Testing

@MainActor
struct AgentActivityHostViewCacheTests {
    @Test func cachesThemeAcrossRepeatedAppliesAndInvalidatesOnChangeOrReload() throws {
        let source = AgentActivityMockSource()
        let view = AgentActivityHostView(model: AgentActivityModel(source: source), source: source)
        let scope = ThemeScope(level: .room)
        scope.root(view)

        let dark = ThemeInput(background: ThemeRGB(hex: 0x101418), foreground: ThemeRGB(hex: 0xE8D8B0))
        scope.setOverride(try #require(ThemeSpec("Activity Dark")), input: dark, animated: false)

        view.applyTheme()
        let baseline = view.themeApplyCount
        #expect(baseline >= 1)

        // Repeat apply under the same scope hits cache.
        view.applyTheme()
        view.viewDidChangeEffectiveAppearance()
        #expect(view.themeApplyCount == baseline)

        // Reload forces re-application even when theme tokens are unchanged.
        view.applyTheme(reload: true)
        #expect(view.themeApplyCount == baseline + 1)

        // Scope color change invalidates cache.
        let light = ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x1E2630))
        scope.setOverride(try #require(ThemeSpec("Activity Light")), input: light, animated: false)
        view.applyTheme()
        #expect(view.themeApplyCount == baseline + 2)

        // Layout syncs webView frame to bounds.
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        view.layout()
        #expect(view.webView.frame == view.bounds)
    }
}
