import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// Composer Add project ("Search sources" and its sub-pages such as "GitHub" / "Search repositories")
/// stays anchored directly above the composer's folder pill instead of jumping to the top-centered
/// command-palette slot (cmux#77375).
@MainActor @Suite(.closesItsWindows)
struct PaletteAnchoredPlacementTests {
    @Test func anchoredFramePlacesCardDirectlyAboveControlWithoutGap() {
        let visible = NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let pane = NSRect(x: 200, y: 0, width: 1200, height: 960)
        let control = NSRect(x: 340, y: 120, width: 120, height: 24)
        let shadow: CGFloat = 24
        let size = CGSize(width: 750 + 2 * shadow, height: 475 + 2 * shadow)

        let frame = PaletteController.anchoredFrame(
            control: control,
            pane: pane,
            visible: visible,
            size: size,
            side: .above,
            gap: 6,
            shadowMargin: shadow
        )

        // Visible card bottom sits directly `gap` points above `control.maxY`, aligned to `control.minX`.
        #expect(frame.minY + shadow == control.maxY + 6)
        #expect(frame.minX + shadow == control.minX)
        #expect(frame.size == size)
    }

    @Test func anchoredFramePlacesCardDirectlyBelowControlAndClampsToPaneAndScreen() {
        let visible = NSRect(x: 0, y: 0, width: 1400, height: 900)
        let pane = NSRect(x: 200, y: 0, width: 1000, height: 900)
        // Control near the right edge of the pane: card shifts left to stay within `pane`.
        let control = NSRect(x: 900, y: 800, width: 120, height: 24)
        let shadow: CGFloat = 24
        let cardWidth: CGFloat = 750
        let size = CGSize(width: cardWidth + 2 * shadow, height: 475 + 2 * shadow)

        let frame = PaletteController.anchoredFrame(
            control: control,
            pane: pane,
            visible: visible,
            size: size,
            side: .below,
            gap: 6,
            shadowMargin: shadow
        )

        #expect(frame.maxY - shadow == control.minY - 6)
        #expect(frame.maxX - shadow == pane.maxX)
        #expect(frame.minX >= visible.minX)
        #expect(frame.maxX <= visible.maxX)
        #expect(frame.minY >= visible.minY)
        #expect(frame.maxY <= visible.maxY)
    }

    @Test(.enabled(if: !NSScreen.screens.isEmpty))
    func anchoredPaletteStaysAboveComposerAcrossSubPagesAndResetsForCommandPalette() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let visible = screen.visibleFrame
        let windowHeight = min(900, visible.height)
        let windowWidth = min(1100, visible.width)
        let windowRect = NSRect(
            x: visible.minX + (visible.width - windowWidth) / 2,
            y: visible.minY,
            width: windowWidth,
            height: windowHeight
        )
        let window = NSWindow(contentRect: windowRect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let pane = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        window.contentView = pane

        // Folder pill near the bottom of the pane, above the composer text input.
        let controlInView = CGRect(x: 120, y: 110, width: 110, height: 24)
        let placement = PaletteAnchorPlacement(rectInView: controlInView, side: .above, gap: 6)

        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        defer { palette.closeForTest() }

        let sourcesPage = PalettePageSpec(
            id: "projectPalette.add",
            title: "Add project",
            placeholder: "Search sources",
            symbol: "folder.badge.plus",
            providers: [],
            scope: .root
        )
        palette.show(page: sourcesPage, relativeTo: window, anchor: pane, placement: placement)

        let initialFrame = try #require(palette.visiblePanel?.frame)
        let controlOnScreen = window.convertToScreen(pane.convert(controlInView, to: nil))
        let expectedCardBottom = controlOnScreen.maxY + placement.gap
        let maxUnclampedCardBottom = visible.maxY - (initialFrame.height - 2 * PaletteLayout.shadowMargin) - PaletteLayout.shadowMargin
        if expectedCardBottom <= maxUnclampedCardBottom {
            #expect(abs((initialFrame.minY + PaletteLayout.shadowMargin) - expectedCardBottom) <= 1)
        }

        // Transitioning to a sub-page ("GitHub" / "Search repositories") keeps the exact same frame without jumping.
        let githubPage = PalettePageSpec(
            id: "projectPalette.github",
            title: "GitHub",
            placeholder: "Search repositories",
            symbol: "brand:github",
            providers: []
        )
        palette.model.push(githubPage)
        let subPageFrame = try #require(palette.visiblePanel?.frame)
        #expect(subPageFrame == initialFrame)

        // Opening the standard command palette afterwards clears the control anchor and restores top-centered placement.
        palette.hide()
        palette.show(.commands, relativeTo: window)
        let commandFrame = try #require(palette.visiblePanel?.frame)
        let expectedTop = PaletteLayout.cardTop(
            in: window.frame.height,
            card: commandFrame.height - 2 * PaletteLayout.shadowMargin
        )
        let expectedCommandY = min(
            max(window.frame.maxY - expectedTop - commandFrame.height + PaletteLayout.shadowMargin, visible.minY),
            visible.maxY - commandFrame.height
        )
        #expect(abs(commandFrame.minY - expectedCommandY) <= 1)
    }
}
