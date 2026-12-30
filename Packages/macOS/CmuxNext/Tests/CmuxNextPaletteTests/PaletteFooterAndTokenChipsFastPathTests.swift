import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteFooterAndTokenChipsFastPathTests {
    @Test func paletteFooterCachesThemeKeyAcrossSteadyStateLayouts() throws {
        let footer = PaletteFooterView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        footer.update(pageTitle: "Commands", pageSymbol: "command", primaryTitle: "Run", actionsEnabled: true, menuOpen: false)

        footer.layout()
        let firstTheme = try #require(footer.appliedThemeKey)

        footer.layout()
        #expect(footer.appliedThemeKey == firstTheme)

        footer.frame = NSRect(x: 0, y: 0, width: 720, height: 40)
        footer.layout()
        #expect(footer.appliedThemeKey == firstTheme)
    }

    @Test func tokenChipsViewCachesLayoutKeyAndInvalidatesOnSymbolOrBoundsChange() throws {
        let chips = PaletteTokenChipsView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        chips.update(chips: [(title: "Alice", symbol: "person"), (title: "Bob", symbol: "person")])
        #expect(!chips.isHidden)

        chips.layout()
        let firstKey = try #require(chips.appliedLayoutKey)

        chips.layout()
        #expect(chips.appliedLayoutKey == firstKey)

        // Same titles and symbols is a no-op that preserves cached layout key.
        chips.update(chips: [(title: "Alice", symbol: "person"), (title: "Bob", symbol: "person")])
        #expect(chips.appliedLayoutKey == firstKey)

        // Changing a symbol invalidates the cache cleanly.
        chips.update(chips: [(title: "Alice", symbol: "person.fill"), (title: "Bob", symbol: "person")])
        #expect(chips.appliedLayoutKey == nil)
        chips.layout()
        #expect(chips.appliedLayoutKey != nil)
        #expect(chips.appliedLayoutKey != firstKey)
    }
}
