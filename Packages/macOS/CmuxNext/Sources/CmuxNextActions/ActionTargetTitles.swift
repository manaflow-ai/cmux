import AppKit

// Target-aware context menu titles: a toggle reads as the change it makes
// on the right-clicked target ("Pin Tab" or "Unpin Tab", Chrome parity,
// PINNED-ITEMS-END-TO-END) while the palette, the CLI and MCP keep the
// catalog title and id. A separate type keeps ActionRegistry within its
// size budget (as ActionTargetReasons does).
// lint:allow namespace-type — stateless action title helpers are intentionally a namespace.
@MainActor
public enum ActionTargetTitles {
    /// Sets the context menu title of a bound action for each target.
    public static func set(_ id: ActionID, in registry: ActionRegistry, _ title: @escaping @MainActor (ActionInvocation) -> String?) {
        guard var action = registry.action(for: id) else { return }
        action.targetTitle = title
        registry.register(action)
    }

    /// Sets whether a bound toggle is on for each target; its context menu
    /// row shows a checkmark while it is.
    public static func setState(_ id: ActionID, in registry: ActionRegistry, _ state: @escaping @MainActor (ActionInvocation) -> Bool?) {
        guard var action = registry.action(for: id) else { return }
        action.targetState = state
        registry.register(action)
    }

    /// Sets whether a bound toggle is on for the focused object; its palette
    /// row shows a check while it is. `state` must not refuse (no HUD while
    /// the palette builds its rows).
    public static func setPaletteState(_ id: ActionID, in registry: ActionRegistry, _ state: @escaping @MainActor () -> Bool) {
        guard var action = registry.action(for: id) else { return }
        action.paletteState = state
        registry.register(action)
    }

    /// Sets whether a bound on/off setting is on (Focus Ring, Pane Borders, Match Terminal Background):
    /// a run flips it between its two values, so its palette row flips in place, as a Settings row does.
    /// A preset or choice (Density: Compact) uses ``setPaletteState(_:in:_:)`` and closes the palette.
    public static func setPaletteSettingState(_ id: ActionID, in registry: ActionRegistry, _ state: @escaping @MainActor () -> Bool) {
        guard var action = registry.action(for: id) else { return }
        action.paletteState = state
        action.paletteStateIsSetting = true
        registry.register(action)
    }

    /// Sets why a bound action's palette row is disabled for the focused object (its run would
    /// refuse with that reason). `reason` must not refuse (no HUD while the palette builds its rows).
    public static func setPaletteReason(_ id: ActionID, in registry: ActionRegistry, _ reason: @escaping @MainActor () -> String?) {
        guard var action = registry.action(for: id) else { return }
        action.paletteUnavailableReason = reason
        registry.register(action)
    }

    /// Sets the current value of a bound action's choices argument for each target.
    public static func setChoiceState(_ id: ActionID, in registry: ActionRegistry, _ state: @escaping @MainActor (ActionTargetRef?) -> String?) {
        guard var action = registry.action(for: id) else { return }
        action.choiceState = state
        registry.register(action)
    }

    /// Sets the palette row's title of a bound action for the focused object;
    /// nil keeps the catalog title. The CLI and MCP keep the catalog title and id.
    public static func setPaletteTitle(_ id: ActionID, in registry: ActionRegistry, _ title: @escaping @MainActor () -> String?) {
        guard var action = registry.action(for: id) else { return }
        action.paletteTitle = title
        registry.register(action)
    }

    /// Disabled context-menu rows whose greyed-out state is self-explanatory, so they omit the
    /// extra subtitle/tooltip descriptor in right-click menus (#66977). The CLI, MCP and palette
    /// still receive the refusal reason from ``ActionTargetReasons``.
    static let quietDisabledRows: Set<ActionID> = [
        "palette.closeOtherWorkspaces",
        "palette.closeWorkspacesBelow",
        "workspace.archiveOtherWorkspaces",
    ]

    /// Right-click menus whose disabled rows draw no reason line under their title (#75253: the tab
    /// menu's Close Other Tabs, Close Tabs to the Right, Duplicate Tab each carried a gray line). Such a
    /// row stays disabled, keeps its shortcut (it no longer shares the subtitle's column) and gives its
    /// reason as its tooltip. A row a person can run past its reason (Sign In, then the action) still
    /// says what its click does.
    static let quietDisabledMenus: Set<ActionMenuContext> = [.tab]

    /// Applies the target's title, its toggle state and the target-aware
    /// disabled reason (Chromium in a build without CEF) to a context menu item.
    /// `menu` is the right-click menu the row is in (``quietDisabledMenus``); nil for a row taken elsewhere.
    static func decorate(_ item: NSMenuItem, id: ActionID, invocation: ActionInvocation, in registry: ActionRegistry,
                         menu: ActionMenuContext? = nil) {
        let action = registry.action(for: id)
        if let title = action?.targetTitle?(invocation) { item.title = title }
        if let on = action?.targetState?(invocation) { item.state = on ? .on : .off }
        // A row a person can run past its reason (Sign In, then the action) says what the click does.
        // One with no note (it waits for cmux to finish starting) reads as an enabled row.
        let recovery = registry.personRecovery(for: id, invocation)
        if recovery == nil, let menu, Self.quietDisabledMenus.contains(menu),
           let reason = ActionTargetReasons.reason(for: id, invocation: invocation, in: registry) {
            item.toolTip = reason
            return
        }
        if let reason = recovery.map(\.note) ?? ActionTargetReasons.reason(for: id, invocation: invocation, in: registry),
           recovery != nil || !Self.quietDisabledRows.contains(id) {
            if #available(macOS 14.4, *) { item.subtitle = reason }
            item.toolTip = reason
            hideShortcut(of: item)
        }
    }

    /// Clears a row's drawn shortcut. AppKit lays a menu item's subtitle under the shortcut column, so a
    /// row that says why it is disabled (or what its click does first) draws its reason through the
    /// shortcut (⌥⌘T over "Pinned tabs stay open."). Such a row shows the reason and no shortcut; the
    /// key still runs the action from the main menu, and the same row shows its shortcut when it has no reason.
    static func hideShortcut(of item: NSMenuItem) {
        item.keyEquivalent = ""
        item.keyEquivalentModifierMask = []
    }
}
