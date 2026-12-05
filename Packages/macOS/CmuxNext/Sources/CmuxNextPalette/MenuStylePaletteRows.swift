import AppKit
import CmuxNextActions
import CmuxNextDesign

/// Cmd-Shift-P "Menu Style: <name>" (one row per ``MenuStyle``, the one in use marked) and "Menu Style
/// Gallery": switch every menu's look at once, with no relaunch, and remember it (Debug Settings
/// `menus.style`). Lawrence, 2026-12-03: "show me dev build with debug that lets me switch between all
/// the different variations". Every palette carries them (``PaletteSources``); they show for a query, in DEV
/// and NIGHTLY builds only.
enum MenuStylePaletteRows {
    static func provider() -> AsyncPaletteProvider {
        AsyncPaletteProvider(id: "menuStyles", showsItemsForEmptyQuery: false) { rows() }
    }

    static func rows() -> [PaletteItem] {
        // Debug switches: only where the Debug settings are live (DEV and NIGHTLY); Release and RC show none.
        guard MenuStyle.debugSwitchesShow else { return [] }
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
        items += choiceRows("Menu Text Box", MenuHeaderField.self, keywords: ["rename", "search", "text", "box", "field", "header"])
        items += choiceRows("Submenu Motion", SubmenuMotion.self, keywords: ["submenu", "motion", "animation", "open", "hover", "delay"])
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

    /// One row per value of a Debug menu choice, the one in use marked; running a row sets it.
    private static func choiceRows<Choice: MenuDebugChoice>(_ name: String, _ type: Choice.Type, keywords: [String]) -> [PaletteItem] {
        let section = RegistryPaletteProvider.section(for: .settings)
        let active = Choice.current
        return Choice.allCases.map { choice in
            let title = "\(name): \(choice.title)"
            let id = "\(name):\(choice.rawValue)"
            return PaletteItem(
                id: id, title: title, subtitle: choice.summary, accessory: choice == active ? "Current" : nil,
                symbol: choice == active ? "checkmark" : "filemenu.and.selection", section: section,
                keywords: ["menu", "menus"] + keywords + [choice.title.lowercased()],
                primary: PaletteCommand(id: "run", title: title, symbol: "return", effect: .perform { choice.choose() }),
                frecencyKey: id)
        }
    }
}
