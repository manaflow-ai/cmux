#if os(iOS)
import CmuxMobileBilling
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import CmuxMobileOnboarding
import CmuxMobileScreenSharing
import CmuxMobileSettings
import CmuxMobileVoice
import CmuxMobileWorkspaces
import CmuxMobileSupport
import CmuxMobileTerminal
import SwiftUI
import OSLog
import UIKit

/// Chief, Workspaces, Feed, Settings, and Search apart at the bar's trailing end; the Feed only while ``FeedGate`` allows it
/// (``ShellModel/feedEnabled``, a DEV build's `features.feed` switch). The selected tab is
/// `label` (neutral accent), never blue. The bar stays fully visible while
/// content scrolls: it never minimizes to the selected tab's pill. Whether it
/// shows at all is ``ShellModel/showsTabBar(on:layout:)``, set here on each tab's
/// content, outside its stack.
struct ShellTabs: View {
    let shell: ShellModel
    /// The DEV switch `features.feed` (``FeedGate``): flipping it shows or hides the tab live.
    /// Release builds ignore it.
    @AppStorage(FeedGate.devSwitch.key) private var feedSwitch = ""
    /// `wide` puts the open workspace beside the list (`WorkspacesScreen`), so the bar stays.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass

    var body: some View {
        @Bindable var shell = shell
        TabView(selection: $shell.tab) {
            // The main Chief's conversation (``ChiefScreen``). Its glyph is the Mac's Chief mark
            // (the Chief panel's `bubble.left.fill`; a tab bar draws the fill variant itself), not
            // Home's house: the tab is a conversation now, no longer a Home list.
            Tab("Chief", systemImage: ChiefScreen.tabSymbol, value: RootTab.chief) {
                ChiefScreen(shell: shell)
                    .modifier(TabBarVisibility(shell: shell, tab: .chief))
                    .modifier(TabBarProbeHost())
            }
            Tab("Workspaces", systemImage: "square.stack.3d.up", value: RootTab.workspaces) {
                // New Workspace floats over the list (`WorkspaceComposeButton`).
                WorkspacesScreen(shell: shell)
                    .modifier(TabBarVisibility(shell: shell, tab: .workspaces))
                    .modifier(TabBarProbeHost())
            }
            .badge(shell.tabBadges.workspaces)
            if shell.feedEnabled {
                Tab("Feed", systemImage: "bubble.left.and.text.bubble.right", value: RootTab.feed) {
                    FeedTabContent(shell: shell)
                        .modifier(TabBarVisibility(shell: shell, tab: .feed))
                        .modifier(TabBarProbeHost())
                }
                .badge(shell.tabBadges.feed)
            }
            Tab("Settings", systemImage: "gearshape", value: RootTab.settings) {
                SettingsTabContent(shell: shell)
                .modifier(TabBarVisibility(shell: shell, tab: .settings))
                .modifier(TabBarProbeHost())
            }
            // The search role, drawn apart at the bar's trailing end (with
            // `tabViewSearchActivation(.searchTabSelection)` below); while it is selected the bar
            // gives way to the search field (``SearchTabContent``).
            Tab("Search", systemImage: "magnifyingglass", value: RootTab.search, role: .search) {
                SearchTabContent(shell: shell)
                    .modifier(TabBarVisibility(shell: shell, tab: .search))
                    .modifier(TabBarProbeHost())
            }
        }
        .tabBarMinimizeBehavior(.never)
        // Picking the Search tab activates its field. It is also what draws the tab apart, bottom
        // right: without it iOS 27 lays Search out inline as one more tab (checked on an iOS 27.2
        // simulator, 2026-12-13).
        .tabViewSearchActivation(.searchTabSelection)
        .onChange(of: feedSwitch) { _, value in shell.feedEnabled = FeedGate.isEnabled(stored: value.isEmpty ? nil : value) }
        // From launch, before a restore or a notification opens a workspace.
        .onChange(of: layoutClass, initial: true) { _, layout in shell.workspacesSplit = layout == .wide }
        .cmuxMobileTint()
        .cmuxMobileSensoryFeedback(.selection, trigger: shell.tab)
        // A closed ask's notification leaves Notification Center; only when an ask opens or
        // closes, or the Feed finishes reading its Macs.
        .task(id: NeedsYouNotices.key(FeedStore.shared)) { await NeedsYouNotices.sync(FeedStore.shared) }
    }
}

/// The UI tests' tab bar probe (``TabBarProbe``) in a tab's content, outside
/// its stack; nothing outside DEBUG builds launched with its argument.
private struct TabBarProbeHost: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        content.overlay(alignment: .topLeading) { TabBarProbe() }
        #else
        content
        #endif
    }
}

/// The Settings tab's content, for the same reason as ``FeedTabContent``: `ShellTabs` re-renders
/// with each badge change (``TabBadges``), and a Settings screen built there takes closures, which
/// SwiftUI cannot compare, so the whole Settings list would be evaluated again each time. Built
/// here, from the shell model alone, it runs only when what it reads changes.
private struct SettingsTabContent: View {
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        SettingsScreen(
            auth: shell.auth,
            store: shell.store,
            settings: shell.settings,
            path: $shell.settingsPath,
            scrollRequest: shell.settingsScrollTarget,
            directory: shell.deviceDirectory,
            sizing: shell.sizingService,
            callChief: { shell.callChief() },
            screenSharing: shell.screenSharing,
            cloudPages: shell.live == nil || ChiefCloudConfig.current(buildSpace: .nightly) == nil ? nil : SettingsCloudPages(
                machines: { AnyView(CloudMachinesScreen(openChats: { shell.cloudChats = ShellModel.CloudChatsPresentation(attention: nil) })) },
                automations: { AnyView(CloudAutomationsScreen()) },
                connectGitHub: { AnyView(GitHubConnectRow()) }
            ),
            inviteToTeam: { shell.invite(to: $0) },
            saveAppearance: { shell.saveAppearance($0, for: $1) }
        ) {
            SidebarToolbarItem(sidebar: shell.sidebar)
        }
    }
}

/// The Search tab's content (``WorkspaceSearchScreen``), built from the shell model alone for the
/// same reason as ``FeedTabContent``. The field is `.searchable` on the tab's stack: iOS 26 puts
/// it in the bottom bar in the tab's place. It takes focus (and the keyboard comes up) each time
/// the tab is picked, as Apple's apps' search tabs do; scrolling the results or opening one puts
/// the keyboard away, and the query stays for the next visit.
private struct SearchTabContent: View {
    let shell: ShellModel
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var shell = shell
        NavigationStack {
            WorkspaceSearchScreen(store: shell.store, query: shell.searchQuery) { workspace, status in
                focused = false
                shell.openSearchResult(workspace, status: status)
            }
            .navigationTitle("Search")
            .toolbar { SidebarToolbarItem(sidebar: shell.sidebar) }
        }
        .searchable(text: $shell.searchQuery, prompt: "Workspaces, branches, folders, chats")
        .searchFocused($focused)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: shell.tab, initial: true) { _, tab in
            if tab == .search { focused = true }
        }
    }
}

/// The Feed tab's content. `ShellTabs` re-renders with each badge change
/// (``TabBadges``); this view's only input is the shell model, so the Feed
/// screen is not rebuilt with it.
private struct FeedTabContent: View {
    let shell: ShellModel

    var body: some View {
        @Bindable var shell = shell
        CmuxMobileFeed.FeedScreen(path: $shell.feedPath, reconnect: {
            await shell.live?.reconnectFeeds()
        }) { SidebarToolbarItem(sidebar: shell.sidebar) }
    }
}
#endif
