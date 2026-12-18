public import AppKit

extension ActionInvocation {
    /// The arguments of a tab menu opened on one of several selected tabs (the strip's
    /// multi-selection): its tab rows act on every selected tab, as in Chrome.
    public static let tabSelectionArguments: [String: ActionValue] = ["tabSelection": .bool(true)]

    /// A tab menu row run on one of several selected tabs: it acts on all of them.
    public var actsOnTabSelection: Bool { arguments["tabSelection"]?.boolValue == true }
}

extension NSMenu {
    /// A menu opened on one of several selected items (tabs, screens, sidebar workspaces) names what
    /// its rows do to all of them: `title` is the row's title for its action while it acts on the
    /// selection, nil to keep the action's own. The one walker every selectable list's menu uses.
    @discardableResult
    public func namingSelection(_ title: (ActionID) -> String?) -> NSMenu {
        for item in items {
            item.submenu?.namingSelection(title)
            guard let id = ActionRegistry.menuRun(of: item)?.id, let name = title(id) else { continue }
            item.title = name
        }
        return self
    }

    /// A tab menu opened on several selected tabs names what its rows do to them (Chrome's Close
    /// Tabs, Pin Tabs). `pins`: Pin pins them (one is unpinned); else every one is pinned and it unpins.
    @discardableResult
    public func namingTabSelection(pins: Bool) -> NSMenu {
        namingSelection { Self.tabSelectionTitle($0, pins: pins) }
    }

    /// A screen menu opened on several selected screens of the screen bar: the tab bar's rule, with
    /// screens' words (Close Screens, Pin Screens). `pins`: as in ``namingTabSelection(pins:)``.
    @discardableResult
    public func namingScreenSelection(pins: Bool) -> NSMenu {
        namingSelection { Self.screenSelectionTitle($0, pins: pins) }
    }

    /// The tab actions whose rows and palette rows act on a whole tab selection (``tabSelectionTitle(_:pins:)``).
    public static let tabSelectionActions: [ActionID] = ["closeTab", "palette.toggleTabPin", "duplicateTab", "palette.moveTabToNewWorkspace",
                                                         "tab.moveToNewWindow", "tabGroup.create", "tabGroup.addTab", "tabGroup.removeTab", "tab.stash"]

    /// The screen actions whose palette rows act on a whole screen selection (``screenSelectionTitle(_:pins:)``). Move to
    /// Workspace… and Add to Group… are left out: their palette run asks an argument and captures the focused screen.
    public static let screenSelectionActions: [ActionID] = ["screen.close", "screen.togglePin", "screen.duplicate", "screen.moveToNewWorkspace",
                                                            "screen.moveToNewWindow", "screenGroup.create", "screenGroup.removeScreen"]

    /// The title of screen action `id`'s row (and palette row) while it acts on several selected
    /// screens; nil keeps the action's own title.
    public static func screenSelectionTitle(_ id: ActionID, pins: Bool) -> String? {
        switch id.rawValue {
        case "screen.close": String(localized: "screenSelection.close", defaultValue: "Close Screens", bundle: .localizedModule)
        case "screen.togglePin": pins ? String(localized: "screenSelection.pin", defaultValue: "Pin Screens", bundle: .localizedModule)
            : String(localized: "screenSelection.unpin", defaultValue: "Unpin Screens", bundle: .localizedModule)
        case "screen.duplicate": String(localized: "screenSelection.duplicate", defaultValue: "Duplicate Screens", bundle: .localizedModule)
        case "screen.moveToWorkspace":
            String(localized: "screenSelection.moveToWorkspace", defaultValue: "Move Screens to Workspace…", bundle: .localizedModule)
        case "screen.moveToNewWorkspace":
            String(localized: "screenSelection.moveToNewWorkspace", defaultValue: "Move Screens to New Workspace", bundle: .localizedModule)
        case "screen.moveToNewWindow":
            String(localized: "screenSelection.moveToNewWindow", defaultValue: "Move Screens to New Window", bundle: .localizedModule)
        case "screenGroup.create": String(localized: "screenSelection.createGroup", defaultValue: "Add Screens to New Group", bundle: .localizedModule)
        case "screenGroup.addScreen": String(localized: "screenSelection.addToGroup", defaultValue: "Add Screens to Group…", bundle: .localizedModule)
        case "screenGroup.removeScreen":
            String(localized: "screenSelection.removeFromGroup", defaultValue: "Remove Screens from Group", bundle: .localizedModule)
        default: nil
        }
    }

    /// The title of `id`'s row (and palette row) while it acts on several selected tabs; nil keeps
    /// the action's own title. `pins`: as in ``namingTabSelection(pins:)``.
    public static func tabSelectionTitle(_ id: ActionID, pins: Bool) -> String? {
        switch id.rawValue {
        case "closeTab": String(localized: "tabSelection.close", defaultValue: "Close Tabs", bundle: .localizedModule)
        case "palette.toggleTabPin": pins ? String(localized: "tabSelection.pin", defaultValue: "Pin Tabs", bundle: .localizedModule)
            : String(localized: "tabSelection.unpin", defaultValue: "Unpin Tabs", bundle: .localizedModule)
        case "duplicateTab": String(localized: "tabSelection.duplicate", defaultValue: "Duplicate Tabs", bundle: .localizedModule)
        case "palette.moveTabToNewWorkspace":
            String(localized: "tabSelection.moveToNewWorkspace", defaultValue: "Move Tabs to New Workspace", bundle: .localizedModule)
        case "tab.moveToNewWindow": String(localized: "tabSelection.moveToNewWindow", defaultValue: "Move Tabs to New Window", bundle: .localizedModule)
        case "tabGroup.create": String(localized: "tabSelection.createGroup", defaultValue: "Add Tabs to New Group", bundle: .localizedModule)
        case "tabGroup.addTab": String(localized: "tabSelection.addToGroup", defaultValue: "Add Tabs to Group…", bundle: .localizedModule)
        case "tabGroup.removeTab": String(localized: "tabSelection.removeFromGroup", defaultValue: "Remove Tabs from Group", bundle: .localizedModule)
        case "tab.stash": String(localized: "tabSelection.stash", defaultValue: "Save and Close Tabs", bundle: .localizedModule)
        default: nil
        }
    }
}
