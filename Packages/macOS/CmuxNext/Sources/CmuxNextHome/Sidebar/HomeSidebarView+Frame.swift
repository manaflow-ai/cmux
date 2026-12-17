import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// Debug Settings > Home > Chief frame (Aziz 2026-12-17, a design prototype): the list in each frame.
/// Messages and Focus keep the floating panel; Toolbar and Rail make it a flush column, edge to edge,
/// one tone step off the window with a hairline against the chat (Rail at the avatar-only width, never
/// folded, `HomeSidebarSplitView`); Canvas keeps the inset panel as an opaque card (the Elevated look)
/// on the page's tone, as the chat is (`HomeChatColumnView`).
extension HomeSidebarView {
    var frameChoice: HomeFrameChoice { HomeTunables.frame.value }

    /// Whether the list fills its column edge to edge (Toolbar, Rail).
    var listIsFlush: Bool { frameChoice == .toolbar || frameChoice == .rail }

    /// The panel's inset from the column's left, bottom and top edges.
    var frameInsets: (left: CGFloat, bottom: CGFloat, top: CGFloat) {
        listIsFlush ? (0, 0, 0) : (Self.panelInset, Self.panelInset, panelTopInset)
    }

    /// Repaints the panel for the frame, after the Chief surfaces look painted it (`applyColors`).
    func applyFrameListStyle() { // theme-scoped
        guard let layer = panel.layer else { return }
        let flush = listIsFlush
        let dark = themeTokens.isDark
        let base = performWithTheme { Palette.windowBackground }.withAlphaComponent(1)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        frameEdge.isHidden = !flush
        frameEdge.layer?.backgroundColor = HomeFrameColors.edge(base, dark: dark).cgColor
        panelShadow.isHidden = flush
        layer.cornerRadius = flush ? 0 : Self.panelCornerRadius // concentric-allow: Messages' sidebar panel radius, measured; it holds rows, not a button row
        // The column under a card is the page's tone in Canvas (the chat column draws the same).
        let fill = performWithTheme { Palette.fill(for: .home, default: Palette.paneFill) }
        self.layer?.backgroundColor = frameChoice == .canvas ? HomeFrameColors.canvas(base, dark: dark).cgColor : fill.cgColor
        guard flush else { return }
        wash.isHidden = true
        rim.isHidden = true
        layer.borderWidth = 0
        let step: CGFloat = frameChoice == .rail ? (dark ? 0.06 : 0.04) : (dark ? 0.035 : 0.025)
        layer.backgroundColor = (base.blended(withFraction: step, of: dark ? .white : .black) ?? base).cgColor
    }
}
