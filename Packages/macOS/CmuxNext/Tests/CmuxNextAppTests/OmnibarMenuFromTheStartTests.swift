import AppKit
@testable import CmuxNextApp
import CmuxNextBrowser
import Testing

/// The address field's right-click rows ("Always Show Full URLs", "Search Bar Layout", "Manage Search Engines…") are
/// on a profile's suggestion engine from its start, so a bar with no browser tab behind it has them: a New Tab page's
/// bar, a pane's own field. They came with the first browser tab of the run: a window that opened on a New Tab page
/// showed none.
@MainActor @Suite(.serialized) struct OmnibarMenuFromTheStartTests {
    @Test func anEngineWithNoBrowserTabHasTheMenusRows() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let display = services.cache.suggestionEngine.display
        #expect(display.setShowsFullURLs != nil)
        #expect(display.manageSearchEngines != nil)
        // "Search Bar Layout" writes a setting: these services have no settings yet, so the hook is there and gives no row.
        let rows = try #require(display.appMenuItems?())
        #expect(rows.isEmpty)
    }
}
