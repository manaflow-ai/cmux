import AppKit

/// The one Window menu of this process, in whichever menu bar is up.
///
/// macOS puts its own rows (Fill, Center, Move & Resize) and the open windows into `NSApp.windowsMenu`, and puts them
/// in again whenever that property is set. So it is set once, by this app's menu bar, and Classic borrows the menu:
/// this app's rows hide, which turns their shortcuts off too, and Classic's stand in their place.
@MainActor
final class SharedWindowMenu {
    private let menu: NSMenu
    private let host: NSMenuItem
    private let classic: NSMenuItem
    private let classicRows: [NSMenuItem]
    private var hidden: [NSMenuItem] = []
    /// This app's rows that are never shown but keep their shortcut (`ActionRegistry.makeMainMenuItem`).
    private var silenced: [NSMenuItem] = []

    /// `host` and `classic`: the Window rows of the two menu bars. Nil when `menu` is not the one under `host`.
    init?(menu: NSMenu?, host: NSMenuItem?, classic: NSMenuItem?) {
        guard let menu, let host, let classic, host.submenu === menu, let rows = classic.submenu else { return nil }
        self.menu = menu
        self.host = host
        self.classic = classic
        classicRows = rows.items
        rows.removeAllItems()
    }

    func lend() {
        guard classic.submenu !== menu else { return }
        let own = ownRows
        hidden = menu.items[own].filter { !$0.isHidden }
        silenced = menu.items[own].filter { $0.isHidden && $0.allowsKeyEquivalentWhenHidden }
        for item in hidden { item.isHidden = true }
        for item in silenced { item.allowsKeyEquivalentWhenHidden = false }
        for (offset, row) in classicRows.enumerated() { menu.insertItem(row, at: own.upperBound + offset) }
        host.submenu = nil
        classic.submenu = menu
    }

    func takeBack() {
        guard host.submenu !== menu else { return }
        for row in classicRows where row.menu === menu { menu.removeItem(row) }
        for item in hidden { item.isHidden = false }
        for item in silenced { item.allowsKeyEquivalentWhenHidden = true }
        (hidden, silenced) = ([], [])
        classic.submenu = nil
        host.submenu = menu
    }

    /// This app's rows, Minimize to its last action: macOS keeps its own above and the open windows below.
    private var ownRows: Range<Int> {
        let items = menu.items
        guard let first = items.firstIndex(where: { $0.action == #selector(NSWindow.performMiniaturize(_:)) }) else {
            return 0..<0
        }
        let last = items.lastIndex { $0.representedObject is String } ?? first
        return first..<max(first, last) + 1
    }
}
