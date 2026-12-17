import AppKit
import CmuxNextDesign

/// Back/forward menus: right-click or long-press the Back or
/// Forward button for the tab's entries, nearest first (plans/cmux-next/
/// history.md 4.1). Only for tabs whose engine lists its entries
/// (`BrowserBackForwardListing`). Reload has its own menu (`BrowserReloadMenu`).
/// Both are standard macOS menus in the toolbar's light or dark look (`NSMenu.themeRows(in:)`).
/// A row runs the palette's Go Back or Forward to… (`browser.goToHistoryEntry`) through the tab's
/// host (`BrowserTabIntent.goToHistoryEntry`).
extension BrowserChromeView {
    static let backForwardMenuLimit = 16

    /// Targets the Back and Forward buttons at this view and gives them
    /// their entry menus.
    func installBackForwardMenus() {
        backButton.target = self
        forwardButton.target = self
        backButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: false) }
        forwardButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: true) }
        // A middle click on Back or Forward opens that entry in a new tab, as in Chrome.
        backButton.onMiddleClick = { [weak self] event in _ = self?.openHistoryEntryInNewTab(offset: -1, flags: event.modifierFlags, button: 2) }
        forwardButton.onMiddleClick = { [weak self] event in _ = self?.openHistoryEntryInNewTab(offset: 1, flags: event.modifierFlags, button: 2) }
        reloadButton.menuProvider = { [weak self] in self?.reloadMenu() }
    }

    private func reloadMenu() -> NSMenu {
        let hardReload: (@MainActor () -> Void)?
        if let bypassing = tab as? any BrowserCacheBypassingReload {
            hardReload = { [weak self] in
                self?.addressBar.revert()
                bypassing.reloadBypassingCache()
            }
        } else {
            hardReload = nil
        }
        return BrowserReloadMenu.make(reload: { [weak self] in
            self?.addressBar.revert()
            self?.tab.reload()
        }, hardReload: hardReload, in: themeScope.fullStrength)
    }

    func backForwardMenu(forward: Bool) -> NSMenu? {
        guard let listing = tab as? any BrowserBackForwardListing, let list = listing.navigationList() else { return nil }
        return backForwardMenu(Array((forward ? list.forward : list.back).prefix(Self.backForwardMenuLimit)))
    }

    /// One row per entry (its title, else its address) with a page glyph, going that many entries
    /// away; nil without entries.
    func backForwardMenu(_ entries: [(offset: Int, entry: BrowserNavigationEntry)]) -> NSMenu? {
        guard !entries.isEmpty else { return nil }
        let menu = NSMenu()
        for (offset, entry) in entries {
            let item = NSMenuItem(title: entry.menuTitle, action: #selector(goToBackForwardEntry(_:)), keyEquivalent: "")
            item.target = self
            item.tag = offset
            item.toolTip = entry.url?.absoluteString
            item.image = NSImage.menuSymbol("globe")
            menu.addItem(item)
        }
        // A middle click on a row opens its entry in a new tab, as in Chrome; AppKit runs rows on left
        // and right clicks only (MenuMiddleClickWatcher).
        MenuMiddleClickWatcher.attach(to: menu) { [weak self] item, flags in
            _ = self?.openHistoryEntryInNewTab(offset: item.tag, flags: flags, button: 2)
        }
        return menu.themeRows(in: themeScope.fullStrength)
    }

    /// The row's entry through the tab's host, which runs it as the palette does; a tab with no host
    /// goes there itself.
    @objc func goToBackForwardEntry(_ sender: NSMenuItem) {
        if MenuMiddleClickWatcher.middleClickRan(in: sender.menu) { return }
        if openHistoryEntryInNewTab(offset: sender.tag, event: NSApp.currentEvent) { return }
        addressBar.revert()
        if let delegate = tab.delegate { return delegate.browserTab(tab, didRequest: .goToHistoryEntry(offset: sender.tag)) }
        (tab as? any BrowserBackForwardListing)?.goToEntry(offset: sender.tag)
    }
}

extension BrowserChromeView {
    /// A Cmd-click, Cmd-Shift-click or middle click on Back, Forward or a row of their menus opens
    /// that entry (`offset` from the current one) in a new tab through the tab's host, as Chrome does
    /// (`BrowserHistoryEntryClick`, the person's `browser.links.*`). False when the click goes to the entry in
    /// the tab itself: a plain click, a key, no host, or a tab that cannot list its entries.
    func openHistoryEntryInNewTab(offset: Int, event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .leftMouseUp: return openHistoryEntryInNewTab(offset: offset, flags: event.modifierFlags, button: 0)
        case .otherMouseDown, .otherMouseUp: return openHistoryEntryInNewTab(offset: offset, flags: event.modifierFlags, button: event.buttonNumber)
        default: return false
        }
    }

    func openHistoryEntryInNewTab(offset: Int, flags: NSEvent.ModifierFlags, button: Int) -> Bool {
        guard button == 2 || flags.contains(.command) else { return false }
        guard let disposition = BrowserHistoryEntryClick.newTab(flags: flags, button: button, mapping: BrowserHistoryEntryClick.mapping(of: tab)),
              let delegate = tab.delegate,
              let list = (tab as? any BrowserBackForwardListing)?.navigationList(),
              let url = (offset < 0 ? list.back : list.forward).first(where: { $0.offset == offset })?.entry.url else { return false }
        delegate.browserTab(tab, didRequest: .openURL(url, disposition))
        return true
    }
}

extension BrowserNavigationEntry {
    /// The entry's name in the Back and Forward menus and the palette's list: its title, else its address.
    public var menuTitle: String {
        title.flatMap { $0.isEmpty ? nil : $0 } ?? url?.absoluteString ?? ""
    }
}
