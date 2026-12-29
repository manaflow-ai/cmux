import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PalettePreviewPaneFastPathTests {
    @Test func previewPaneCachesThemeAndLayoutKeysAcrossSteadyState() throws {
        let pane = PalettePreviewPaneView(frame: NSRect(x: 0, y: 0, width: 260, height: 320))
        let item = PaletteItem(
            id: "item-1",
            title: "Open Workspace",
            subtitle: "Projects/cmux",
            symbol: "command",
            primary: PaletteCommand(id: "cmd", title: "Open Workspace", effect: .perform {})
        )
        pane.show(item, version: 1)

        pane.layout()
        let firstTheme = try #require(pane.appliedThemeKey)
        let firstLayout = try #require(pane.appliedLayoutKey)

        // Steady-state layout keeps both theme and layout cache keys intact.
        pane.layout()
        #expect(pane.appliedThemeKey == firstTheme)
        #expect(pane.appliedLayoutKey == firstLayout)

        // Resizing updates layout key while keeping theme key cached.
        pane.frame = NSRect(x: 0, y: 0, width: 300, height: 320)
        pane.layout()
        let resizedLayout = try #require(pane.appliedLayoutKey)
        #expect(resizedLayout != firstLayout)
        #expect(pane.appliedThemeKey == firstTheme)
    }
}
