import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteActionsMenuFastPathTests {
    @Test func actionsMenuAndRowsCacheLayoutAndColorsKeys() {
        let menu = PaletteActionsMenuView(frame: NSRect(x: 0, y: 0, width: 350, height: 220))
        let commands = [
            PaletteCommand(id: "open", title: "Open", symbol: "arrow.right", isDestructive: false, effect: .perform {}),
            PaletteCommand(id: "delete", title: "Delete", symbol: "trash", isDestructive: true, effect: .perform {}),
        ]
        let state = PaletteActionsMenuState(itemID: "row-1", itemTitle: "Workspace", commands: commands, filter: "")
        menu.update(state, alternateID: "delete")
        menu.layout()

        let firstLayout = menu.appliedLayoutKey
        let firstColors = menu.appliedColorsKey
        #expect(firstLayout != nil)
        #expect(firstColors?.groupLineCount == 1)

        // Repeat layout & appearance callbacks with steady state keep cached keys.
        menu.layout()
        menu.viewDidChangeEffectiveAppearance()
        #expect(menu.appliedLayoutKey == firstLayout)
        #expect(menu.appliedColorsKey == firstColors)

        // Resizing invalidates layout key while keeping color key.
        menu.frame = NSRect(x: 0, y: 0, width: 380, height: 220)
        menu.layout()
        #expect(menu.appliedLayoutKey != firstLayout)
        #expect(menu.appliedColorsKey == firstColors)

        // PaletteMenuRow caches paint and layout keys independently.
        let row = PaletteMenuRow(command: commands[0], keycaps: ["↩"], isSelected: true)
        row.frame = NSRect(x: 0, y: 0, width: 334, height: 36)
        row.viewDidChangeEffectiveAppearance()
        row.layout()
        let rowPaint = row.appliedPaintKey
        let rowLayout = row.appliedLayoutKey
        #expect(rowPaint?.isSelected == true)
        #expect(rowLayout != nil)

        row.viewDidChangeEffectiveAppearance()
        row.layout()
        #expect(row.appliedPaintKey == rowPaint)
        #expect(row.appliedLayoutKey == rowLayout)
    }
}
