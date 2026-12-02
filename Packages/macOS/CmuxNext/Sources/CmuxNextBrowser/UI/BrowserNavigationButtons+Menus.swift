import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Back/forward menus: right-click or long-press the Back or Forward button for the tab's entries, nearest first,
/// laid out as Chrome 156's `BackForwardMenuModel` (``BackForwardMenuRows``): the entries, a separator and the chapter
/// stops when the menu is full, then a separator and Show full history. Each entry row shows its page's favicon (a
/// page glyph until it loads). Only for tabs whose engine lists its entries (`BrowserBackForwardListing`). Reload has
/// its own menu (`BrowserReloadMenu`), only while DevTools is open, as Chrome's. All are standard macOS menus in the
/// toolbar's light or dark look (`NSMenu.themeRows(in:)`). A row runs the palette's Go Back or Forward to…
/// (`browser.goToHistoryEntry`) through the tab's host (`BrowserTabIntent.goToHistoryEntry`); a Command-click or
/// Shift-click row opens its page in a new tab or window, as Chrome's rows take the click's disposition.
extension BrowserNavigationButtons {
    /// Chrome's Reload menu (`ReloadButton::ShouldShowMenu`): only while the tab's DevTools are open and the button
    /// shows Reload.
    func reloadMenu() -> NSMenu? {
        guard let tab, let scope = chromeScope, isDevToolsAttached, reloadMode.visible == .reload else { return nil }
        return BrowserReloadMenu.make(for: tab, in: scope)
    }

    func backForwardMenu(forward: Bool) -> NSMenu? {
        guard let listing = tab as? any BrowserBackForwardListing, let list = listing.navigationList() else { return nil }
        return backForwardMenu(BackForwardMenuRows(list, forward: forward))
    }

    /// The menu of `rows`: the entries, a separator and the chapter stops, then a separator and Show full history;
    /// nil without entries.
    func backForwardMenu(_ rows: BackForwardMenuRows) -> NSMenu? {
        guard !rows.history.isEmpty, let scope = chromeScope else { return nil }
        let menu = NSMenu()
        for (offset, entry) in rows.history { menu.addItem(item(offset: offset, entry: entry)) }
        if !rows.chapters.isEmpty {
            menu.addItem(.separator())
            for (offset, entry) in rows.chapters { menu.addItem(item(offset: offset, entry: entry)) }
        }
        menu.addItem(.separator())
        let history = NSMenuItem(title: Strings.showFullHistory, action: #selector(showFullHistory(_:)), keyEquivalent: "")
        history.target = self
        history.image = NSImage.icon(.history, size: BrowserContextMenuImages.side)
        menu.addItem(history)
        return menu.themeRows(in: scope)
    }

    /// One entry row: its title (else its address), a page glyph that its favicon replaces once loaded.
    private func item(offset: Int, entry: BrowserNavigationEntry) -> NSMenuItem {
        let item = NSMenuItem(title: entry.menuTitle, action: #selector(goToEntry(_:)), keyEquivalent: "")
        item.target = self
        item.tag = offset
        item.representedObject = entry.url
        item.image = NSImage.menuSymbol("globe")
        if let url = entry.url, let source = rowFavicon {
            // task-owner: this menu row; it ends with the lookup and drops the image when the row is gone.
            Task { @MainActor [weak item] in
                guard let image = await source(url), let item else { return }
                // The themed menu's icon box, as `themeRows(in:)` fits the first image.
                item.image = image.fittedToMenuIconBox()
            }
        }
        return item
    }

    /// The row's entry through the tab's host, which runs it as the palette does; a tab with no host
    /// goes there itself. A Command- or Shift-click opens the entry's page in a new tab or window instead.
    @objc func goToEntry(_ sender: NSMenuItem) {
        guard let tab else { return }
        if let event = NSApp.currentEvent,
           let disposition = BrowserNewTabDisposition.toolbarClick(middle: event.type == .otherMouseUp, modifiers: event.modifierFlags),
           let url = sender.representedObject as? URL {
            tab.delegate?.browserTab(tab, didRequest: .openURL(url, disposition))
            return
        }
        if let delegate = tab.delegate { return delegate.browserTab(tab, didRequest: .goToHistoryEntry(offset: sender.tag)) }
        (tab as? any BrowserBackForwardListing)?.goToEntry(offset: sender.tag)
    }

    /// Show full history: the host opens the history page (the palette's Show Browser History).
    @objc func showFullHistory(_ sender: NSMenuItem) {
        guard let tab else { return }
        tab.delegate?.browserTab(tab, didRequest: .showHistory)
    }
}
