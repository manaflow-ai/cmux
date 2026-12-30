import AppKit
import CmuxNextDesign
@testable import CmuxNextSettingsWindow
import Testing

@MainActor @Suite struct TuningPanelWindowCacheTests {
    @Test func skipsRedundantThemeScopeAdoptionAcrossRepeatedShows() {
        let store = TunableStore()
        let panel = TuningPanelWindow(title: "Test Tuner", descriptors: [], store: store, activeLook: nil)
        defer { panel.close() }

        let scopeA = ThemeScope(level: .room)
        let scopeB = ThemeScope(level: .room)

        // First show builds the panel and adopts scopeA exactly once (no double adopt).
        panel.show(scope: scopeA)
        #expect(panel.scopeAdoptCount == 1)

        // Repeated show with the same scope hits cache without re-adopting.
        panel.show(scope: scopeA)
        #expect(panel.scopeAdoptCount == 1)

        // Switching to a different ThemeScope invalidates and re-adopts cleanly.
        panel.show(scope: scopeB)
        #expect(panel.scopeAdoptCount == 2)

        // Repeat with scopeB hits cache again.
        panel.show(scope: scopeB)
        #expect(panel.scopeAdoptCount == 2)

        // If another window moves SettingsTheme.shared to a different scope, re-showing re-follows scopeB without re-adopting window.
        SettingsTheme.shared.follow(scopeA)
        #expect(SettingsTheme.shared.scope === scopeA)
        panel.show(scope: scopeB)
        #expect(SettingsTheme.shared.scope === scopeB)
        #expect(panel.scopeAdoptCount == 2)
    }
}
