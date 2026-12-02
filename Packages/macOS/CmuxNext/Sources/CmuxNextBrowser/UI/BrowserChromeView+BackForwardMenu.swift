import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Back/forward menus: right-click or long-press the Back or Forward button for the tab's entries, nearest first,
/// laid out as Chrome 156's `BackForwardMenuModel`: at most 12 entries; when all 12 show and the list goes on, a
/// separator and up to 5 "chapter stops" (the next entry on each other site further away); then a separator and
/// Show Full History. Each entry row shows its page's favicon (a page glyph until it loads). Only for tabs whose engine
/// lists its entries (`BrowserBackForwardListing`). Reload has its own menu (`BrowserReloadMenu`), only while DevTools
/// is open, as Chrome's. All are standard macOS menus in the toolbar's light or dark look (`NSMenu.themeRows(in:)`).
/// A row runs the palette's Go Back or Forward to… (`browser.goToHistoryEntry`) through the tab's host
/// (`BrowserTabIntent.goToHistoryEntry`); a Command-click or Shift-click row opens its page in a new tab or window, as
/// Chrome's rows take the click's disposition.
extension BrowserChromeView {
    /// Chrome's `BackForwardMenuModel::kMaxHistoryItems`.
    static let backForwardMenuLimit = 12
    /// Chrome's `BackForwardMenuModel::kMaxChapterStops`.
    static let backForwardChapterStops = 5

    /// Gives the Back, Forward and Reload buttons their menus.
    func installBackForwardMenus() {
        backButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: false) }
        forwardButton.menuProvider = { [weak self] in self?.backForwardMenu(forward: true) }
        reloadButton.menuProvider = { [weak self] in self?.reloadMenu() }
    }

    /// Chrome's Reload menu (`ReloadButton::ShouldShowMenu`): only while the tab's DevTools are open and the button
    /// shows Reload.
    func reloadMenu() -> NSMenu? {
        guard isDevToolsAttached, reloadMode.visible == .reload else { return nil }
        return BrowserReloadMenu.make(for: tab, in: themeScope.fullStrength)
    }

    func backForwardMenu(forward: Bool) -> NSMenu? {
        guard let listing = tab as? any BrowserBackForwardListing, let list = listing.navigationList() else { return nil }
        return backForwardMenu(Self.backForwardRows(list, forward: forward))
    }

    /// The rows Chrome's model gives `list` in one direction: the nearest entries, then (only when those fill the
    /// menu) the chapter stops. Offsets count from the current entry (negative: back).
    nonisolated static func backForwardRows(_ list: BrowserNavigationList, forward: Bool,
                                            sameSite: (URL?, URL?) -> Bool = BrowserChromeView.sameSite)
        -> (history: [(offset: Int, entry: BrowserNavigationEntry)], chapters: [(offset: Int, entry: BrowserNavigationEntry)]) {
        let history = Array((forward ? list.forward : list.back).prefix(backForwardMenuLimit))
        guard history.count == backForwardMenuLimit else { return (history, []) }
        var chapters: [(offset: Int, entry: BrowserNavigationEntry)] = []
        var index = list.current + (forward ? backForwardMenuLimit : -backForwardMenuLimit)
        while chapters.count < backForwardChapterStops,
              let stop = nextChapterStop(in: list.entries, from: index, forward: forward, sameSite: sameSite) {
            chapters.append((offset: stop - list.current, entry: list.entries[stop]))
            index = stop
        }
        return (history, chapters)
    }

    /// Chrome's `GetIndexOfNextChapterStop`: back, the nearest earlier entry on another site than `start`'s; forward,
    /// the last entry of the run of the site of the entry after `start`.
    nonisolated private static func nextChapterStop(in entries: [BrowserNavigationEntry], from start: Int, forward: Bool,
                                                    sameSite: (URL?, URL?) -> Bool) -> Int? {
        let start = forward ? start + 1 : start
        guard entries.indices.contains(start) else { return nil }
        let url = entries[start].url
        if forward {
            var index = start + 1
            while index < entries.count {
                if !sameSite(url, entries[index].url) { return index - 1 }
                index += 1
            }
            return entries.count - 1
        }
        var index = start
        while index > 0 {
            if !sameSite(url, entries[index - 1].url) { return index - 1 }
            index -= 1
        }
        return nil
    }

    /// The bundled public suffix list, read the first time a full menu looks for chapter stops.
    nonisolated private static let publicSuffixes = PublicSuffixList.bundled()

    /// Chrome's `SameDomainOrHost`: the same registrable domain, else the same host.
    nonisolated static func sameSite(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let left = lhs?.host()?.lowercased(), let right = rhs?.host()?.lowercased() else { return lhs?.host() == rhs?.host() }
        if left == right { return true }
        guard let list = publicSuffixes, let site = list.registrableDomain(of: left) else { return false }
        return site == list.registrableDomain(of: right)
    }

    /// The menu of `rows`: the entries, a separator and the chapter stops, then a separator and Show Full History;
    /// nil without entries.
    func backForwardMenu(_ rows: (history: [(offset: Int, entry: BrowserNavigationEntry)],
                                  chapters: [(offset: Int, entry: BrowserNavigationEntry)])) -> NSMenu? {
        guard !rows.history.isEmpty else { return nil }
        let menu = NSMenu()
        for (offset, entry) in rows.history { menu.addItem(backForwardItem(offset: offset, entry: entry)) }
        if !rows.chapters.isEmpty {
            menu.addItem(.separator())
            for (offset, entry) in rows.chapters { menu.addItem(backForwardItem(offset: offset, entry: entry)) }
        }
        menu.addItem(.separator())
        let history = NSMenuItem(title: Strings.showFullHistory, action: #selector(showFullHistory(_:)), keyEquivalent: "")
        history.target = self
        history.image = NSImage.icon(.history, size: BrowserContextMenuImages.side)
        menu.addItem(history)
        return menu.themeRows(in: themeScope.fullStrength)
    }

    /// One entry row: its title (else its address), a page glyph that its favicon replaces once loaded.
    private func backForwardItem(offset: Int, entry: BrowserNavigationEntry) -> NSMenuItem {
        let item = NSMenuItem(title: entry.menuTitle, action: #selector(goToBackForwardEntry(_:)), keyEquivalent: "")
        item.target = self
        item.tag = offset
        item.representedObject = entry.url
        item.image = NSImage.menuSymbol("globe")
        if let url = entry.url, let source = addressBar.rowFavicon {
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
    @objc func goToBackForwardEntry(_ sender: NSMenuItem) {
        if let event = NSApp.currentEvent,
           let disposition = BrowserNewTabDisposition.toolbarClick(middle: event.type == .otherMouseUp, modifiers: event.modifierFlags),
           let url = sender.representedObject as? URL {
            tab.delegate?.browserTab(tab, didRequest: .openURL(url, disposition))
            return
        }
        if let delegate = tab.delegate { return delegate.browserTab(tab, didRequest: .goToHistoryEntry(offset: sender.tag)) }
        (tab as? any BrowserBackForwardListing)?.goToEntry(offset: sender.tag)
    }

    /// Show Full History: the host opens the history page (the palette's Show Browser History).
    @objc func showFullHistory(_ sender: NSMenuItem) {
        tab.delegate?.browserTab(tab, didRequest: .showHistory)
    }
}

extension BrowserNavigationEntry {
    /// The entry's name in the Back and Forward menus and the palette's list: its title, else its address.
    public var menuTitle: String {
        title.flatMap { $0.isEmpty ? nil : $0 } ?? url?.absoluteString ?? ""
    }
}
