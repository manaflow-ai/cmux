#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import CmuxMobileTerminal
import CmuxTelemetryUplink
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Leading toolbar item every root tab shares: the glass `line.3.horizontal`
/// circle that opens the team sidebar.
struct SidebarToolbarItem: ToolbarContent {
    let sidebar: SidebarModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(MobileNavigationText.teams, systemImage: "line.3.horizontal") { sidebar.open() }
                .accessibilityLabel(MobileNavigationText.teams)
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

/// The first tab: the conversation with the main Chief, the tab's root (``ChiefHome``).
struct ChiefScreen: View {
    /// The tab's glyph. The tab bar draws its fill, the Mac's Chief panel's `bubble.left.fill`.
    static let tabSymbol = "bubble.left"
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        NavigationStack(path: $shell.chiefPath) {
            ChiefHome(store: shell.store, macFilter: shell.macFilter,
                      reconnect: shell.live.map { live in { macID in await live.reconnectFeed(macID: macID) } },
                      selectMac: shell.live.map { live in { live.select(macID: $0) } },
                      inviteToTeam: { email in
                          guard let team = shell.store.activeTeam else { return }
                          shell.sendInvite(email: email, to: team)
                      },
                      // The app's connection toast, as Workspaces shows it ("Reconnecting…", "Offline", pairing).
                      linkNotice: { shell.banner.map { PageNotice($0, action: shell.bannerHasAction ? { shell.bannerAction() } : nil) } },
                      openTeams: { shell.sidebar.open() },
                      openSetUp: { shell.navigate([.tab(.workspaces), .workspaces([], rebuild: false)]) },
                      open: { shell.openInChief($0) })
                .agentChatDestinations()
        }
    }
}

/// The Workspaces tab, in one of two containers around the same list and workspace views:
///
/// - `phone` layout (every iPhone screen, iPhone Duo's cover display, a half of its inner display
///   in Split View): the list is the root of a stack and a workspace is pushed over it, full
///   screen, the tab bar hidden.
/// - `wide` layout (regular width and height on iPad or iPhone Duo’s inner display): a split view, the list
///   in a sidebar beside the open workspace as on the Mac. The tab bar (Chief,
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
    /// The list's refresh over its rows has run the quiet bound: "Updating…" in the top toast,
    /// when no connection banner applies (``WorkspacesList/updatingNotice``).
    @State private var listUpdating = false
    /// Workspace pages kept built (`keptLayer`), the newest last.
    @State private var kept: [Workspace] = []
    /// The `workspacePage` each kept page was built for: a page kept off screen keeps its identity.
    @State private var builtAt: [String: Int] = [:]
    /// The kept page's back swipe.
    @State private var keptDrag = KeptPageDrag()
    @Environment(\.scenePhase) private var scenePhase

    private struct CloseNoticeClock: Equatable {
        var id: UUID?
        /// Not in the background: a glance at Control Center (inactive) does not start it over.
        var readable: Bool
    }

    var body: some View {
        #if DEBUG
        let _ = ListApplyProbe.shared.count("ws.screen.body")
        #endif
        container
            // The close notice's time counts from when it can be read (a close in the background waits).
            .task(id: CloseNoticeClock(id: closeNotice?.id, readable: scenePhase != .background)) {
                guard scenePhase != .background, let notice = closeNotice, let lifetime = notice.lifetime else { return }
                try? await Task.sleep(for: lifetime)
                guard !Task.isCancelled else { return }
                clearCloseNotice(notice)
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

    @ViewBuilder private var container: some View {
        if layoutClass == .wide {
            if UIDevice.current.userInterfaceIdiom == .pad {
                // Keep the list beside the detail in portrait as well as landscape.
                split.navigationSplitViewStyle(.balanced)
            } else {
                split
            }
        } else {
            stack
        }
    }

    /// What closed under the person while they were in a workspace (its page went back here):
    /// shown in the list's top toast while no workspace page is open.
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

    private var stack: some View {
        // Read here so a write the shell refuses hands the stack its path again.
        _ = shell.workspacesStackSync
        // Read here, not only in the destination: a new value re-runs this body, so the page
        // that is up gets its new identity even when the path's value stayed the same.
        let page = shell.workspacePage
        let path = Binding(get: { Self.keepsPages ? [] : shell.workspacesPath }, set: { if !Self.keepsPages { shell.workspacesStackWrote($0) } })
        // The open workspace's page is a kept page over the list (`keptLayer`), never pushed: pages
        // pushed over it go in its own stack.
        let keptTop = Self.keepsPages ? shell.workspacesPath.first : nil
        return GeometryReader { proxy in
            ZStack {
                NavigationStack(path: path) {
                    list(selected: nil) { shell.workspacesPath.append($0) }
                        .navigationDestination(for: Workspace.self) { ws in
                            workspace(ws, splitDetail: nil)
                                // Built again when a link or notification shows a workspace over it (`navigate`, `.workspaces`).
                                .id("\(ws.id)#\(page)")
                                .background(StackPageAppearance { shell.workspacesStackShowed(ws.id) })
                        }
                        .toolbar {
                            // WorkspacesList owns the title and the Mac chip row.
                            SidebarToolbarItem(sidebar: shell.sidebar)
                        }
                        .cmuxMobileBanner(banner, retry: bannerAction, onDismiss: closeNoticeDismiss)
                        .onChange(of: banner?.kindCode, initial: true) { _, kind in Self.bannerOnTimeline(kind) }
                }
                .modifier(KeptPageParallax(covered: keptTop != nil, width: proxy.size.width, drag: keptDrag))
                .accessibilityHidden(keptTop != nil)
                if Self.keepsPages { keptLayer(top: keptTop, page: page, width: proxy.size.width) }
            }
            .animation(theme.motion.smooth.animation.unlessReduceMotion, value: keptTop?.id)
        }
        .onChange(of: keptTop.map { "\($0.id)#\(page)" }, initial: true) { _, _ in
            // The page shown stays built when it is left, the newest last: shown again, it only slides in.
            guard let keptTop else { return }
            builtAt[keptTop.id] = page
            kept.removeAll { $0.id == keptTop.id }
            kept.append(keptTop)
            if kept.count > Self.keptLimit { kept.removeFirst(kept.count - Self.keptLimit) }
            shell.workspacesStackShowed(keptTop.id)
        }
        // Another team's pages are not kept (its workspaces left the list).
        .onChange(of: shell.store.activeTeam?.id) { _, _ in kept.removeAll { $0.id != keptTop?.id } }
    }

    /// Workspace pages stay built over the list (`kept`) instead of being pushed: a push builds the page
    /// inside its first frame (120 to 230 ms on an iPhone 17 Pro simulator, the chat bench's `open` pass,
    /// 2026-12-16), a kept page shown again only slides in. `CMUX_MOBILE_KEPT_PAGES=0` pushes them (A/B).
    static let keepsPages = ProcessInfo.processInfo.environment["CMUX_MOBILE_KEPT_PAGES"] != "0"
    /// The pages kept: the one up and the one left before it (a page holds its tabs and transcripts).
    static let keptLimit = 2

    private func keptLayer(top: Workspace?, page: Int, width: CGFloat) -> some View {
        // Kept pages whose workspace closed are let go; the page up handles its own close.
        var pages = kept.filter { $0.id != top?.id && shell.store.workspace(id: $0.id) != nil }
        // A page not built yet is built off screen first and slides in on the next update, as a push
        // lays its page out before moving it: built in place under the slide, a loading transcript's
        // rows moved 36 to 45 pt after they first stood (the chat bench's cold opens).
        let showing = top.flatMap { top in kept.contains(where: { $0.id == top.id }) ? top : nil }
        if let top { pages.append(top) }
        return ZStack {
            ForEach(pages, id: \.id) { ws in
                let up = ws.id == showing?.id
                keptPage(ws, up: up)
                    .id("\(ws.id)#\(up ? page : builtAt[ws.id] ?? page)")
                    .modifier(KeptPageSlide(shown: up, width: width, drag: keptDrag))
                    .allowsHitTesting(up)
                    .accessibilityHidden(!up)
                    .zIndex(ws.id == top?.id ? 1 : 0)
            }
        }
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: showing?.id)
    }

    /// A kept page: its own stack, holding what is pushed over it (`workspacesPath` past its first).
    private func keptPage(_ ws: Workspace, up: Bool) -> some View {
        let over = Binding(get: { up ? Array(shell.workspacesPath.dropFirst()) : [] },
                           set: { if up { shell.workspacesStackWrote([shell.workspacesPath.first ?? ws] + $0) } })
        let control = KeptPageControl(shown: up, close: {
            guard shell.workspacesPath.first?.id == ws.id else { return }
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { shell.workspacesPath = [] }
        }, drag: keptDrag)
        return NavigationStack(path: over) {
            workspace(ws, splitDetail: nil, kept: control)
                #if DEBUG
                .background(KeptPageShownProbe(shown: up))
                #endif
                .navigationDestination(for: Workspace.self) { pushed in
                    workspace(pushed, splitDetail: nil)
                        .background(StackPageAppearance { shell.workspacesStackShowed(pushed.id) })
                }
        }
    }

    private var split: some View {
        let open = shell.workspacesPath.last
        // As in the stack: a page code shows over the open one is built again in place.
        let page = shell.workspacePage
        return NavigationSplitView(columnVisibility: $columns) {
            list(selected: open?.id) { shell.workspacesPath = [$0] }
                .toolbar {
                    SidebarToolbarItem(sidebar: shell.sidebar)
                }
                // The workspace page's top row has the list's toggle (`WorkspaceSplitDetail`), where
                // it stays as the list shows and hides; the split's own toggle in the list's bar was
                // a second one beside it.
                .toolbar(removing: .sidebarToggle)
                .cmuxMobileBanner(banner, retry: bannerAction, onDismiss: closeNoticeDismiss)
                .onChange(of: banner?.kindCode, initial: true) { _, kind in Self.bannerOnTimeline(kind) }
        } detail: {
            if let open {
                NavigationStack {
                    workspace(open, splitDetail: WorkspaceSplitDetail(
                        listShown: Binding(get: { columns != .detailOnly },
                                           set: { columns = $0 ? .all : .detailOnly }),
                        close: { shell.workspacesPath = [] }))
                }
                // Another workspace is a new page (its own source), as a push is; so is the same one
                // shown again by code (`navigate`, `.workspaces`).
                .id("\(open.id)#\(page)")
            } else if UIDevice.current.userInterfaceIdiom == .pad && !shell.store.hasActiveWorkspaces {
                // The list owns connection, loading and retry. Wait for a selectable
                // row before asking someone to choose a workspace.
                EmptyState(symbol: "square.stack.3d.up", title: "Workspaces",
                           message: "Workspace tabs will appear here.")
                    .background(theme.colors.bg.color.ignoresSafeArea())
            } else {
                EmptyState(symbol: "square.stack.3d.up", title: "No Workspace Selected",
                           message: "Choose a workspace in the list.")
                    .background(theme.colors.bg.color.ignoresSafeArea())
            }
        }
        // The split is the wide layout's container only; the stack is its compact form. As iPhone
        // Duo folds, SwiftUI kept updating the split for a moment in the compact width and
        // collapsed it into a stack of its own, holding the open workspace's page. The real stack,
        // built in the same pass, could not take that page, and SwiftUI wrote the empty path back:
        // the fold ended on the list (about 1 fold in 10). The collapse also left the list's bar
        // buttons, empty, in the cover display's floating bar. Kept regular, it never collapses.
        .environment(\.horizontalSizeClass, .regular)
        // A workspace can also close in a narrow iPad stack while this split is unmounted.
        .onChange(of: open == nil, initial: UIDevice.current.userInterfaceIdiom == .pad) { _, empty in
            if empty, columns == .detailOnly { columns = .all }
        }
        // The bar's Search tab opens the list's search: a hidden list shows for it.
        .onChange(of: shell.workspacesSearchRequest) { _, _ in
            if columns == .detailOnly { columns = .all }
        }
    }

    /// One toast over the list, in both containers: what closed under the person (the workspace
    /// they were in, T50) is said once, first; then a connection banner ("Reconnecting…",
    /// "Offline", pairing), which wins over "Updating…", which says only that the rows are being
    /// read again.
    private var banner: ConnectionBannerState? {
        closeNotice?.bannerState ?? shell.banner ?? (listUpdating ? ConnectionBannerState.updating(id: "workspaces.updating") : nil)
    }

    /// The Workspaces toast on the session timeline: `banner_shown` with which one (a fixed word, never its
    /// text) and why, `banner_hidden` with how long it was up.
    static func bannerOnTimeline(_ kind: String?) {
        SessionTimeline.shared.setShown("banner", state: kind.map(TimelineWord.id))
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
            openAccount: { shell.navigate([.tab(.settings), .settings([.account])]) },
            terminal: shell.terminalTabs,
            filter: shell.macFilter,
            selectedWorkspaceID: selected,
            updating: $listUpdating,
            searchRequest: shell.workspacesSearchRequest,
            open: open
        )
            .background(theme.colors.bg.color.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            // The list's own bar (title, Teams, New Workspace), back after the workspace page that
            // hides it, however the page opened (a tap, a link, the launch restore; Aziz 2026-12-04).
            .navigationBarOwned(.visible)
    }

    /// A workspace's page: pushed (`splitDetail` nil) or beside the list.
    private func workspace(_ ws: Workspace, splitDetail: WorkspaceSplitDetail?, kept: KeptPageControl? = nil) -> some View {
        WorkspaceScreen(store: shell.store, workspaceID: ws.id, terminal: shell.terminalTabs, creator: shell.creator,
                        openWorkspace: { shell.show(workspace: $0) }, screenSharing: shell.screenSharing,
                        splitDetail: splitDetail, kept: kept)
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

#if DEBUG
/// The chat bench's `open` pass binds to a transcript as it appears; a kept page shown again never
/// appears to UIKit, so it says so here (the transcript in its stack rebinds).
struct KeptPageShownProbe: UIViewControllerRepresentable {
    let shown: Bool
    final class Controller: UIViewController { var shown = false }
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        defer { controller.shown = shown }
        guard shown, !controller.shown, let stack = controller.navigationController else { return }
        NotificationCenter.default.post(name: Notification.Name("cmux.chatbench.pageShown"), object: stack)
    }
}
#endif

#endif
