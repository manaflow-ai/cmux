public import AppKit
import CmuxNextCompat
public import CmuxNextDesign

extension BrowserToolbarButtonsView {
    /// Opens `menu` on cmux's glass (``GlassMenu``) under `button` (under More when the button is
    /// collapsed), trailing edges lined up, on the next run-loop turn so a CLI or palette caller
    /// returns first: the browser More menu. A second press while it is open closes it.
    ///
    /// The button draws pressed while the menu is open. When the menu closes, the window's first
    /// responder is the one it had at the open (the page), before a picked row runs and moves it on
    /// (Find in Page to its field).
    public func presentGlass(_ menu: NSMenu, from button: BrowserToolbarButton) {
        // The Zoom popover ends with Reset Zoom for All Sites.
        if button == .zoom, let resetAll = resetAllSitesZoomItem() {
            menu.addItem(.separator())
            menu.addItem(resetAll)
        }
        refresh()
        MainRunLoopBlock.perform { [weak self] in self?.openGlass(menu, from: button) }
    }

    /// The More menu's zoom row from `parts`, Zoom Out, Zoom In, Actual Size, and optionally Toggle Full
    /// Screen: Zoom, then `[ − ]`, this toolbar's page zoom (clickable to reset), `[ + ]`, a vertical
    /// divider, and `[ ⛶ ]` (or `[ ↺ ]` when no 4th item is given). Nil unless at least three items are provided.
    public func zoomRow(_ parts: [NSMenuItem]) -> NSMenuItem? {
        guard parts.count >= 3 else { return nil }
        let row = GlassMenuStepperItem(title: BrowserToolbarButton.zoomRowTitle, decrement: parts[0], increment: parts[1],
                                       reset: parts[2], trailingAction: parts.count > 3 ? parts[3] : nil) { [weak self] in
            "\(BrowserZoom.percent(self?.tab?.state.zoom ?? 1))%"
        }
        row.image = NSImage.menuSymbol("plus.magnifyingglass")
        row.identifier = NSUserInterfaceItemIdentifier("cmux.browser.more.zoom")
        return row
    }

    /// The Zoom popover's Reset Zoom for All Sites row: every site of every profile back to 100%
    /// (``SiteZoomLevels/resetAll()``), and a page showing one follows at once. Nil for a tab that keeps
    /// its own zoom (no zoom per site).
    func resetAllSitesZoomItem() -> NSMenuItem? {
        guard let levels = tab?.siteZoomLevels else { return nil }
        let target = ClosureMenuTarget { [weak levels] in levels?.resetAll() }
        let item = NSMenuItem(title: Strings.toolbarZoomResetAllSites, action: #selector(ClosureMenuTarget.run), keyEquivalent: "")
        (item.target, item.representedObject) = (target, target)
        item.image = NSImage.menuSymbol("arrow.counterclockwise")
        item.identifier = NSUserInterfaceItemIdentifier("cmux.browser.zoom.resetAllSites")
        return item
    }

    /// The glass More menu while it is open (``presentGlass(_:from:)``), else nil.
    public var shownGlassMenu: GlassMenu? { openGlassMenu?.isShown == true ? openGlassMenu : nil }

    /// ``presentGlass(_:from:)``'s open, at once (tests).
    func openGlass(_ menu: NSMenu, from button: BrowserToolbarButton) {
        let nextAnchor = anchor(for: button)
        var sharedAnchorSwitched = false
        if let open = openGlassMenu, open.isShown {
            let same = openGlassButton == button
            if !same, let oldButton = openGlassButton, let nextAnchor, anchor(for: oldButton) === nextAnchor {
                open.detachAnchorControl()
                sharedAnchorSwitched = true
            }
            open.close()
            if same { return }
        }
        guard let anchor = nextAnchor, let window = anchor.window else {
            if sharedAnchorSwitched, let pressed = nextAnchor as? any GlassMenuAnchorControl {
                pressed.pressTracker = nil
                pressed.isMenuOpen = false
            }
            return
        }
        let glass = GlassMenu(menu: menu)
        if button == .overflow || button == .zoom { glass.chromeStyle = .browserMore }
        let pressed = anchor as? any GlassMenuAnchorControl
        weak var focused = window.firstResponder
        glass.onCloseReason = { [weak self, weak window, weak glass] reason in
            if let self {
                if let glass, self.openGlassMenu === glass {
                    self.openGlassMenu = nil
                    self.openGlassButton = nil
                }
                let activeAnchor = self.openGlassButton.flatMap { self.anchor(for: $0) }
                if activeAnchor !== (pressed as AnyObject?) {
                    pressed?.pressTracker = nil
                    pressed?.isMenuOpen = false
                }
                guard self.openGlassMenu == nil else { return }
            } else {
                pressed?.pressTracker = nil
                pressed?.isMenuOpen = false
            }
            guard reason.restoresPriorFocus, let window, let focused, window.firstResponder !== focused else { return }
            if let key = NSApp.keyWindow, key !== window, key.parent !== window { return }
            if let view = focused as? NSView, view.window !== window { return }
            FocusRoute(.person, "the toolbar menu closed: back to the page it opened over").moveKeyboard(in: window, to: focused)
        }
        guard showGlassMenu(glass, anchor) else {
            if sharedAnchorSwitched {
                pressed?.pressTracker = nil
                pressed?.isMenuOpen = false
            }
            return
        }
        pressed?.isMenuOpen = true
        // Opened by a press still held: its drag and its release pick a row, as on an NSMenu.
        if let pressed, pressed.holdsPress { pressed.pressTracker = { [weak glass] in glass?.trackPress($0) } }
        openGlassMenu = glass
        openGlassButton = button
    }
}
