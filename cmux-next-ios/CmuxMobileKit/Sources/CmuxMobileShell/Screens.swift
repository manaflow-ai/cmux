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
                } else if case let .cloud(conversation) = route, CloudGate.enabled {
                    shell.homePath.append(conversation)
                }
            }) {
                SidebarToolbarItem(sidebar: shell.sidebar)
                // Cloud chats: none on the iPhone for now (CloudGate).
                if CloudGate.enabled {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Cloud chats", systemImage: "cloud") {
                            shell.cloudChats = ShellModel.CloudChatsPresentation(attention: nil)
                        }
                    }
                }
            }
            .agentChatDestinations()
        }
    }
}

/// The Workspaces tab, in one of two containers around the same list and workspace views:
///
/// - `phone` layout (every iPhone screen, iPhone Duo's cover display, a half of its inner display
///   in Split View): the list is the root of a stack and a workspace is pushed over it, full
///   screen, the tab bar hidden.
/// - `wide` layout (regular width and height: iPhone Duo's inner display): a split view, the list
///   in a sidebar beside the open workspace as on the Mac. The tab bar (Home with Chief,
///   Workspaces, Settings) stays, in the display's side bar; the page's Back is the sidebar
///   toggle (``WorkspaceSplitDetail``). A split view, not a custom pair of columns: the system
///   evens its columns when the device folds, so nothing sits on the hinge, and in portrait
///   (669 pt) it lays the list over the workspace instead of beside it, as Files does, so a
///   terminal keeps the display's width.
///
/// Both read and write `shell.workspacesPath` (the open workspace is its last element), so a fold
/// or unfold keeps the open workspace on screen.
struct WorkspacesScreen: View {
    let shell: ShellModel
    /// Regular width and height (``CmuxMobileLayoutClass``): an iPhone turned to landscape for a
    /// Mac's screen is regular × compact at most and keeps the stack.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    /// The split's sidebar: shown, or hidden by the page's sidebar toggle. DEBUG captures start
    /// it hidden with `-cmux-mobile-workspaces-list-hidden`.
    @State private var columns: NavigationSplitViewVisibility = Self.initialColumns

    var body: some View {
        if layoutClass == .wide {
            split
        } else {
            stack
                .newTaskButton(creator: shell.creator, store: shell.store, atRoot: shell.workspacesPath.isEmpty,
                               started: { shell.startedTask($0) })
        }
    }

    private var stack: some View {
        @Bindable var shell = shell
        return NavigationStack(path: $shell.workspacesPath) {
            list(selected: nil) { shell.workspacesPath.append($0) }
                .navigationDestination(for: Workspace.self) { ws in
                    workspace(ws, splitDetail: nil)
                }
                .toolbar {
                    // WorkspacesList owns the title and the Mac chip row.
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                .cmuxMobileBanner(shell.banner, retry: shell.bannerHasAction ? { shell.bannerAction() } : nil)
        }
    }

    private var split: some View {
        let open = shell.workspacesPath.last
        let compactColumn = Binding(get: { Self.compactColumn(open: open) }, set: { _ in })
        return NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: compactColumn) {
            list(selected: open?.id) { shell.workspacesPath = [$0] }
                .toolbar {
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                .cmuxMobileBanner(shell.banner, retry: shell.bannerHasAction ? { shell.bannerAction() } : nil)
                // The list is always the split's root: New Task stays with it.
                .newTaskButton(creator: shell.creator, store: shell.store, atRoot: true,
                               started: { shell.startedTask($0) })
        } detail: {
            if let open {
                NavigationStack {
                    workspace(open, splitDetail: WorkspaceSplitDetail(
                        listShown: Binding(get: { columns != .detailOnly },
                                           set: { columns = $0 ? .all : .detailOnly }),
                        close: { shell.workspacesPath = [] }))
                }
                // Another workspace is a new page (its own source), as a push is.
                .id(open.id)
            } else {
                EmptyState(symbol: "square.stack.3d.up", title: "No Workspace Selected",
                           message: "Choose a workspace in the list.")
                    .background(theme.colors.bg.color.ignoresSafeArea())
            }
        }
    }

    /// The list, as both containers show it; `selected` is the workspace open beside it.
    private func list(selected: String?, open: @escaping (Workspace) -> Void) -> some View {
        WorkspacesList(
            store: shell.store, creator: shell.creator, accountEmail: shell.auth.user?.email,
            reconnect: shell.live.map { live in
                { macID in live.retry(macID: macID) }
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
            terminal: shell.terminalTabs,
            filter: shell.macFilter,
            selectedWorkspaceID: selected,
            open: open
        )
            .background(theme.colors.bg.color.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
    }

    /// A workspace's page: pushed (`splitDetail` nil) or beside the list.
    private func workspace(_ ws: Workspace, splitDetail: WorkspaceSplitDetail?) -> some View {
        WorkspaceScreen(store: shell.store, workspaceID: ws.id, terminal: shell.terminalTabs, creator: shell.creator,
                        openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing,
                        splitDetail: splitDetail)
    }

    /// The column the split keeps on top when it collapses: the open workspace, else the list.
    /// It collapses as iPhone Duo folds, before the stack replaces it, and the cover display's
    /// floating bar takes the top column's bar buttons. With the list on top it took the list's
    /// three (Teams, the Mac filter, New Workspace) and kept them, empty, under the workspace's
    /// composer once the stack was in (about 1 fold in 8). The workspace page has none. The
    /// stack decides what shows after that.
    static func compactColumn(open: Workspace?) -> NavigationSplitViewColumn {
        open == nil ? .sidebar : .detail
    }

    private static var initialColumns: NavigationSplitViewVisibility {
        #if DEBUG
        if CommandLine.arguments.contains("-cmux-mobile-workspaces-list-hidden") { return .detailOnly }
        #endif
        return .all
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
