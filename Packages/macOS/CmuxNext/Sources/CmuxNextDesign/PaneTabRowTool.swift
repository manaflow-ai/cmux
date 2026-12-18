import Foundation

/// A menu row supplied by an agent page for the native tab-row toolbar.
public nonisolated struct PaneTabRowMenuItem: Equatable, Sendable {
    public let id: String
    public let label: String
    public let enabled: Bool
    public let checked: Bool?
    public let role: String?
    public let separatorBefore: Bool
    public let url: String?
    public let children: [PaneTabRowMenuItem]
    /// Never drawn, but found by id: `pane.tabRowTools.openMenu {menuItemId}` opens its children alone
    /// (the agent chat's Continue In…, which a bare `/continue` and the palette open; not a row of "...").
    public let hidden: Bool

    public init(id: String, label: String, enabled: Bool = true, checked: Bool? = nil,
                role: String? = nil, separatorBefore: Bool = false, children: [PaneTabRowMenuItem] = [],
                url: String? = nil, hidden: Bool = false) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.checked = checked
        self.role = role
        self.separatorBefore = separatorBefore
        self.url = url
        self.children = children
        self.hidden = hidden
    }
}

/// One content-supplied native control in the shared pane tab row.
public nonisolated struct PaneTabRowTool: Equatable, Sendable {
    public let id: String
    public let symbol: String
    public let label: String
    public let enabled: Bool
    public let toggled: Bool
    public let text: String?
    public let badge: String?
    /// The content asks the native host to paint this control on its chrome glass surface.
    public let glass: Bool
    public let menu: [PaneTabRowMenuItem]
    /// Rows shown by a right-click on this button, such as quick-action customization.
    public let contextMenu: [PaneTabRowMenuItem]
    /// The page draws what a click opens (its React menu or popover at the button, RFD 0207): the host sends the
    /// button's frame instead of drawing ``menu``, which stays the fallback when the page cannot take it.
    public let popup: Bool

    public init(id: String, symbol: String, label: String, enabled: Bool = true, toggled: Bool = false,
                badge: String? = nil, menu: [PaneTabRowMenuItem] = [], text: String? = nil,
                contextMenu: [PaneTabRowMenuItem] = [], glass: Bool = false, popup: Bool = false) {
        self.id = id
        self.symbol = symbol
        self.label = label
        self.enabled = enabled
        self.toggled = toggled
        self.text = text
        self.badge = badge
        self.glass = glass
        self.menu = menu
        self.contextMenu = contextMenu
        self.popup = popup
    }
}
