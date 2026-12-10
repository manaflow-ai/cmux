import AppKit
import CmuxNextDesign

/// Concentric geometry and Divided Bare hierarchy tokens for browser toolbars inside Shell and
/// Connected Tab Sheet cards (Separate omnibar row). Keeps Flat and Compact tab-row untouched.
extension OmnibarStyle {
    /// True when the toolbar sits in its own bare row inside a Shell or Connected Tab Sheet card.
    static func isDividedBare(in view: NSView) -> Bool {
        let shell = CornerFlush.isShellActive
        _ = OmnibarPlacement.current
        return shell && !BrowserTabRowField.isInTabRow(view)
    }

    /// True when `chrome` draws its omnibar in its own bare row inside a Shell or Connected Tab Sheet card.
    static func isDividedBare(chrome: BrowserChromeView) -> Bool {
        let shell = CornerFlush.isShellActive
        _ = OmnibarPlacement.current
        return shell && !chrome.hosted.rowField.inRow
    }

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

    /// Gap between toolbar zones (navigation | address bar | extensions): 12 pt in Divided Bare so the
    /// centered 1 px hairline divider has clean breathing room on both sides; `barMargin` elsewhere.
    static func toolbarZoneMargin(for chrome: BrowserChromeView, scale: CGFloat) -> CGFloat {
        isDividedBare(chrome: chrome) ? onPixels(Metrics.scale(12), scale: scale) : barMargin(scale: scale)
    }

    /// Quiet secondary icon tint (54% of primary ink) for Divided Bare so the URL domain leads.
    static func dividedBareIconInk() -> NSColor { // theme-scoped
        Palette.textPrimary.withAlphaComponent(Palette.textPrimary.alphaComponent * 0.54)
    }

    /// Toolbar icon rest tint: muted on New Tab, 54% quiet ink in Divided Bare, crisp `iconInk` elsewhere.
    static func toolbarIconRestTint(for view: NSView, isNewTab: Bool) -> NSColor { // theme-scoped
        if isNewTab { return newTabMutedInk }
        return isDividedBare(in: view) ? dividedBareIconInk() : iconInk
    }

    /// Disabled toolbar button alpha: balanced below 54% quiet ink in Divided Bare.
    static func toolbarDisabledIconAlpha(for view: NSView, isNewTab: Bool, isReload: Bool) -> CGFloat {
        if !isNewTab && isDividedBare(in: view) { return 0.48 }
        return toolbarDisabledAlpha(isNewTab: isNewTab, isReload: isReload)
    }

    /// In-bar icon rest tint (site-info chip, star, annotate, egress): 54% in Divided Bare, `iconInk` elsewhere.
    static func inBarIconInk(for view: NSView) -> NSColor { // theme-scoped
        isDividedBare(in: view) ? dividedBareIconInk() : iconInk
    }

    /// Dimmed URL path ink (50% of primary text) in Divided Bare so the host domain clearly leads.
    static func urlPathColor(for view: NSView, default fallback: NSColor) -> NSColor { // theme-scoped
        guard isDividedBare(in: view) else { return fallback }
        return Palette.textPrimary.withAlphaComponent(Palette.textPrimary.alphaComponent * 0.50)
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

    /// Updates toolbar button corner radii, icon tints, and quiet icons after row placement or chrome style changes.
    static func refreshToolbarButtonCorners(in chrome: BrowserChromeView) {
        let scale = scale(of: chrome)
        let side = buttonSize(scale: scale)
        for button in [chrome.backButton, chrome.forwardButton, chrome.reloadButton] {
            button.layer?.cornerRadius = toolbarButtonCornerRadius(for: button, isToolbar: true, side: side)
            button.updateFill()
        }
        for view in chrome.extensionSlot.arrangedSubviews + chrome.toolbarButtons.arrangedSubviews {
            view.layer?.cornerRadius = toolbarButtonCornerRadius(for: view, isToolbar: true, side: side)
            (view as? ChromeIconButton)?.updateFill()
        }
        chrome.addressBar.updateQuietIcons(fade: nil)
    }
}
