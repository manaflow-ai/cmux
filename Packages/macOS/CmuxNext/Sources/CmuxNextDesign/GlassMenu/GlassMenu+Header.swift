import AppKit

/// A drawn menu's header (the name, colors and search box of the sidebar's workspace and group menus,
/// ``GlassMenuHeaderView``) and the search it offers: the rows filtered by what is typed, every submenu's
/// rows included, a Rename row first where the name box also searches.
extension GlassMenu {
    /// Takes the menu's own name-and-colors item (``MenuIdentityHeaderView``, made for `NSMenu`) as the header.
    func installHeader() {
        guard header == nil, let source = menu.items.first(where: { !$0.isHidden })?.view as? MenuIdentityHeaderView,
              source.field != nil || source.strip != nil else { return }
        let header = GlassMenuHeaderView(source: source, variant: MenuHeaderField.active)
        header.onQuery = { [weak self] query, renames in self?.filter(query, renames: renames) }
        header.onSubmit = { [weak self] in
            guard let self, let index = self.list.highlightedIndex else { return false }
            self.pick(index)
            return true
        }
        header.onArrow = { [weak self] event in
            guard let self else { return }
            self.panel.makeFirstResponder(self.list)
            self.list.keyDown(with: event)
        }
        header.onClose = { [weak self] in self?.close() }
        header.onResize = { [weak self] in self?.resizeCard() }
        surface.contentView.addSubview(header)
        self.header = header
    }

    /// The card's size: the rows' and, over them, the header's (at least its own width).
    func cardSize() -> CGSize {
        let rows = list.fittingMenuSize()
        guard let header else { return rows }
        return CGSize(width: max(rows.width, 260), height: rows.height + header.fittingHeight)
    }

    /// The header at the card's top, the rows under it.
    func layoutCard() {
        let bounds = surface.contentView.bounds
        let headerHeight = min(header?.fittingHeight ?? 0, bounds.height)
        let flipped = surface.contentView.isFlipped
        header?.frame = NSRect(x: 0, y: flipped ? 0 : bounds.height - headerHeight, width: bounds.width, height: headerHeight)
        list.frame = NSRect(x: 0, y: flipped ? headerHeight : 0, width: bounds.width, height: bounds.height - headerHeight)
        list.needsLayout = true
    }

    /// The card grows or shrinks to its rows, its top edge where it is (a search keeps the box under the pointer),
    /// never narrower than it opened and never past the screen's edges (the rows scroll, as ``NativePopupHost`` fits them).
    func resizeCard() {
        guard host.isShown else { return }
        var card = host.cardFrame
        let size = cardSize()
        let top = card.maxY
        card.size = CGSize(width: max(card.width, size.width), height: size.height)
        card.origin.y = top - size.height
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            card.size.width = min(card.width, visible.width)
            card.origin.x = min(max(card.minX, visible.minX), visible.maxX - card.width)
            if card.minY < visible.minY {
                card.origin.y = visible.minY
                card.size.height = top - visible.minY
            }
        }
        panel.setFrame(PopupStyle.standard.windowFrame(forCard: card), display: true)
        surface.layoutSubtreeIfNeeded()
        layoutCard()
    }

    /// ⌘F: the header's search takes the keys. True when the menu has one.
    func headerKey(_ event: NSEvent) -> Bool {
        guard let header, event.modifierFlags.intersection([.command, .control, .option]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "f" else { return false }
        return header.beginSearch()
    }

    // MARK: Search

    /// Shows the rows matching `query` (every row again when it is empty); `renames` puts "Rename to …" first.
    func filter(_ query: String, renames: Bool) {
        closeChild()
        if query.isEmpty {
            list.load(baseRows)
        } else {
            list.load(matchingRows(query, renames: renames))
            list.highlightFirst()
        }
        resizeCard()
    }

    private func matchingRows(_ query: String, renames: Bool) -> [GlassMenuRow] {
        searchRows.removeAllItems()
        searchActions = []
        var rows: [GlassMenuRow] = []
        if renames, let field = header?.nameField {
            let rename = searchItem(title: GlassMenuStrings.renameTo(query), symbol: "pencil") { [weak field] in field?.commit() }
            rows.append(GlassMenuRow(item: rename))
        }
        var found: [GlassMenuRow] = []
        collect(in: menu, path: [], query: query, into: &found)
        if !found.isEmpty, !rows.isEmpty { rows.append(GlassMenuRow(item: nil)) }
        rows += found
        if rows.isEmpty {
            let none = NSMenuItem(title: GlassMenuStrings.noResults, action: nil, keyEquivalent: "")
            none.isEnabled = false
            searchRows.addItem(none)
            rows.append(GlassMenuRow(item: none))
        }
        return rows
    }

    /// The enabled rows of `menu` and its submenus whose titles hold `query`; a submenu's row by its path
    /// ("Sort › Name"), running the row it stands for.
    private func collect(in menu: NSMenu, path: [String], query: String, into rows: inout [GlassMenuRow]) {
        menu.update()
        for (index, item) in menu.items.enumerated() where !item.isHidden && !item.isSeparatorItem && item.view == nil {
            if let submenu = item.submenu {
                // A disabled submenu's rows are out of reach on the menu, so the search leaves them out too.
                if item.isEnabled { collect(in: submenu, path: path + [item.title], query: query, into: &rows) }
                continue
            }
            guard item.isEnabled, item.title.localizedCaseInsensitiveContains(query) || path.contains(where: { $0.localizedCaseInsensitiveContains(query) })
            else { continue }
            if path.isEmpty {
                rows.append(GlassMenuRow(item: item))
                continue
            }
            let proxy = searchItem(title: (path + [item.title]).joined(separator: " › "), symbol: nil) { [weak menu] in
                menu?.performActionForItem(at: index)
            }
            proxy.image = item.image
            rows.append(GlassMenuRow(item: proxy))
        }
    }

    /// A row of the search's own (in ``searchRows``, so it runs as a menu's row does) that calls `run`.
    private func searchItem(title: String, symbol: String?, run: @escaping () -> Void) -> NSMenuItem {
        let target = GlassMenuClosureTarget(run)
        searchActions.append(target)
        let item = NSMenuItem(title: title, action: #selector(GlassMenuClosureTarget.perform(_:)), keyEquivalent: "")
        item.target = target
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        searchRows.addItem(item)
        return item
    }
}

/// An `NSMenuItem` target that runs a closure (the search's own rows).
@MainActor
final class GlassMenuClosureTarget: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func perform(_ sender: Any?) { run() }
}
