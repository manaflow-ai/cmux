public import AppKit
import CmuxNextCompat

/// Keeps the menu bar's key equivalents on the registry's current shortcuts.
///
/// The App's `MainMenu.make` copies each row's shortcut into its `NSMenuItem` once. A rebind (Settings > Keyboard, a
/// `cmux.json` reload) changes the registry, which the key router reads live, but the menu kept the old owner's
/// key equivalent: AppKit matches menu key equivalents before the key router sees the event, so Cmd-B moved to
/// another action still ran Toggle Sidebar from the menu. It looked intermittent because only a key the menu
/// still claimed misfired, and only until something rebuilt the menu.
///
/// It observes the inputs of ``ActionRegistry/effectiveShortcut(for:)`` and rewrites the rows in place, so an
/// open menu stays open. One settings reload that rebinds many actions is one walk of the menu, not one per action.
public struct MenuShortcutSync {
    public init() {}
    /// Starts following `registry` for `menu` and returns `menu`. The task ends at the first change after `menu` is gone.
    public static func following(_ menu: NSMenu, registry: ActionRegistry) -> NSMenu {
        // task-owner: lives as long as the menu (weak); event-driven (Observation)
        Task { [weak menu, weak registry] in
            for await _ in ObservationStream({ [weak registry] in
                guard let registry else { return }
                _ = registry.shortcutOverrides
                _ = registry.chordOverrides
                _ = registry.alternateShortcuts
                _ = registry.terminalsWorkStyle
            }) {
                guard let menu, let registry else { return }
                refresh(menu, registry: registry)
            }
        }
        return menu
    }

    /// Applies the registry's current shortcuts to the generated rows under `menu`, as
    /// ``ActionRegistry/makeMenuItem(for:)`` sets them. Every row is written, so a shortcut that was unbound or
    /// moved to another action leaves no stale equivalent. Rows with an argument (``ActionMenuPayload``, such as
    /// a reopen-closed row) keep their own keys.
    public static func refresh(_ menu: NSMenu, registry: ActionRegistry) {
        for item in menu.items {
            if let rawID = item.representedObject as? String {
                let id = ActionID(rawValue: rawID)
                if registry.descriptor(for: id) != nil || registry.action(for: id) != nil {
                    let isFamily = registry.descriptor(for: id)?.shortcutFamily != nil
                    let shortcut = registry.effectiveShortcut(for: id)
                    item.keyEquivalent = isFamily ? "" : (shortcut?.key ?? "")
                    item.keyEquivalentModifierMask = isFamily ? [] : (shortcut?.modifiers ?? [])
                }
            }
            if let submenu = item.submenu { refresh(submenu, registry: registry) }
        }
    }
}
