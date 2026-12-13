public import AppKit

/// Rows a click with keys held also runs, named after the row's title the way a key shortcut is: Open Link in
/// Split Right shows "Shift-Click" (a Shift-click on a link opens it there, `LinkRouter.opensInSplit`). Only menus
/// whose Shift-click goes through `LinkRouter` add it (a terminal's link rows); a browser page's Shift-click follows
/// `browser.links.shiftClick`, so its link menu shows none.
@MainActor
public struct ContextMenuClickHints {
    public init() {}
    static let hints: [ActionID: () -> String] = ["browser.link.openInSplit": { ContextMenuClickHints.shiftClick }]

    static var shiftClick: String {
        String(localized: "contextMenu.hint.shiftClick", defaultValue: "Shift-Click", bundle: .localizedModule)
    }

    /// `item`'s title, then its hint in the secondary color after a gap, as the shortcut column reads.
    /// `item` with its hint, when its action has one (``decorate(_:id:)``).
    public static func decorated(_ item: NSMenuItem) -> NSMenuItem {
        if let id = (item.representedObject as? ActionMenuPayload)?.id { decorate(item, id: id) }
        return item
    }

    static func decorate(_ item: NSMenuItem, id: ActionID) {
        guard let hint = hints[id]?() else { return }
        let font = NSFont.menuFont(ofSize: 0)
        let gap = font.pointSize * 2.5
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: (item.title as NSString).size(withAttributes: [.font: font]).width + gap)]
        let title = NSMutableAttributedString(string: item.title + "\t", attributes: [.font: font, .paragraphStyle: style])
        title.append(NSAttributedString(string: hint, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
        item.attributedTitle = title
    }
}
