public import AppKit
public import CmuxNextActions
import CmuxNextDesign
public import CmuxNextSidebar

extension ActionRegistry {
    public func installSidebarFooter(in footer: SidebarView) {
        footer.onSearch = { [weak self] in
            _ = self?.perform("commandPalette", invocation: ActionInvocation(origin: .user))
        }
        footer.followSearchShortcut { [weak self] in self?.shortcutDisplay(for: "commandPalette") }
        footer.createMenuProvider = { [weak self, weak footer] in
            guard let footer, footer.plusStyle != .off else { return nil }
            return self?.sidebarCreateMenu(icons: footer.plusStyle == .full)
        }
    }

    /// The window's shared footer is independent of the rows currently shown.
    public func sidebarCreateMenu(icons: Bool = false) -> NSMenu {
        let menu = NSMenu()
        let commands: [(ActionID, String)] = [
            ("newTab", "rectangle.split.2x1"), ("newWindow", "macwindow"), ("space.new", "square.stack"),
            ("newWorkspaceGroup", "folder"), ("remote.newGroup", "network"),
        ]
        for (id, symbol) in commands {
            guard let item = id == "space.new" ? makeSpaceCreationItem(in: self) : makeMenuItem(for: id) else { continue }
            if id == "newWorkspaceGroup" {
                menu.addItem(.separator())
                item.title = SidebarGroup.named("")
            }
            if icons {
                item.image = NSImage.menuSymbol(symbol)?.fittedToMenuIconBox()
                // Keep the connection type visible even when macOS hides menu images.
                if #available(macOS 14.4, *), id == "remote.newGroup" { item.subtitle = "SSH" }
            }
            menu.addItem(item)
        }
        return menu
    }

    package func sidebarWorkspaceMenu(_ target: ActionTargetRef, selection: Bool, highlighted: Bool, machine: String?) -> NSMenu {
        // Several selected rows get Chrome's menu for several tabs (ContextMenuEssentials.selectionMenus).
        // The one-row menu is the person's arrangement (Settings > Menus); the selection menu is not arranged.
        let all = selection ? ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow) : contextMenuEntries(for: .workspaceRow)
        // It acts on the right-clicked workspace only, so several selected rows' menu (whose More is this one's) has none.
        let entries = highlighted && !selection ? all : ContextMenuCatalog.removing(["notifications.dismissHighlight"], from: all)
        let menu = makeContextMenu(for: .workspaceRow, target: target, entries: entries, customize: false)
        if let machine { scopeMenuAction(menu, action: "notifications.dismissHighlight", toMachine: machine) }
        return menu
    }

    package func sidebarGroupMenu(_ target: ActionTargetRef, configured: [NSMenuItem]) -> NSMenu {
        let menu = makeContextMenu(for: .workspaceGroup, target: target)
        if !configured.isEmpty {
            var at = menu.items.firstIndex(where: \.isSeparatorItem) ?? menu.items.count
            menu.insertItem(.separator(), at: at)
            for item in configured {
                at += 1
                menu.insertItem(item, at: at)
            }
        }
        return menu
    }

    /// A machine header's menu: its own (an SSH or Cloud machine's; this
    /// Mac's and a paired server's are the sidebar's), with what every
    /// machine offers (`machineSection`: its icon) after the first group,
    /// or at the end of its Options folder when the top level is full.
    public func sidebarMachineMenu(_ machine: String, header: SidebarMachine?, isSSH: Bool, isServer: Bool, topLevelLimit: Int) -> NSMenu {
        let target = ActionTargetRef(kind: .machine, id: machine)
        let menu = if isSSH {
            makeContextMenu(for: .sshMachine, target: target)
        } else if isServer {
            makeContextMenu(for: .sidebarBackground)
        } else {
            makeContextMenu(for: .cloudMachine, target: target)
        }
        // Its rows join the header's menu, which ends with its own Customize Menu…; its screen rows follow the header's screen button.
        let shared = makeContextMenu(for: .machineSection, target: target, entries: contextMenuEntries(for: .machineSection, removing: SidebarScreenIntentActions.hiddenMenuRows(header)), customize: false)
        let items = shared.items
        shared.removeAllItems()
        guard !items.isEmpty else { return menu }
        // Customize Menu… ends every menu and is not one of its rows (topLevelLimit counts rows).
        if menu.items.filter({ !$0.isSeparatorItem && !ActionRegistry.isCustomizeItem($0) }).count >= topLevelLimit,
           let options = menu.items.first(where: { $0.title == MenuFolder.options.title })?.submenu {
            options.addItem(.separator())
            for item in items { options.addItem(item) }
            return menu
        }
        var at = menu.items.firstIndex(where: \.isSeparatorItem) ?? menu.items.count
        if at > 0 {
            menu.insertItem(.separator(), at: at)
            at += 1
        }
        for item in items {
            menu.insertItem(item, at: at)
            at += 1
        }
        if at < menu.items.count, !menu.items[at].isSeparatorItem { menu.insertItem(.separator(), at: at) }
        return menu
    }
}

extension ActionInvocation {
    /// An explicit machine wins. A keyboard or menu create follows the selected remote group.
    @MainActor
    public func sidebarCreationMachine(workspace: String?, sidebar: SidebarModel?, pending: (String) -> String? = { _ in nil }) -> String? {
        if let explicit = self["machine"] { return explicit.targetValue?.id ?? explicit.stringValue }
        guard origin == .user, let workspace else { return nil }
        return sidebar.flatMap { SidebarHostLookup($0).hostGroupMachine(containing: CmuxNextSidebar.WorkspaceID(workspace))?.rawValue } ?? pending(workspace)
    }
}
