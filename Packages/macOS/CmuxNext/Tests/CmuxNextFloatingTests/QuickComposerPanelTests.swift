import AppKit
@testable import CmuxNextFloating
import Testing

/// Start Agent from Any App summons the Quick Composer over the frontmost app without activating
/// or unhiding cmux. With cmux hidden (⌘H, Hide Others), a window that hides with its app would stay
/// hidden; the panel doesn't, so it shows without bringing back every main window.
@MainActor @Suite struct QuickComposerPanelTests {
    @Test func theQuickComposerShowsWhileCmuxIsHidden() {
        let panel = QuickComposerPanel()
        #expect(!panel.canHide)
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
    }

    @Test func theQuickComposerIsCenteredOnScreenAndCompact() {
        let visible = CGRect(x: 0, y: 25, width: 1512, height: 919)
        let placed = QuickComposerPanel.placement(size: QuickComposerPanel.size, in: visible)
        #expect(placed.size == CGSize(width: 680, height: 176))
        #expect(abs(placed.midX - visible.midX) <= 1)
        #expect(abs(placed.midY - visible.midY) <= 1)

        // Small screen: clamped inside visible without overflowing.
        let small = CGRect(x: 100, y: 50, width: 500, height: 140)
        let clamped = QuickComposerPanel.placement(size: QuickComposerPanel.size, in: small)
        #expect(clamped == small)
    }
}
