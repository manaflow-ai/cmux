import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSidebar
import Observation

/// The sidebar's profile control (SIDEBAR-FOOTER-AND-SPACE-MENU amendment
/// 2): the current profile's avatar on the footer's account item
/// (`SidebarModel.profileAvatar`), and the one profile menu its click opens.
/// The current profile is the browser profile new tabs of the selected
/// workspace get (workspace, then space, then Default); real profile
/// switching and creating are a later lane. Signed in, the control shows the
/// cmux user instead and the menu says who it is, with Sign Out (#17601).
@MainActor struct SidebarProfileControl {
    let services: AppServices
    /// The sidebar's window: its room (`profileID`, observed) gives the avatar's room default.
    weak var state: WindowState?

    /// Keeps `model.profileAvatar` current and gives `sidebar` its menu.
    func install(model: SidebarModel, sidebar: SidebarView) {
        sidebar.profileMenuProvider = { [weak model] in model.map { menu(workspace: $0.activeWorkspaceID?.rawValue) } }
        // The footer's spaces strip marks the spaces other windows show (design/spaces.md "The switcher (PR 3)").
        sidebar.spaceWindowMarks.install(source: services.windows) { [weak state] in state?.id }
        let control = self; sidebar.bindLive(settings: { [services] in services.settings }, team: { [services] in services.home.contacts().filter { $0.source == .team }.map { ($0.id.rawValue, $0.name) } }, open: { [services] in _ = services.registry.perform("home.messageTo", invocation: ActionInvocation(arguments: ["to": .string($0)])) })
        // The first value now, so the window's first frame draws the avatar at its size, never the account glyph it
        // replaced a turn later (the relaunch bench's `SidebarAvatarView shown` in every window). The window's shown
        // workspace stands in for the sidebar's active one, which the selection pass sets later in this turn.
        let first = shown(workspace: model.activeWorkspaceID?.rawValue ?? state?.workspaceID)
        AccountAvatarImages.shared.load(first.picture)
        if model.profileAvatar != first.avatar { model.profileAvatar = first.avatar }
        // task-owner: ends with the model (the window's sidebar); event-driven (Observation)
        Task { [weak model] in
            for await shown in ObservationStream({ [weak model] in control.shown(workspace: model?.activeWorkspaceID?.rawValue) }) {
                guard let model else { return }
                AccountAvatarImages.shared.load(shown.picture) // the fetch starts here, outside the tracked read
                if model.profileAvatar != shown.avatar { model.profileAvatar = shown.avatar }
            }
        }
    }

    func shown(workspace: String?) -> (avatar: SidebarAvatar, picture: String?) {
        (Self.avatar(profile: avatar(workspace: workspace), account: SidebarAccount(services.cloud.auth)), services.cloud.auth.user?.profileImageURL)
    }

    func avatar(workspace: String?) -> SidebarAvatar {
        let profiles = services.browserProfiles
        let id = profiles.effectiveProfile(forWorkspace: workspace, room: state?.profileID)
        let record = profiles.record(id)
        return SidebarAvatar(name: record?.name ?? profiles.displayName(id), color: record?.color.flatMap(GroupColor.init(rawValue:)))
    }

    /// The control's avatar: the signed-in user's, else the current profile's.
    static func avatar(profile: SidebarAvatar, account: SidebarAccount?) -> SidebarAvatar {
        account?.avatar ?? profile
    }

    func menu(workspace: String?) -> NSMenu {
        let avatar = avatar(workspace: workspace)
        let menu = ProfileMenuBuilder(registry: services.registry).make(profile: ProfileMenuProfile(name: avatar.name), avatar: avatar.image(diameter: Double(Metrics.smallIconSize)))
        SidebarAccount.addRows(to: menu, account: SidebarAccount(services.cloud.auth), registry: services.registry, backend: services.cloud.configuration.backendLabel, accountFirst: services.settings?.snapshot.sidebarSections.profileMenuStyle == .account)
        if let item = services.chiefMini.menuItem() {
            let settingsIndex = menu.items.firstIndex { ActionRegistry.menuRun(of: $0)?.id == "openSettings" }
            menu.insertItem(item, at: settingsIndex ?? menu.items.count)
        }
        return menu
    }
}
