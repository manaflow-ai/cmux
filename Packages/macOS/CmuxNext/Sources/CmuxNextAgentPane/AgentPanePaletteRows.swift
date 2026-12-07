import CmuxNextActions
public import CmuxNextDesign
public import CmuxNextPalette

/// Cmd-Shift-P "Unread Bar: <name>" (one row per ``AgentPaneUnreadBar``, the one in use marked): switch how every
/// open chat, Chief's and every agent's, marks what is new and how it scrolls, at once, with no relaunch, and keep
/// it (Debug Settings `agentPane.debug.unreadBar`). Lawrence, 2026-12-05: "we should have concept of 'new' bar for
/// our chief; make prototypes and show me; think of how to manage scroll here as well". The rows show for a query,
/// in DEV and NIGHTLY builds only (where the Debug settings are live).
@MainActor public struct AgentPanePaletteRows {
    public init() {}

    /// Lists the rows in `palette`, and hides Toggle Pointer Inspector while its Debug toggle is off
    /// (``AgentPaneTunables/pointerInspector``; moved here from the app's palette setup).
    public func install(into palette: PaletteController) {
        palette.hiddenActionIDs = {
            AgentPaneTunables.pointerInspector.value ? [] : ["agentPane.togglePointerInspector"]
        }
        palette.sources.extraProviders.append(AsyncPaletteProvider(id: "unreadBars", showsItemsForEmptyQuery: false) {
            Self.rows()
        })
    }

    public static func rows(store: TunableStore = .shared) -> [PaletteItem] {
        guard store.isActive else { return [] }
        let section = RegistryPaletteProvider.section(for: .settings)
        let active = AgentPaneUnreadBar.tunable.value(in: store)
        let keywords = ["unread", "new", "bar", "line", "divider", "marker", "scroll", "chat", "chief", "since"]
        return AgentPaneUnreadBar.allCases.map { bar in
            let title = "Unread Bar: \(bar.tunableTitle)"
            return PaletteItem(
                id: "unreadBar:\(bar.rawValue)", title: title, subtitle: bar.summary,
                accessory: bar == active ? "Current" : nil,
                symbol: bar == active ? "checkmark" : "text.line.first.and.arrowtriangle.forward", section: section,
                keywords: keywords + [bar.rawValue],
                primary: PaletteCommand(id: "run", title: title, symbol: "return", effect: .perform {
                    if bar == AgentPaneUnreadBar.tunable.defaultValue {
                        store.reset([AgentPaneUnreadBar.tunable.key])
                    } else {
                        _ = store.set(AgentPaneUnreadBar.tunable.key, bar.tunableValue)
                    }
                }),
                frecencyKey: "unreadBar:\(bar.rawValue)")
        }
    }
}
