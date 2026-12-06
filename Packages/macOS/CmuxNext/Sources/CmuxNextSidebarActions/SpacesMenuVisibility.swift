public import CmuxNextActions
import CmuxNextSidebar

/// Keeps spaces out of the menus while the sidebar hides its space switcher, and until the window has a second space;
/// New Space and New Incognito Space never show in a menu (Lawrence 2026-12-03: discovery is Cmd-Shift-P New Space only).
///
/// Lawrence 2026-11-20: "hide spaces by default, but people can still cmd shift p new space", and 2026-12-01: "it
/// should only be hidden by default in the bottom center of the sidebar. but user should still be able to make spaces
/// via cmd shift p". While `sidebar.showSpaces` is off (the default) every space row leaves the menu bar and the
/// right-click menus. With fewer than two spaces (``ProfileBarLogic/isVisible(profileCount:)``) the Window menu shows
/// no New, Previous or Next Space, and the workspace and group menus no Move or Duplicate to Space (the sidebar's own
/// menu lists no space row at all since cmux#50116). The command palette, the keys (the key router runs them before any menu), the
/// CLI and MCP keep every space action either way, so New Space is one Cmd-Shift-P away, and Show Spaces brings the
/// switcher back.
///
/// ```swift
/// SpacesMenuVisibility(switcherShown: { showSpaces }) { spacesOfTheActiveWindow().count }.install(in: registry)
/// ```
@MainActor
public struct SpacesMenuVisibility {
    /// The rows that make a space: only the command palette (and keys, CLI, MCP) offers them, never a menu (Lawrence
    /// 2026-12-03: "only way user can discover spaces is via cmd shift p new space").
    static let paletteOnlyRows: [ActionID] = ["space.new", "space.newIncognito"]

    /// The menu rows that use spaces, hidden until the window has a second space.
    static let menuRows: [ActionID] = [
        "space.previous", "space.next", "sidebar.spaces.show",
        "workspace.moveToSpace", "workspace.duplicateToSpace", "workspaceGroup.moveToSpace",
    ]

    /// Space actions outside the `space.` prefix: they make a space or move something into another one.
    static let crossDomainRows: [ActionID] = [
        "workspace.moveToSpace", "workspace.unpinFromSpace", "workspace.duplicateToSpace",
        "workspaceGroup.moveToSpace", "tab.moveToSpace", "browser.link.openInNewSpace",
        "browserProfile.setSpaceDefault", "browserProfile.clearSpaceDefault", "sidebar.section.toggleSpaceScope",
    ]

    /// Every row the hidden switcher keeps out of the menus: each `space.` action but the theme rows (Settings edits
    /// the shown space's theme through them), and ``crossDomainRows``.
    static func switcherRows(in registry: ActionRegistry) -> [ActionID] {
        registry.descriptors.map(\.id).filter {
            $0.rawValue.hasPrefix("space.") && $0.rawValue != "space.setTheme" && $0.rawValue != "space.clearTheme"
        } + crossDomainRows
    }

    private let switcherShown: @MainActor () -> Bool
    private let spaceCount: @MainActor () -> Int

    /// - Parameters:
    ///   - switcherShown: Whether the sidebar shows its space switcher (`sidebar.showSpaces`).
    ///   - spaceCount: How many spaces the window the person acts in lists in its space bar (a normal
    ///     window lists no incognito space). Both are read each time a menu is built or opens.
    public init(switcherShown: @escaping @MainActor () -> Bool, spaceCount: @escaping @MainActor () -> Int) {
        self.switcherShown = switcherShown
        self.spaceCount = spaceCount
    }

    /// Hides the space rows from every menu of `registry` while the switcher is hidden, and the ``menuRows`` while
    /// the person has fewer than two spaces.
    ///
    /// Call it after the space actions are bound: it decorates their bound actions.
    /// - Parameter registry: The app's action registry.
    public func install(in registry: ActionRegistry) {
        let (switcherShown, spaceCount) = (switcherShown, spaceCount)
        for id in Self.switcherRows(in: registry) {
            ActionTargetVisibility.hideFromMenus(id, in: registry) { !switcherShown() }
        }
        for id in Self.menuRows {
            ActionTargetVisibility.hideFromMenus(id, in: registry) { !ProfileBarLogic.isVisible(profileCount: spaceCount()) }
        }
        for id in Self.paletteOnlyRows {
            ActionTargetVisibility.hideFromMenus(id, in: registry) { true }
        }
    }
}
