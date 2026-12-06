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
            // Home's own bar, back after a page that hides it (Chief's conversation), however it opened.
            .navigationBarOwned(.visible)
        }
    }
}

struct WorkspacesScreen: View {
    let shell: ShellModel
    /// The list's refresh over its rows has run the quiet bound: "Updating…" in the top toast,
    /// when no connection banner applies (``WorkspacesList/updatingNotice``).
    @State private var listUpdating = false
    @Environment(\.scenePhase) private var scenePhase

    private struct CloseNoticeClock: Equatable {
        var id: UUID?
        /// Not in the background: a glance at Control Center (inactive) does not start it over.
        var readable: Bool
    }

    var body: some View {
        list
    }

    /// What closed under the person while they were in a workspace (its page went back here):
    /// shown in the list's top toast while the list is the screen.
    private var closeNotice: CloseNotice? {
        guard shell.workspacesPath.isEmpty, let notice = shell.store.closeNotice else { return nil }
        // While the Mac it closed on is not linked, the connection's line comes first (the notice
        // waits under it): a notice never hides that the Mac went away.
        if shell.banner != nil, let mac = notice.macID, shell.store.macConnection[mac] != .connected { return nil }
        return notice
    }

    private func clearCloseNotice(_ notice: CloseNotice) {
        guard shell.store.closeNotice?.id == notice.id else { return }
        withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) { shell.store.closeNotice = nil }
    }

    /// The top toast's button: the close notice's Copy Text, else the connection banner's.
    private var bannerAction: (() -> Void)? {
        if let notice = closeNotice {
            guard notice.draft != nil else { return nil }
            return {
                notice.copyDraft()
                clearCloseNotice(notice)
            }
        }
        return shell.bannerHasAction ? { shell.bannerAction() } : nil
    }

    private var closeNoticeDismiss: (() -> Void)? {
        guard let notice = closeNotice else { return nil }
        return { clearCloseNotice(notice) }
    }

    private var list: some View {
        @Bindable var shell = shell
        // Read here, not only in the destination: a new value re-runs this body, so the page
        // that is up gets its new identity even when the path's value stayed the same.
        let page = shell.workspacePage
        return NavigationStack(path: $shell.workspacesPath) {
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
                openAccount: { shell.navigate([.tab(.settings), .settings([.account])]) },
                terminal: shell.terminalTabs,
                filter: shell.macFilter,
                updating: $listUpdating
            ) { shell.workspacesPath.append($0) }
                .background(theme.colors.bg.color.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                // The list's own bar (title, Teams, New Workspace), back after the workspace page that
                // hides it, however the page opened (a tap, a link, the launch restore; Aziz 2026-12-04).
                .navigationBarOwned(.visible)
                .navigationDestination(for: Workspace.self) { ws in
                    WorkspaceScreen(store: shell.store, workspaceID: ws.id, terminal: shell.terminalTabs, creator: shell.creator,
                                    openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing)
                        // Built again when a link or notification shows a workspace over it (`navigate`, `.workspaces`).
                        .id("\(ws.id)#\(page)")
                }
                .toolbar {
                    // WorkspacesList owns the title and the Mac chip row.
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                // One toast: what closed under the person (the workspace they were in, T50) is said
                // once, first; then a connection banner ("Reconnecting…", "Offline", pairing), which
                // wins over "Updating…", which says only that the rows are being read again.
                .cmuxMobileBanner(closeNotice?.bannerState
                                    ?? shell.banner ?? (listUpdating ? ConnectionBannerState.updating(id: "workspaces.updating") : nil),
                                  retry: bannerAction, onDismiss: closeNoticeDismiss)
                // Its time counts from when it can be read (a close in the background waits).
                .task(id: CloseNoticeClock(id: closeNotice?.id, readable: scenePhase != .background)) {
                    guard scenePhase != .background, let notice = closeNotice, let lifetime = notice.lifetime else { return }
                    try? await Task.sleep(for: lifetime)
                    guard !Task.isCancelled else { return }
                    clearCloseNotice(notice)
                }
        }
        // The list is the screen again: no workspace page is up (one left under a page pushed
        // over it, then popped to the list with it, never said so itself). A closed workspace's
        // held row goes once the pop has shown the list (`releaseHeldClosedRows`).
        .onChange(of: shell.workspacesPath.isEmpty) { _, isEmpty in
            guard isEmpty else { return }
            shell.store.workspaceOnScreen = nil
            guard !shell.store.heldClosedRows.isEmpty else { return }
            let store = shell.store
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                guard shell.workspacesPath.isEmpty else { return }
                withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) { store.releaseHeldClosedRows() }
            }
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
