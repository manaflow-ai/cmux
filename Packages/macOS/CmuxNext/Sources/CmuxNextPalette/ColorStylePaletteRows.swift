import AppKit
public import CmuxNextActions
import CmuxNextDesign

/// Cmd-Shift-P "Tab/Workspace Color Style: <name>" (one row per ``ColorStyle``, the one in use marked) and the two
/// galleries that draw every style side by side: switch how every tab and workspace color draws at once, with no
/// relaunch, and keep it (Debug Settings `appearance.colorStyle`). Lawrence, 2026-12-04: "we need to come up with
/// better designs for tab/workspace colors, show me many variations and i will pick the best one". The rows show for
/// a query, in DEV and NIGHTLY builds only (where the Debug settings are live).
@MainActor public struct ColorStylePaletteRows {
    public init() {}

    /// Lists the rows in `palette`; a gallery row runs its Debug menu action through `registry`.
    public func install(into palette: PaletteController, registry: ActionRegistry) {
        palette.sources.extraProviders.append(AsyncPaletteProvider(id: "colorStyles", showsItemsForEmptyQuery: false) { [weak registry] in
            Self.rows { [weak registry] in _ = registry?.perform($0) }
        })
    }

    static func rows(open: @escaping @MainActor (ActionID) -> Void) -> [PaletteItem] {
        guard TunableStore.shared.isActive else { return [] }
        let section = RegistryPaletteProvider.section(for: .settings)
        let active = ColorStyle.tunable.value
        let keywords = ["color", "colors", "colour", "tab", "tabs", "workspace", "workspaces", "style", "tint", "palette"]
        var items = ColorStyle.allCases.map { style in
            let title = "Tab/Workspace Color Style: \(style.title)"
            return PaletteItem(
                id: "colorStyle:\(style.rawValue)", title: title, subtitle: style.summary,
                accessory: style == active ? "In use" : nil,
                symbol: style == active ? "checkmark" : "paintpalette", section: section,
                keywords: keywords + [style.title.lowercased()],
                primary: PaletteCommand(id: "run", title: title, symbol: "return", effect: .perform {
                    _ = TunableStore.shared.set(ColorStyle.tunable.key, style.tunableValue)
                }),
                frecencyKey: "colorStyle:\(style.rawValue)")
        }
        let galleries: [(id: String, title: String, subtitle: String, action: ActionID)] = [
            ("sidebar", "Tab/Workspace Color Style Gallery: Workspaces", "Every style's workspace rows, light and dark",
             "debug.sidebarStatesPlayground"),
            ("tabs", "Tab/Workspace Color Style Gallery: Tabs", "Opens the Tab Bar Playground: pick its Tab Colors page", "debug.tabBarPlayground"),
        ]
        items += galleries.map { gallery in
            PaletteItem(
                id: "colorStyle:gallery:\(gallery.id)", title: gallery.title, subtitle: gallery.subtitle, symbol: "square.grid.3x3",
                section: section, keywords: keywords + ["gallery", "variants", "compare"],
                primary: PaletteCommand(id: "run", title: gallery.title, symbol: "return", effect: .perform { open(gallery.action) }),
                frecencyKey: "colorStyle:gallery:\(gallery.id)")
        }
        return items
    }
}
