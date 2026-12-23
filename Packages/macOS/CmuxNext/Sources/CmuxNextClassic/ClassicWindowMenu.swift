import AppKit

/// Classic's Window menu: Classic's rows, then what macOS put into this app's own Window menu.
///
/// macOS adds its rows (Fill, Center, Move & Resize) and the open windows to `NSApp.windowsMenu`, and adds them again
/// each time that property is set. So the property stays this app's menu, untouched, and Classic's shows copies,
/// made whenever the menu opens or looks for a shortcut.
@MainActor
final class ClassicWindowMenu: NSObject, NSMenuDelegate {
    private let rows: [NSMenuItem]
    private let host: NSMenu

    /// `menu`: Classic's Window menu with its own rows in it. `host`: this app's `NSApp.windowsMenu`.
    init(menu: NSMenu, host: NSMenu) {
        rows = menu.items
        self.host = host
        super.init()
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        var items = rows
        for item in host.items where !isOwn(item) {
            if item.isSeparatorItem, items.last?.isSeparatorItem ?? true { continue }
            if let copy = item.copy() as? NSMenuItem { items.append(copy) }
        }
        if items.last?.isSeparatorItem == true { items.removeLast() }
        // The first row after Classic's own starts a new group.
        if items.count > rows.count, !items[rows.count].isSeparatorItem { items.insert(.separator(), at: rows.count) }
        menu.items = items
    }

    /// This app's rows: its actions (`ActionRegistry.makeMenuItem`), Minimize, and the rows shown only with Option held.
    private func isOwn(_ item: NSMenuItem) -> Bool {
        item.representedObject is String || item.isAlternate || item.action == #selector(NSWindow.performMiniaturize(_:))
    }
}
