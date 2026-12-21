import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextSidebarActions

/// A sidebar right-click's menu, by target. The layout sections' menus stay
/// on SidebarBridge (SidebarBridge+Sections), which dispatches to these.
enum SidebarContextMenus {
    /// Every sidebar menu draws its rows with a wash of `scope`'s accent (the sidebar's), not the
    /// system's blue (#19754's follow-up); the workspace and group menus open with their name and
    /// colors. `trailing` rows end a workspace menu after a separator (a pinned tile's own rows).
    static func menu(for target: SidebarContextTarget, model: SidebarModel, services: AppServices, scope: ThemeScope,
                     trailing: [NSMenuItem] = [], workspaceMachineID: String? = nil) -> NSMenu? {
        let registry = services.registry
        switch target {
        case .workspaces(let ids):
            // A connecting SSH machine's row (cx-gaq9) has its machine's menu: Reconnect, Disconnect, Forget.
            if ids.count == 1, let machine = ids.first.map(\.rawValue).flatMap(ConnectingRowWindows.machine(of:)) {
                return registry.makeContextMenu(for: .sshMachine, target: ActionTargetRef(kind: .machine, id: machine)).themeRows(in: scope)
            }
            // A placeholder row is no workspace yet: no menu, not one that does nothing.
            guard let first = ids.first, !ids.contains(where: { model.isPlaceholder($0) }) else { return nil }
            // Dismiss Highlight shows only while the row's workspace draws an attention ring (cx-epgo).
            let owner = (workspaceMachineID ?? model.workspace(first)?.machineID.rawValue).flatMap { services.machines.daemon(machine: $0) }
            let highlighted = owner?.store.workspaces.first { $0.id == first.rawValue }.map(services.notifications.hasHighlight) ?? false
            // Several selected rows get Chrome's menu for several tabs (ContextMenuEssentials.selectionMenus).
            // The one-row menu is the person's arrangement (Settings > Menus); the selection menu is not arranged.
            let selection = ids.count > 1
            let all = selection ? ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow) : registry.contextMenuEntries(for: .workspaceRow)
            // It acts on the right-clicked workspace only, so several selected rows' menu (whose More is this one's) has none.
            let entries = highlighted && !selection ? all : ContextMenuCatalog.removing(["notifications.dismissHighlight"], from: all)
            let target = ActionTargetRef(kind: .workspace, id: first.rawValue)
            let menu = registry.makeContextMenu(for: .workspaceRow, target: target, entries: entries, customize: false)
            if let owner { registry.scopeMenuAction(menu, action: "notifications.dismissHighlight", toMachine: owner.machineID) }
            // The name field renames the clicked row only, so a multi-row selection gets just the swatches.
            // The field starts from the name the row shows (Lawrence 2026-11-27: "name is blank, it should be prefilled"):
            // the list row's title, else (a pinned tile has no list row) the shown name every rename prompt starts from,
            // never the daemon's blank or default `displayName`. Trimmed, as the field compares a trimmed name on close.
            let shown = (model.workspace(first)?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = !shown.isEmpty ? shown : owner?.store.workspace(id: first.rawValue)
                .map { services.shownWorkspaceName($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            // The Description field starts from the workspace's description (classic's row menu edited it).
            let description = owner?.store.workspace(id: first.rawValue)?.workspaceDescription
            MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: selection ? nil : title,
                                       rename: "renameWorkspace", description: description,
                                       describe: "editWorkspaceDescription", clearDescription: "palette.clearWorkspaceDescription")
            if !trailing.isEmpty {
                menu.addItem(.separator())
                for item in trailing { menu.addItem(item) }
            }
            // Customize Menu… ends the menu, after a pinned tile's own rows.
            if !selection { registry.appendCustomizeItem(to: menu, for: .workspaceRow, target: target) }
            if selection { nameSelection(menu, ids, services) }
            menu.themeRows(in: scope)
            return menu
        case .group(let id):
            let target = ActionTargetRef(kind: .workspaceGroup, id: id.rawValue)
            let menu = registry.makeContextMenu(for: .workspaceGroup, target: target)
            let group = model.group(id)
            // cmux.json `workspaceGroups.byCwd`: the group's own rows, after the menu's first group.
            let configured = WorkspaceGroupConfigLook(config: services.settings?.snapshot.workspaceGroups ?? WorkspaceGroupConfig(), machines: services.machines)
                .menuItems(for: group, target: target, registry: registry)
            if !configured.isEmpty {
                var at = menu.items.firstIndex(where: \.isSeparatorItem) ?? menu.items.count
                menu.insertItem(.separator(), at: at)
                for item in configured {
                    at += 1
                    menu.insertItem(item, at: at)
                }
            }
            MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: group?.name ?? "", rename: "workspaceGroup.rename",
                                       current: group?.custom == nil ? group?.color : nil, noColor: group?.tint == GroupTint.none)
            menu.themeRows(in: scope)
            return menu
        case .section(.machine(let machine)) where machine.rawValue == MachineRegistry.localID && SidebarSection.machineCount(model.sections) == 1:
            // This Mac alone: its header is the list's "Projects" title and draws no machine icon; it keeps Share This Mac.
            return SidebarScreenIntentActions.addShareThisMacRow(to: registry.makeContextMenu(for: .sidebarBackground), registry: registry).themeRows(in: scope)
        case .section(.machine(let machine)):
            return machineMenu(machine.rawValue, header: model.sections.first { $0.machine?.id == machine }?.machine, services: services).themeRows(in: scope)
        case .section, .background:
            return registry.makeContextMenu(for: .sidebarBackground).themeRows(in: scope)
        case .newButton: return registry.makeContextMenu(for: .sidebarNew).themeRows(in: scope) // the + button's short list
        case .footer:
            // Show for each piece hidden from the band (cx-wab7m); with none hidden, the sidebar's menu.
            let band = registry.makeContextMenu(for: .sidebarFooter, customize: false)
            if band.items.contains(where: { !$0.isSeparatorItem }) {
                registry.appendCustomizeItem(to: band, for: .sidebarFooter)
                return band.themeRows(in: scope)
            }
            return registry.makeContextMenu(for: .sidebarBackground).themeRows(in: scope)
        case .profile(let id):
            let target = ActionTargetRef(kind: .profile, id: id.rawValue), menu = registry.makeContextMenu(for: .profile, target: target), space = model.profiles.first { $0.id == id }
            MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: space?.name ?? "", rename: "space.rename", current: space?.color, noColor: space?.color == nil) // the group menu's header
            return menu.themeRows(in: scope)
        case .nowPlaying:
            // The media card's rows (u2437): Play/Pause, Picture in Picture (on the tab the card
            // shows), Hide, Hide Until Relaunch, Never Show Media Card.
            let menu = registry.makeContextMenu(for: .nowPlayingCard,
                                                arguments: [PictureInPictureHandlers.cardArgument: .bool(true)])
            menu.themeRows(in: scope)
            return menu
        case .priorityChat(let id):
            // A Priority row: the actions its hover buttons run, on its chat.
            return registry.makeContextMenu(for: .priorityRow, target: SidebarPriorityRowActions.target(id)).themeRows(in: scope)
        case .layoutItem, .layoutSection:
            return nil
        }
    }

    /// A multi-selection's menu says what its rows do to every selected row: Pin pins them when
    /// the menu's target (the first selected row) is unpinned, as the pin action decides, and Mute
    /// mutes them while one plays.
    private static func nameSelection(_ menu: NSMenu, _ ids: [CmuxNextSidebar.WorkspaceID], _ services: AppServices) {
        let workspaces = ids.compactMap { services.workspace(id: $0.rawValue) }
        let pins = workspaces.first.map { !PinCommands(context: AppActionContext(services: services)).isWorkspacePinned($0) } ?? true
        menu.namingWorkspaceSelection(pins: pins, mutes: BrowserTabAudio.audio(of: workspaces, cache: services.cache) != .muted)
    }

    /// The most top-level rows a right-click menu shows (ActionSurfaceParityTests).
    static let topLevelLimit = 12

    /// A machine header's menu: its own (an SSH or Cloud machine's; this
    /// Mac's and a paired server's are the sidebar's), with what every
    /// machine offers (`machineSection`: its icon) after the first group,
    /// or at the end of its Options folder when the top level is full.
    static func machineMenu(_ machine: String, header: SidebarMachine? = nil, services: AppServices) -> NSMenu {
        let registry = services.registry, machines = services.machines
        let target = ActionTargetRef(kind: .machine, id: machine)
        let menu = if machines.sshSession(machine) != nil {
            registry.makeContextMenu(for: .sshMachine, target: target)
        } else if machines.server(machine) != nil || machine == MachineRegistry.localID {
            registry.makeContextMenu(for: .sidebarBackground)
        } else {
            registry.makeContextMenu(for: .cloudMachine, target: target)
        }
        // Its rows join the header's menu, which ends with its own Customize Menu…; its screen rows follow the header's screen button.
        let shared = registry.makeContextMenu(for: .machineSection, target: target, entries: registry.contextMenuEntries(for: .machineSection, removing: SidebarScreenIntentActions.hiddenMenuRows(header)), customize: false)
        let items = shared.items
        shared.removeAllItems()
        guard !items.isEmpty else { return menu }
        // Customize Menu… ends every menu and is not one of its rows (topLevelLimit counts rows).
        if menu.items.filter({ !$0.isSeparatorItem && !ActionRegistry.isCustomizeItem($0) }).count >= Self.topLevelLimit,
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
