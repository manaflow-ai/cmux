import AppKit
import CmuxNextActions
import CmuxNextDesign

/// Cmd-Shift-P "Menu Style: <name>" (one row per ``MenuStyle``, the one in use marked) and "Menu Style
/// Gallery": switch every menu's look at once, with no relaunch, and remember it (Debug Settings
/// `menus.style`). Lawrence, 2026-12-03: "show me dev build with debug that lets me switch between all
/// the different variations". Every palette carries them (``PaletteSources``); they show for a query.
enum MenuStylePaletteRows {
    static func provider() -> AsyncPaletteProvider {
        AsyncPaletteProvider(id: "menuStyles", showsItemsForEmptyQuery: false) { rows() }
    }

    static func rows() -> [PaletteItem] {
        let design = DesignSettings.shared
        let active = design.menuStyle
        let section = RegistryPaletteProvider.section(for: .settings)
        var items = MenuStyle.allCases.map { style in
            let title = "Menu Style: \(style.title)"
            return PaletteItem(
                id: "menuStyle:\(style.rawValue)",
                title: title,
                subtitle: style.rationale,
                accessory: style == active ? "Current" : nil,
                symbol: style == active ? "checkmark" : "filemenu.and.selection",
                section: section,
                keywords: ["menu", "menus", "style", "look", "glass", "popover", "dropdown", "context", style.title.lowercased()],
                primary: PaletteCommand(id: "run", title: title, symbol: "return", effect: .perform {
                    DesignSettings.shared.menuStyle = style
                }),
                frecencyKey: "menuStyle:\(style.rawValue)")
        }
        items.append(PaletteItem(
            id: "menuStyle:gallery",
            title: "Menu Style Gallery",
            subtitle: "Every menu style side by side",
            symbol: "square.grid.3x3",
            section: section,
            keywords: ["menu", "menus", "style", "gallery", "variants", "compare"],
            primary: PaletteCommand(id: "run", title: "Menu Style Gallery", symbol: "return", effect: .perform {
                DesignSettings.shared.menuSurfaces.showGallery(.groupMenu)
            }),
            frecencyKey: "menuStyle:gallery"))
        return items
    }
}
