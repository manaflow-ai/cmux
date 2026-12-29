import AppKit
import CmuxNextDesign
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct NativeNewTabViewCacheTests {
    @Test func cachesCardLayoutAndResolvedThemeColorsAcrossSteadyPasses() {
        let page = AgentPaneNewTab(
            kind: .agent,
            omnibar: AgentPaneOmnibar(workspaces: []),
            projects: ["/Users/me/fun/cmux"],
            lastAgent: "claude",
            home: "/Users/me"
        )
        let model = NativeNewTabModel(page: page, actions: NativeNewTabActions())
        model.text = "cmux"
        let view = NativeNewTabView(model: model)

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var colorUpdates = 0
        var layoutPasses = 0
        view.onUpdateColors = { colorUpdates += 1 }
        view.onLayoutPass = { layoutPasses += 1 }

        view.layout()
        #expect(layoutPasses == 1)

        // Repeat layout at identical bounds, density, and row count skips frame churn.
        view.layout()
        #expect(layoutPasses == 1)

        // Resize invalidates layout once.
        view.frame = NSRect(x: 0, y: 0, width: 920, height: 640)
        view.layout()
        view.layout()
        #expect(layoutPasses == 2)

        // Theme switch invalidates ThemeKey once across light -> dark.
        view.viewDidChangeEffectiveAppearance()
        let afterLight = colorUpdates
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight + 1)

        // Density switch invalidates LayoutKey cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.layout()
        }
        #expect(layoutPasses > afterCompact)
    }
}
