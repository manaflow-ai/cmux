import AppKit
@testable import CmuxNextPalette
import Testing

@Suite("PaletteActionsMenuView cache")
@MainActor
struct PaletteActionsMenuViewCacheTests {
    @Test func skipsDuplicateThemeApplyAndRowLayoutAndRefreshesOnUpdate() {
        let menu = PaletteActionsMenuView(frame: NSRect(x: 0, y: 0, width: 350, height: 220))
        var menuApplies = 0
        menu.onApplyColors = { menuApplies += 1 }

        let open = PaletteCommand(id: "open", title: "Open", symbol: "arrow.right", effect: .perform {})
        let delete = PaletteCommand(id: "delete", title: "Delete", symbol: "trash", isDestructive: true, effect: .perform {})
        let state = PaletteActionsMenuState(itemID: "row-1", itemTitle: "Tab", commands: [open, delete], filter: "")
        menu.update(state, alternateID: nil)

        menu.layout()
        #expect(menuApplies == 1)

        menu.layout()
        menu.viewDidChangeEffectiveAppearance()
        #expect(menuApplies == 1)

        menu.update(state, alternateID: nil)
        menu.layout()
        #expect(menuApplies == 2)

        let row = PaletteMenuRow(command: open, keycaps: ["↩"], isSelected: true)
        row.frame = NSRect(x: 0, y: 0, width: 334, height: 36)
        var rowApplies = 0
        var rowLayouts = 0
        row.onApplyColors = { rowApplies += 1 }
        row.onLayoutRow = { rowLayouts += 1 }

        row.applyColors()
        row.applyColors()
        row.viewDidChangeEffectiveAppearance()
        #expect(rowApplies == 1)

        row.layout()
        row.layout()
        #expect(rowLayouts == 1)

        row.frame = NSRect(x: 0, y: 0, width: 360, height: 36)
        row.layout()
        #expect(rowLayouts == 2)
    }
}
