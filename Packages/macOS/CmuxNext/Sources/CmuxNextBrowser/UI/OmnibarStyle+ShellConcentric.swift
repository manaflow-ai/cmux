import AppKit
import CmuxNextDesign

/// Concentric geometry for browser toolbar buttons sitting inside a Shell or Connected Tab Sheet card.
/// Places the leading navigation arrows at the same distance from the card's leading edge as from its
/// top edge, and matches each toolbar button's hover/active corner radius to `cardRadius - inset`.
extension OmnibarStyle {
    /// Equal top and leading inset from the rounded card edge to the toolbar buttons in Separate mode.
    static func shellToolbarButtonInset(scale: CGFloat) -> CGFloat {
        let top = toolbarTopPadding(scale: scale) + max(0, (rowContentHeight(scale: scale) - buttonSize(scale: scale)) / 2)
        return onPixels(top, scale: scale)
    }

    /// Leading inset of Back, Forward, and Reload in their own toolbar row: equal to the top inset inside
    /// Shell and Connected Tab Sheet cards so the Back arrow sits concentric with the 11 pt card corner;
    /// Flat keeps first-tab icon alignment (`toolbarInset`).
    static func navigationLeadingInset(scale: CGFloat) -> CGFloat {
        CornerFlush.isShellActive ? shellToolbarButtonInset(scale: scale) : toolbarInset
    }

    /// Corner radius for a browser toolbar button: concentric with the Shell / Connected Tab Sheet card
    /// (`cardRadius - inset`) when in its own toolbar row, otherwise the proportional button radius.
    static func toolbarButtonCornerRadius(for view: NSView, isToolbar: Bool, side: CGFloat) -> CGFloat {
        let shell = CornerFlush.isShellActive
        let layout = TabLayoutStyle.current
        _ = OmnibarPlacement.current
        guard isToolbar, shell, !BrowserTabRowField.isInTabRow(view) else {
            return Metrics.buttonCornerRadius(proportionalTo: side)
        }
        let outer = layout.cardCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
        let inset = shellToolbarButtonInset(scale: scale(of: view))
        return min(max(Metrics.scale(4), outer - inset), side / 2)
    }

    /// Updates toolbar button corner radii after a toolbar row moves into or out of the tab row.
    static func refreshToolbarButtonCorners(in chrome: BrowserChromeView) {
        let scale = scale(of: chrome)
        let side = buttonSize(scale: scale)
        for button in [chrome.backButton, chrome.forwardButton, chrome.reloadButton] {
            button.layer?.cornerRadius = toolbarButtonCornerRadius(for: button, isToolbar: true, side: side)
        }
        for view in chrome.extensionSlot.arrangedSubviews + chrome.toolbarButtons.arrangedSubviews {
            view.layer?.cornerRadius = toolbarButtonCornerRadius(for: view, isToolbar: true, side: side)
        }
    }
}
