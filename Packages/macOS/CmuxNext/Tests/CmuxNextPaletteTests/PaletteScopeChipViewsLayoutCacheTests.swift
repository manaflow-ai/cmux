import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteScopeChipViewsLayoutCacheTests {
    @Test func cachesChipsAndKeywordHintLayoutKeys() {
        _ = NSApplication.shared
        let chips = PaletteScopeChipsView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        chips.update(chips: [PaletteScopeChip(levelIndex: 1, scope: .scopes, title: "Scopes", symbol: "square.grid.2x2")], style: .token)
        chips.layout()
        let firstChipsKey = chips.appliedLayoutKey
        #expect(firstChipsKey != nil)
        chips.layout()
        #expect(chips.appliedLayoutKey == firstChipsKey)

        let hint = PaletteKeywordHintView(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        hint.update(title: "Tabs")
        hint.layout()
        let firstHintKey = hint.appliedLayoutKey
        #expect(firstHintKey != nil)
        hint.layout()
        #expect(hint.appliedLayoutKey == firstHintKey)

        hint.frame = NSRect(x: 0, y: 0, width: 210, height: 28)
        hint.layout()
        #expect(hint.appliedLayoutKey != firstHintKey)
    }
}
