import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextFocusUI

/// The one table of what each action means in each ``WindowKind``. It runs
/// in the registry before availability, confirmation and the handler
/// (`ActionRegistry.keyWindowRoute`), and menu validation asks it too, so
/// the keyboard, the menu bar and the palette agree.
///
/// Rows: a main window (`WindowCloseSemantics.contentFirst`) runs
/// everything. Every other kind: close actions (catalog ids whose last
/// segment starts with `close`) close the window; app-level actions run;
/// destructive actions on main window content (their targets include a
/// tab, pane, workspace, screen, group, column or window) are disabled,
/// because they would change state the user cannot see; the rest run
/// against the last main window (Cmd-T in Settings opens a tab there).
///
/// Before, handlers resolved "the focused object" through the last main
/// window, so Cmd-W in Debug Settings closed a tab of the main window
/// behind it.
struct WindowKeyTable {
    /// Actions that belong to the app, not to the window that is key.
    static let appLevel: Set<ActionID> = [
        "quit", "quitKeepSessions", "quitEndSessions", "quitEndEverything", "newWindow", "newIncognitoWindow",
        "openSettings", "openDebugSettings", "commandPalette", "showHideAllWindows", "about", "appStore.show",
    ]

    /// Target kinds that live in a main window.
    static let contentTargets: Set<ActionTargetKind> = [
        .tab, .pane, .workspace, .workspaceGroup, .screen, .screenGroup, .tabGroup, .column, .window,
    ]

    let registry: ActionRegistry

    /// A close action: its id's last segment starts with `close`
    /// (`closeTab`, `palette.closeOtherWorkspaces`, `tabGroup.close`).
    static func isClose(_ id: ActionID) -> Bool {
        let last = id.rawValue.split(separator: ".").last ?? ""
        return last.hasPrefix("close")
    }

    /// Destructive, and acts on main window content.
    func destroysContent(_ id: ActionID) -> Bool {
        guard let descriptor = registry.descriptor(for: id) else { return false }
        return descriptor.isDestructive && !Self.contentTargets.isDisjoint(with: descriptor.targets)
    }

    /// The behavior of `id` while a window of `kind` is key. `overRoot`:
    /// the key window is a sheet or panel over that window, not the window
    /// itself.
    func behavior(for id: ActionID, in kind: WindowKind, overRoot: Bool = false) -> WindowKeyBehavior {
        behavior(for: id, close: kind.traits.close, overRoot: overRoot)
    }

    /// The row for a window by its close semantics (a window no owner
    /// installed through the window kit acts as a window of its own).
    func behavior(for id: ActionID, close: WindowCloseSemantics, overRoot: Bool = false) -> WindowKeyBehavior {
        guard close == .window else { return .run }
        if Self.isClose(id) { return overRoot ? .consume : .closeWindow }
        if Self.appLevel.contains(id) { return .run }
        if destroysContent(id) { return .disabled(reason: MiscHandlerStrings.notInThisWindow) }
        return .run
    }

    /// Whether `invocation` names its object (target or object argument):
    /// a targeted run (a context menu, the CLI) means that object wherever
    /// the keyboard is.
    static func hasTarget(_ invocation: ActionInvocation) -> Bool {
        invocation.target != nil
            || ["tab", "pane", "workspace", "window", "group"].contains { invocation[$0]?.targetValue != nil }
    }

    /// Installs the table behind the registry's key window hook.
    static func install(_ services: AppServices) {
        let table = WindowKeyTable(registry: services.registry)
        services.registry.keyWindowRoute = { [weak services] id, invocation in
            // Targeted runs (a context menu, the CLI naming its tab) act on their object wherever the keyboard is.
            guard let services, !hasTarget(invocation), !invocation.besideCaller else { return nil }
            // Automation never looks at the key window; a person's run, at the key window's kind first.
            if invocation.origin == .user, let key = services.keyWindowRole {
                switch table.behavior(for: id, close: key.close, overRoot: key.overRoot) {
                case .run: if key.overRoot { return nil } // a sheet or panel over the main window keeps its own keys
                case .closeWindow: return .run { [weak root = key.root] in root?.closeFromCloseKey() }
                case .consume: return .run {}
                case .disabled(let reason): return .disabled(reason: reason)
                }
            }
            // A main window's Cmd-W and Shift-Cmd-W: the one close-key rule (WindowDockFrame+CloseKey).
            guard id == "closeTab" || id == "closeWorkspace", let window = services.windows.active,
                  let shown = window.workspaceContent?.workspace ?? window.state.workspaceID.flatMap(services.workspace(id:)) else { return nil }
            let pane = window.shownTopPage == nil ? window.content?.focusedPane : nil, selected = pane?.stripModel.selectedID
            let others = services.windows.registry.members(of: window.state.id).filter { $0 != shown.id }.map { services.machines.workspace(id: $0)?.0 }
            let counts = CloseKeyCounts(shown: shown, others: others, strips: window.workspaceContent?.panes.values.map(\.stripModel) ?? [], focused: pane?.stripModel)
            let settling = WorkspaceLanes.shared.unsettledCreates(in: window.state.id) { services.workspace(id: $0) != nil } > 0 || window.workspaceContent?.focus.state.expectation != nil
                || pane.flatMap { pane in selected.map { TabCloseGuard.cmdWTarget($0, in: pane) != $0 } } == true // a close still asking: the next tab's
            return window.closeKeyRoute(id, person: invocation.origin == .user, counts: counts, shownIsHome: shown.isAnyHome, topPage: window.shownTopPage != nil,
                                        settling: settling) { [weak window] in window?.window?.closeFromCloseKey() }
        }
    }
}

extension AppServices {
    /// The key window's role (`KeyWindowRole.resolve`).
    var keyWindowRole: KeyWindowRole? {
        guard let key = keyWindowSource() else { return nil }
        return KeyWindowRole.resolve(key, ownedByMain: windows.owner(of: key) != nil, isPalette: palette.owns(key) == true)
    }
}
