import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSidebar

/// The space menu's own action and lists (SIDEBAR-FOOTER-AND-SPACE-MENU F3):
/// New Group in a space, and the browser profiles its Set Browser Profile
/// submenu offers. The other rows are the room and browser profile actions.
enum RoomMenuHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("space.newGroup", requires: DaemonCapability.profiles.rawValue, daemon: context.services.machines.local, run: { invocation in
            try context.requireRooms()
            let room = try context.room(invocation)
            guard let state = context.activeWindow?.state else { throw ActionFailure.invalidTarget(RefusalStrings.noWindowOpen) }
            if state.profileID != room.id {
                // A group is made where the window shows it; only the user
                // may move the window to another space (automation never
                // changes what a window shows).
                guard invocation.origin == .user else { throw ActionFailure.invalidTarget(RoomMenuStrings.spaceNotShown) }
                context.services.windows.switchProfile(room.id, in: state)
            }
            let name = invocation["name"]?.stringValue ?? ""
            // A person gets the new group's name editor; the group goes if it
            // is still empty when the editor closes (cx-rcby). Automation keeps it.
            if invocation.origin == .user, name.isEmpty { return try context.sidebar().groupFlow.newEmptyGroup(name: name) }
            try context.sidebar().handle(.createGroup(.make(), name: name, color: SidebarGroup.newTint(in: try context.sidebar().model.sections), workspaces: []))
        })
        let targets = PaletteSourcesBridge.targetSource(context.services)
        registry.targetChoices = { [weak services = context.services] action, kind, target in
            guard let services else { return nil }
            if action == "moveWorkspaceToGroup", let ws = try? context.workspace(ActionInvocation(target: target)).model, let sections = try? WorkspaceVerbHandlers.sidebar(showing: ws, context).model.sections {
                return ActionTargetChoices(cases: SidebarEdits.joinableGroups(for: CmuxNextSidebar.WorkspaceID(ws.id), in: sections).map { ActionEnumCase(value: $0.id.rawValue, title: SidebarGroup.named($0.name)) }) }
            // Add Tab to Group lists only the groups the right-clicked tab can join (its machine's, not its own);
            // its submenu then ends with Add Tab to New Group (ContextMenuEssentials.choiceTrailers).
            if action == "tabGroup.addTab", let target, target.kind == .tab, let (tab, pane) = context.targetTab(target.id, ActionInvocation(target: target)) {
                return ActionTargetChoices(cases: TabGroupWrites.joinable(by: tab, in: services.daemon(for: pane).store).map {
                    ActionEnumCase(value: $0.id.rawValue, title: $0.name.isEmpty ? ScreenStrings.untitledGroup : $0.name) })
            }
            let cases = targets.targets(of: kind, for: action).map { ActionEnumCase(value: $0.id, title: $0.title) }
            return ActionTargetChoices(cases: cases, current: current(action, target: target, services))
        }
    }

    /// The checked row: the space's browser profile (Default when unset).
    @MainActor
    static func current(_ action: ActionID, target: ActionTargetRef?, _ services: AppServices) -> String? {
        guard action == "browserProfile.setSpaceDefault", let target, target.kind == .profile,
              let room = services.machines.local.store.profile(ProfileID(rawValue: target.id)) else { return nil }
        return room.browserProfileID?.rawValue ?? BrowserProfileRecord.defaultID
    }
}

/// Strings of the space menu handlers (Resources/Rooms.xcstrings).
nonisolated enum RoomMenuStrings {
    static var spaceNotShown: String {
        String(localized: "rooms.refusal.spaceNotShown", defaultValue: "the space is not shown in the active window; switch to it first",
               table: "Rooms", bundle: .module.inAppLanguage)
    }
}
