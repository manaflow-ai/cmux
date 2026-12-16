public import AppKit

public enum TabMenuRows {
    public static func prepend(_ rows: [NSMenuItem], to menu: NSMenu) {
        guard !rows.isEmpty else { return }
        if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
        for (index, row) in rows.enumerated() { menu.insertItem(row, at: index) }
    }
}
