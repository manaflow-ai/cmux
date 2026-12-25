@testable import CmuxNextBrowser
import Testing

/// Design mode ships on: its toolbar button is enabled with no Debug setting, and shows when the
/// mode is on.
@Suite struct BrowserPageTunablesTests {
    @Test func designModeButtonIsEnabledWithNoDebugSetting() {
        let off = BrowserToolbarPolicy.state(.designMode, BrowserToolbarFacts(engine: .webkit, hostsDevTools: true, designMode: false))
        #expect(off.isEnabled)
        #expect(!off.isActive)
        #expect(!BrowserPageTunables.all.contains { $0.key == "browserPage.uiPointer" })
    }

    @Test func anActiveModeShowsAsActive() {
        let state = BrowserToolbarPolicy.state(.designMode, BrowserToolbarFacts(engine: .webkit, hostsDevTools: true, designMode: true))
        #expect(state.isEnabled && state.isActive)
    }
}
