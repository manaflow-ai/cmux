import AppKit
import CmuxNextActions

/// The palette rows of the tab and screen actions that act on a whole selection read so ("Close Tabs",
/// "Close Screens") while the focused strip or screen bar has several selected, as their menus do
/// (`NSMenu.namingTabSelection`, `namingScreenSelection`).
struct TabSelectionTitles {
    let context: AppActionContext

    /// Sets each selection-aware action's palette title; call after the actions are bound. One selected tab keeps its handler's title (Pin Tab).
    @MainActor func install(in registry: ActionRegistry) {
        for id in NSMenu.tabSelectionActions {
            ActionTargetTitles.setPaletteTitle(id, in: registry) { [context, single = registry.action(for: id)?.paletteTitle] in
                guard let strip = context.services.windows.active?.focusedPane?.stripModel, strip.selectedTabIDs.count > 1 else { return single?() }
                return NSMenu.tabSelectionTitle(id, pins: strip.pinsAll(strip.selectedTabIDs))
            }
        }
        for id in NSMenu.screenSelectionActions {
            ActionTargetTitles.setPaletteTitle(id, in: registry) { [context, single = registry.action(for: id)?.paletteTitle] in
                guard let bar = context.focusedContent?.screenBar.model, bar.selectedTabIDs.count > 1 else { return single?() }
                return NSMenu.screenSelectionTitle(id, pins: bar.pinsAll(bar.selectedTabIDs))
            }
        }
    }
}
