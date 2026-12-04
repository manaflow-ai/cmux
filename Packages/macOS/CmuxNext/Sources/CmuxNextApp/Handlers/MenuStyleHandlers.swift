import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextPalette
import CmuxNextSettings

/// Cmd-Shift-P "Menu Style: <name>" (one row per ``MenuStyle``, the one in use marked) and "Menu Style
/// Gallery": switch every menu's look at once, with no relaunch, and remember it (Debug Settings
/// `menus.style`). Lawrence, 2026-12-03: "show me dev build with debug that lets me switch between all
/// the different variations".
enum MenuStyleHandlers {
    static func bind(context: AppActionContext) {
        context.services.palette.sources.extraProviders.append(AsyncPaletteProvider(id: "menuStyles", showsItemsForEmptyQuery: false) {
            rows()
        })
    }

    @MainActor
    static func rows() -> [PaletteItem] {
        let active = DesignSettings.shared.menuStyle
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
                MenuStyleGallery.shared.show()
            }),
            frecencyKey: "menuStyle:gallery"))
        return items
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.menu_style {"style": "liquidGlass", "gallery": "browserMenu", "appearance": "dark"}`: sets the
/// menu style (as the palette row does), opens the gallery on a sample in an appearance, and answers the
/// style, the live cards it reaches, the gallery's window number (for `debug.window_snapshot`) and the
/// dismiss constants.
enum DebugMenuStyle {
    @MainActor
    static func handle(_ params: [String: JSONValue]) -> JSONValue {
        if let raw = params["style"]?.stringValue {
            guard let style = MenuStyle(rawValue: raw) else {
                return .object(["error": .string("unknown style \(raw)"), "styles": .array(MenuStyle.allCases.map { .string($0.rawValue) })])
            }
            DesignSettings.shared.menuStyle = style
        }
        if let raw = params["gallery"]?.stringValue {
            guard let sample = MenuStyleGallery.Sample(rawValue: raw) else {
                return .object(["error": .string("unknown sample \(raw)"), "samples": .array(MenuStyleGallery.Sample.allCases.map { .string($0.rawValue) })])
            }
            let appearance: NSAppearance.Name? = switch params["appearance"]?.stringValue {
            case "dark": .darkAqua
            case "light": .aqua
            default: nil
            }
            MenuStyleGallery.shared.show(sample: sample, appearance: appearance)
        }
        if params["close_gallery"]?.boolValue == true {
            NSApp.windows.first { $0.identifier?.rawValue == "cmux.menu-style-gallery" }?.close()
        }
        return .object([
            "style": .string(DesignSettings.shared.menuStyle.rawValue),
            "live_cards": JSONValue(MenuStyleSurfaces.shared.liveCount),
            "gallery_window": MenuStyleGallery.shared.windowNumber.map { JSONValue($0) } ?? .null,
            "dismiss_ms": .number(MenuDismissMotion.duration * 1000),
            "blink_off_ms": .number(MenuDismissMotion.blinkOff * 1000),
            "blink_on_ms": .number(MenuDismissMotion.blinkOn * 1000),
        ])
    }
}
#endif
