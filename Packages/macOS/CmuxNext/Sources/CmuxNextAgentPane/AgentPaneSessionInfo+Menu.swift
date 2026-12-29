import AppKit

/// Row overflow menu for native Session Info rows (Move to Cloud / Move to Local / connected machines).
extension SessionInfoLineView {
    func showMenu() {
        guard !line.menu.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in line.menu {
            if item.separatorBefore == true, menu.numberOfItems > 0 { menu.addItem(.separator()) }
            if let sectionTitle = item.sectionTitle, !sectionTitle.isEmpty { menu.addItem(.sectionHeader(title: sectionTitle)) }
            // The row runs the line's own session-info action, the one its buttons run (`ink.act`).
            let action = item.action
            let menuItem = AgentPaneMenuAction.item(item.label, symbol: item.symbol ?? "") { [weak self] in self?.runMenuAction(action) }
            if #available(macOS 14.4, *), let subtitle = item.subtitle, !subtitle.isEmpty { menuItem.subtitle = subtitle }
            menuItem.isEnabled = item.disabled != true
            menu.addItem(menuItem)
        }
        menu.delegate = self
        isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.maxX - 2, y: bounds.minY), in: self)
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        ink.flush()
    }

    private func runMenuAction(_ action: String) {
        ink.act(action, ink.rect(self))
        ink.flush()
    }
}
