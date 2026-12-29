import AppKit
@testable import CmuxNextPalette
import Testing

/// Verifies ``PaletteFooterView`` hoisted hint attributes and guarded layout plus
/// ``PaletteActionsMenuView`` layout stability across repeated passes.
@MainActor @Suite struct PaletteFooterAndActionsFastPathTests {
    @Test func footerHintTextBuildsExpectedStringAndLayoutStaysStable() {
        let hints = [PaletteFooterHint(prefix: "@", title: "Tabs"), PaletteFooterHint(prefix: "#", title: "Workspaces")]
        let text = PaletteFooterView.hintText(hints)
        #expect(text.string == "@ Tabs # Workspaces")

        let footer = PaletteFooterView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        footer.layout()
        let firstFrames = footer.subviews.map(\.frame)
        footer.layout()
        #expect(footer.subviews.map(\.frame) == firstFrames)
    }

    @Test func actionsMenuKeepsStableFramesAcrossRepeatedLayout() {
        let menu = PaletteActionsMenuView(frame: NSRect(x: 0, y: 0, width: 350, height: 220))
        menu.layout()
        let firstFrames = menu.subviews.map(\.frame)
        menu.layout()
        #expect(menu.subviews.map(\.frame) == firstFrames)
    }
}
