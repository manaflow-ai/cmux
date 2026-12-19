import AppKit

// Target-aware context menu titles: a toggle reads as the change it makes
// on the right-clicked target ("Pin Tab" or "Unpin Tab", Chrome parity,
// PINNED-ITEMS-END-TO-END) while the CLI, MCP and Keyboard Shortcuts keep the
// catalog title ("Pin/Unpin Workspace") and id. A toggle set with
// ``ActionTargetTitles/setToggle(_:in:_:)`` reads the same way in the palette,
// for the focused object. A separate type keeps ActionRegistry within its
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

    /// Sets the title a toggle reads as the change it makes: the context menu's for each target, and the palette
    /// row's for the focused object (an invocation with no target, as the palette runs it). Cmd-Shift-P read
    /// "Pin/Unpin Workspace" while the row menu read "Pin Workspace" (Lawrence 2026-12-03: "how can we make this
    /// more intuitive?"). `title` must not refuse without a target (the palette reads it while it builds its rows);
    /// nil keeps the catalog title. The CLI, MCP and Keyboard Shortcuts have no object to read and keep it.
    public static func setToggle(_ id: ActionID, in registry: ActionRegistry, _ title: @escaping @MainActor (ActionInvocation) -> String?) {
        guard var action = registry.action(for: id) else { return }
        action.targetTitle = title
        action.paletteTitle = { title(ActionInvocation()) }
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

    /// Applies the target's title, its toggle state and the target-aware
    /// disabled reason (Chromium in a build without CEF) to a context menu item.
    static func decorate(_ item: NSMenuItem, id: ActionID, invocation: ActionInvocation, in registry: ActionRegistry) {
        let action = registry.action(for: id)
        if let title = action?.targetTitle?(invocation) { item.title = title }
        if let on = action?.targetState?(invocation) { item.state = on ? .on : .off }
        // A row a person can run past its reason (Sign In, then the action) says what the click does.
        // One with no note (it waits for cmux to finish starting) reads as an enabled row.
        let recovery = registry.personRecovery(for: id, invocation)
        if let note = recovery?.note {
            if #available(macOS 14.4, *) { item.subtitle = note }
            item.toolTip = note
            hideShortcut(of: item)
        } else if let reason = ActionTargetReasons.reason(for: id, invocation: invocation, in: registry),
                  !Self.quietDisabledRows.contains(id) {
            // Keep disabled right-click rows single-line with no prose subtitle (matching native macOS/Chrome);
            // the refusal reason stays on hover tooltip and in CLI/MCP/palette.
            item.toolTip = reason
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
