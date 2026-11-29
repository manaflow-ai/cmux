#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import CmuxMobileTerminal
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Leading toolbar item every root tab shares: the glass `line.3.horizontal`
/// circle that opens the team sidebar.
struct SidebarToolbarItem: ToolbarContent {
    let sidebar: SidebarModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Teams", systemImage: "line.3.horizontal") { sidebar.open() }
                .accessibilityLabel("Teams")
        }
    }
}

/// Centered toolbar title in `screenTitle`.
struct ScreenTitle: ToolbarContent {
    let title: LocalizedStringKey

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Text(title).font(theme.type.screenTitle).foregroundStyle(theme.colors.label)
        }
    }
}

struct HomeScreen: View {
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        NavigationStack(path: $shell.homePath) {
            ConversationsHome(store: shell.store, macFilter: shell.macFilter,
                              reconnect: shell.live.map { live in { macID in await live.reconnectFeed(macID: macID) } },
                              selectMac: shell.live.map { live in { live.select(macID: $0) } },
                              inviteToTeam: { email in
                                  guard let team = shell.store.activeTeam else { return }
                                  shell.sendInvite(email: email, to: team)
                              }, open: { route in
                if let chief = route.chiefRoute {
                    shell.homePath.append(chief)
                } else if case let .agent(destination) = route {
                    shell.homePath.append(destination)
                } else if case let .mac(conversation) = route {
                    shell.homePath.append(conversation)
                } else if case let .cloud(conversation) = route {
                    shell.homePath.append(conversation)
                }
            }) {
                SidebarToolbarItem(sidebar: shell.sidebar)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cloud chats", systemImage: "cloud") {
                        shell.cloudChats = ShellModel.CloudChatsPresentation(attention: nil)
                    }
                }
            }
            .agentChatDestinations()
        }
    }
}

struct WorkspacesScreen: View {
    let shell: ShellModel

    var body: some View {
        list
    }

    /// The shell's banner, less a link chip ("Mac offline", "Can't reach") while the list's Mac
    /// panel says the same with its last-seen time and Retry (cmux#52200 walk: the chip sat over
    /// the panel's icon). A banner with words to read (pairing, signed out) still shows.
    private var workspacesBanner: ConnectionBannerState? {
        guard let banner = shell.banner else { return nil }
        if banner.chip != nil, shell.workspacesPath.isEmpty, shell.workspacesMacPanelShown { return nil }
        return banner
    }

    private var list: some View {
        @Bindable var shell = shell
        return NavigationStack(path: $shell.workspacesPath) {
            WorkspacesList(
                store: shell.store, creator: shell.creator, accountEmail: shell.auth.user?.email,
                reconnect: shell.live.map { live in
                    { macID in live.recover(macID: macID) }
                },
                linking: shell.live.map { live in
                    MacLinking(link: { live.select(macID: $0) }, canLink: { live.canLink(macID: $0) },
                               isLinkTarget: { live.isLinked(macID: $0) })
                },
                refresh: shell.live.map { live in { await live.refreshWorkspaces() } } ?? Self.rigRefresh,
                retryLoad: { await shell.retryWorkspaces() },
                switchTeam: { shell.switchTeam(to: $0) },
                openAccount: {
                    shell.tab = .settings
                    shell.settingsPath = [.account]
                },
                filter: shell.macFilter,
                macPanelShown: { shown in if shell.workspacesMacPanelShown != shown { shell.workspacesMacPanelShown = shown } },
                rememberedWorkspaceID: shell.lastWorkspaceID
            ) { shell.workspacesPath.append($0) }
                .background(theme.colors.bg.color.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: Workspace.self) { ws in
                    WorkspaceScreen(store: shell.store, workspaceID: ws.id, terminal: shell.terminalTabs, creator: shell.creator,
                                    openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing)
                }
                .toolbar {
                    // WorkspacesList owns the title and the Mac chip row.
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                .cmuxMobileBanner(workspacesBanner, retry: shell.bannerHasAction ? { shell.bannerAction() } : nil)
        }
    }

    /// Mock mode has no live refresh; the pull-to-refresh rig gives the list one
    /// (`CMUX_MOBILE_LIST_REFRESH_SECONDS`, DEBUG and Demo builds only).
    private static var rigRefresh: (() async -> Void)? {
        #if DEBUG
        ListStressSettings.shared.refreshSeconds.map { seconds in { try? await Task.sleep(for: .seconds(seconds)) } }
        #else
        nil
        #endif
    }
}

#endif
