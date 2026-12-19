import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSidebar
import Observation

/// Footer controls for the workspace's effective browser profile (workspace, room, default).
/// The signed-in account takes precedence over the browser avatar and supplies Sign Out.
@MainActor struct SidebarProfileControl {
    let services: AppServices
    /// The sidebar's window: its room (`profileID`, observed) gives the avatar's room default.
    weak var state: WindowState?

    /// Keeps `model.profileAvatar` current and gives `sidebar` its menu.
    func install(model: SidebarModel, sidebar: SidebarView) {
        sidebar.profileMenuProvider = { [weak model] in model.map { menu(workspace: $0.activeWorkspaceID?.rawValue) } }
        // The footer's spaces strip marks the spaces other windows show (design/spaces.md "The switcher (PR 3)").
        sidebar.spaceWindowMarks.install(source: services.windows) { [weak state] in state?.id }
        let control = self
        sidebar.bindLive(settings: { [services] in services.settings }, team: { [services] in
            services.home.contacts().filter { $0.source == .team }.map { ($0.id.rawValue, $0.name) }
        }, readStatus: { [services] in
            guard let summary = try await QuitAgents.warm(services).value?.here().summary else { return nil }
            return .init(phase: .init(rawValue: summary.sync.rawValue), pendingEdits: summary.pendingEdits, others: summary.others, agents: summary.agents)
        }, open: { [services] in _ = services.registry.perform("home.messageTo", invocation: ActionInvocation(arguments: ["to": .string($0)])) })
        // Seed the first frame from the window's workspace before the selection pass runs.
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
        SidebarAccount.addRows(to: menu, account: SidebarAccount(services.cloud.auth), registry: services.registry, accountFirst: services.settings?.snapshot.sidebarSections.profileMenuStyle == .account)
        return menu
    }
}
