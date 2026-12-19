public import AppKit
public import CmuxNextActions
public import CmuxNextSidebar

extension ActionRegistry {
    /// The window's shared footer is independent of the rows currently shown.
    public func sidebarCreateMenu() -> NSMenu {
        let menu = NSMenu()
        for id: ActionID in ["newTab", "newWindow", "space.new", "newWorkspaceGroup", "remote.newGroup"] {
            guard let item = id == "space.new" ? makeSpaceCreationItem() : makeMenuItem(for: id) else { continue }
            if id == "newWorkspaceGroup" {
                menu.addItem(.separator())
                item.title = SidebarGroup.named("")
            }
            menu.addItem(item)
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
    public func sidebarCreationMachine(workspace: String?, sidebar: SidebarModel?) -> String? {
        if let explicit = self["machine"] { return explicit.targetValue?.id ?? explicit.stringValue }
        guard origin == .user, let workspace else { return nil }
        return sidebar?.hostGroupMachine(containing: CmuxNextSidebar.WorkspaceID(workspace))?.rawValue
    }
}
