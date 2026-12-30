import AppKit
import CmuxNextDesign
import CmuxNextHomeModel
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChatColorsViewCacheTests {
    @Test func skipsRedundantShowWritesAcrossSteadyAppearanceCallbacks() {
        let suiteName = "cmux.test.homeChatColors.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = HomeChatColorStore(defaults: defaults)
        let view = HomeChatColorsView(
            store: store,
            conversation: "chief-main",
            resolve: { HomeChatColorsPreview.resolveInScope($0, design: .shared) },
            onDone: {}
        )
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var showWrites = 0
        view.onShowWrite = { showWrites += 1 }

        view.viewDidChangeEffectiveAppearance()
        let afterLight = showWrites
        view.viewDidChangeEffectiveAppearance()
        #expect(showWrites == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(showWrites == afterLight + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(showWrites == afterLight + 1)
    }
}
