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

/// Chief, Workspaces, Feed, Settings, and Search apart at the bar's trailing end (a button for the
/// Workspaces list's search, ``ShellModel/openWorkspacesSearch()``); the Feed only while ``FeedGate``
/// allows it (``ShellModel/feedEnabled``, a DEV build's `features.feed` switch). The selected tab is
/// `label` (neutral accent), never blue. The bar stays fully visible while content scrolls: it
/// never minimizes to the selected tab's pill. Whether it shows at all is
/// ``ShellModel/showsTabBar(on:layout:)``, set here on each tab's content, outside its stack.
///
/// The bar is UIKit's own (``ShellTabBarController``), the one SwiftUI's `TabView` draws too: only
/// UIKit lets a tab refuse its selection, and the Search tab must act as a button, never become
/// the selected tab. With SwiftUI's `TabView` the bar selected Search for a turn (its highlight and
/// an empty page) before going back to Workspaces (Aziz, 2026-12-14: "not atomic").
struct ShellTabs: View {
    let shell: ShellModel
    /// The DEV switch `features.feed` (``FeedGate``): flipping it shows or hides the tab live.
    /// Release builds ignore it.
    @AppStorage(FeedGate.devSwitch.key) private var feedSwitch = ""
    /// The DEV switches that pick the Workspaces glyph and preview a Chief mark (``ShellTabIcons``):
    /// read here so a flip redraws the bar live.
    @AppStorage(DevSwitch.tabsWorkspacesIcon.key) private var workspacesIconSwitch = ""
    @AppStorage(DevSwitch.tabsChiefMark.key) private var chiefMarkSwitch = ""
    /// `wide` puts the open workspace beside the list (`WorkspacesScreen`), so the bar stays.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    // Each tab's page is in its own hosting controller, which does not inherit this view's
    // environment: what the root put there is passed across (``ShellTabBar/page``).
    @Environment(AppStore.self) private var store: AppStore?
    @Environment(BillingModel.self) private var billing: BillingModel?
    @Environment(\.cmuxMobileToastSlot) private var toastSlot
    /// The bar's Search button's frame, for the Workspaces compose button.
    @State private var searchButton = SearchButtonPlace()

    var body: some View {
        ShellTabBar(
            shell: shell,
            tabs: RootTab.shown(feedEnabled: shell.feedEnabled),
            selected: shell.tab,
            badges: [.chief: shell.tabBadges.chief, .workspaces: shell.tabBadges.workspaces, .feed: shell.tabBadges.feed],
            icons: icons,
            searchButton: searchButton,
            page: { [store, billing, toastSlot, searchButton] tab in
                AnyView(ShellTabPage(shell: shell, tab: tab)
                    .environment(store)
                    .environment(billing)
                    .environment(\.cmuxMobileToastSlot, toastSlot)
                    .environment(\.cmuxMobileSearchButton, searchButton)
                    .cmuxMobileTint())
            })
        .ignoresSafeArea()
        .onChange(of: feedSwitch) { _, value in shell.feedEnabled = FeedGate.isEnabled(stored: value.isEmpty ? nil : value) }
        // From launch, before a restore or a notification opens a workspace.
        .onChange(of: layoutClass, initial: true) { _, layout in shell.workspacesSplit = layout == .wide }
        .cmuxMobileSensoryFeedback(.selection, trigger: shell.tab)
        // A closed ask's notification leaves Notification Center; only when an ask opens or
        // closes, or the Feed finishes reading its Macs.
        .task(id: NeedsYouNotices.key(FeedStore.shared)) { await NeedsYouNotices.sync(FeedStore.shared) }
    }

    /// Each tab's glyph. Chief's follows the main Chief's avatar (``ChiefSession/avatar``, read here
    /// so a new avatar from the Mac redraws the bar).
    private var icons: [RootTab: ShellTabIcon] {
        let workspaces = WorkspacesTabIcon(rawValue: workspacesIconSwitch) ?? WorkspacesTabIcon.current
        let preview = DevSwitch.tabsChiefMark.allows(chiefMarkSwitch) ? chiefMarkSwitch : DevSwitch.tabsChiefMark.defaultValue
        return [
            .chief: .chief(ShellTabIcons.chiefMark(ChiefSources.shared.primary, preview: preview)),
            .workspaces: .symbol(workspaces.symbol),
            .feed: .symbol(RootTab.feed.symbol),
            .settings: .symbol(RootTab.settings.symbol),
        ]
    }
}

/// What a tab's glyph is drawn from; cheap to compare, so the bar makes images only when one changes.
enum ShellTabIcon: Hashable {
    case symbol(String)
    case chief(ChiefTabMark)

    var images: ShellTabImages {
        switch self {
        case .symbol(let name): ShellTabIcons.symbol(name)
        case .chief(let mark): ShellTabIcons.chief(mark)
        }
    }
}

/// One tab's page: its screen, with the bar's visibility and the UI tests' probe on it.
private struct ShellTabPage: View {
    let shell: ShellModel
    let tab: RootTab

    var body: some View {
        switch tab {
        case .chief: page(ChiefScreen(shell: shell))
        // New Workspace floats over the list (`WorkspaceComposeButton`).
        case .workspaces: page(WorkspacesScreen(shell: shell))
        case .feed: page(FeedTabContent(shell: shell))
        case .settings: page(SettingsTabContent(shell: shell))
        // Never selected (``ShellTabBarController``).
        case .search: EmptyView()
        }
    }

    private func page(_ content: some View) -> some View {
        content
            .modifier(TabBarVisibility(shell: shell, tab: tab))
            .modifier(TabBarProbeHost())
    }
}

extension RootTab {
    /// The bar item's title.
    var title: String {
        switch self {
        case .chief: "Chief"
        case .workspaces: MobileNavigationText.workspacesTab
        case .feed: "Feed"
        case .settings: MobileNavigationText.settings
        case .search: "Search"
        }
    }

    /// The bar item's symbol before ``ShellTabIcon`` draws its own: Chief's and Workspaces' come
    /// from ``ShellTabs`` (the Chief's avatar, the Workspaces switch).
    var symbol: String {
        switch self {
        case .chief: ChiefScreen.tabSymbol
        case .workspaces: WorkspacesTabIcon.current.symbol
        case .feed: "bubble.left.and.text.bubble.right"
        case .settings: "gearshape"
        case .search: "magnifyingglass"
        }
    }
}

/// ``ShellTabBarController`` in SwiftUI: the shell's tabs, selection and badges go in on each
/// update, and the bar's picks come back to the shell.
private struct ShellTabBar: UIViewControllerRepresentable {
    let shell: ShellModel
    let tabs: [RootTab]
    let selected: RootTab
    let badges: [RootTab: Int]
    let icons: [RootTab: ShellTabIcon]
    let searchButton: SearchButtonPlace
    /// A tab's page, built once, the first time the tab shows.
    let page: @MainActor (RootTab) -> AnyView

    func makeUIViewController(context: Context) -> ShellTabBarController {
        ShellTabBarController(searchButton: searchButton, page: { tab in UIHostingController(rootView: page(tab)) })
    }

    func updateUIViewController(_ controller: ShellTabBarController, context: Context) {
        controller.picked = { [shell] tab in
            if shell.tab != tab { shell.tab = tab }
        }
        controller.reselected = { [shell] tab in shell.popToRoot(of: tab) }
        controller.depth = { [shell] tab in shell.depth(of: tab) }
        controller.searchTapped = { [shell] in shell.openWorkspacesSearch() }
        controller.update(tabs: tabs, selected: selected, badges: badges, icons: icons)
    }
}

/// The root tab bar: UIKit's `UITabBarController` with `UITab`s, and a `UISearchTab` the bar draws
/// apart at its trailing end. The search tab is a button: the bar never selects it
/// (`tabBarController(_:shouldSelectTab:)`), and a tap opens the Workspaces list's search
/// (``searchTapped``), in one update, with Workspaces' own item selected if it was not already.
final class ShellTabBarController: UITabBarController, UITabBarControllerDelegate {
    /// The person picked another tab.
    var picked: @MainActor (RootTab) -> Void = { _ in }
    /// The person tapped the selected tab again while a page was up on it: its stack goes back to
    /// its root, as a tab bar's navigation stack does.
    var reselected: @MainActor (RootTab) -> Void = { _ in }
    /// How many pages are pushed on a tab's stack.
    var depth: @MainActor (RootTab) -> Int = { _ in 0 }
    var searchTapped: @MainActor () -> Void = {}
    /// Told where the bar draws Search, whenever that changes.
    private let searchButton: SearchButtonPlace
    private let page: @MainActor (RootTab) -> UIViewController
    private var made: [RootTab: UITab] = [:]
    /// Each tab's glyph as last drawn, and its two images (``ShellTabImages``).
    private var icons: [RootTab: ShellTabIcon] = [:]
    private var images: [RootTab: ShellTabImages] = [:]
    /// The selected tab's ``depth`` when the last touch came down on the bar.
    private var depthAtPress: Int?

    init(searchButton: SearchButtonPlace = SearchButtonPlace(), page: @escaping @MainActor (RootTab) -> UIViewController) {
        self.searchButton = searchButton
        self.page = page
        super.init(nibName: nil, bundle: nil)
        delegate = self
        if #available(iOS 26.0, *) { configureIOS26TabBar() }
        // The app's tint (`label`), as `cmuxMobileTint()` gives the SwiftUI pages.
        view.tintColor = UIColor(CmuxMobileTheme.standard.tint)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @available(iOS 26.0, *)
    private func configureIOS26TabBar() {
        tabBarMinimizeBehavior = .never
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tabBar.addGestureRecognizer(PressStart { [weak self] in
            guard let self, let tab = self.selectedTab, let root = self.root(of: tab) else { return }
            self.depthAtPress = self.depth(root)
        })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        reportSearchButton()
    }

    /// Where the bar draws Search now. A hidden bar (a page pushed over the list) keeps the last
    /// place, so the compose button is where it was when the bar comes back.
    private func reportSearchButton() {
        guard let window = view.window, !isTabBarHidden, let search = made[.search] else { return }
        searchButton.report(search.frame(in: window))
    }

    /// The bar's tabs in order, the selected one, the badges and the glyphs, as the shell has them now.
    func update(tabs shown: [RootTab], selected: RootTab, badges: [RootTab: Int], icons wanted: [RootTab: ShellTabIcon] = [:]) {
        for (root, icon) in wanted where icons[root] != icon {
            icons[root] = icon
            images[root] = icon.images
        }
        let wanted = shown.map(tab(for:))
        if tabs.map(\.identifier) != wanted.map(\.identifier) {
            setTabs(wanted, animated: false)
            // iOS 27 draws a search tab apart, at the bar's trailing end, only as the bar's prominent
            // tab: without this it lays Search out inline, as one more tab (iOS 26 always draws it
            // apart). `automaticallyActivatesSearch` would make it prominent too, but it also makes
            // the tab select and show its own page, which Search never does here.
            if #available(iOS 27.0, *), let search = made[.search], prominentTabIdentifier != search.identifier {
                prominentTabIdentifier = search.identifier
            }
        }
        for (root, count) in badges { made[root]?.badgeValue = count > 0 ? String(count) : nil }
        if selected != .search, let tab = made[selected], selectedTab !== tab { selectedTab = tab }
        showImages()
    }

    /// Each tab's image for its state: the selected tab's `.fill` twin, the others' outline. UIKit
    /// fills an SF Symbol it is handed itself, but not a custom symbol or a drawn mark, so the bar
    /// is given both and swaps them here.
    private func showImages() {
        for (root, tab) in made where root != .search {
            guard let pair = images[root] else { continue }
            let image = tab === selectedTab ? pair.selected : pair.normal
            if tab.image !== image { tab.image = image }
        }
    }

    private func tab(for root: RootTab) -> UITab {
        if let tab = made[root] { return tab }
        let tab: UITab = if root == .search {
            // Never selected, so its page is never shown.
            UISearchTab { _ in UIViewController() }
        } else {
            UITab(title: root.title, image: images[root]?.normal ?? UIImage(systemName: root.symbol), identifier: root.rawValue) { [page] _ in MainActor.assumeIsolated { page(root) } }
        }
        made[root] = tab
        return tab
    }

    private func root(of tab: UITab) -> RootTab? {
        made.first { $0.value === tab }?.key
    }

    func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
        guard root(of: tab) == .search else {
            // A reselect pops only what was up when the finger came down: a page that opened under
            // the press (a link, a notification, the launch restore) stays (TabBarPressHideUITests).
            if tab === selectedTab, let root = root(of: tab), (depthAtPress ?? depth(root)) > 0 { reselected(root) }
            depthAtPress = nil
            return true
        }
        searchTapped()
        return false
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
        if let root = root(of: selectedTab), root != .search { picked(root) }
        showImages()
    }
}

/// Sees a touch come down on the bar without taking it or delaying anything.
private final class PressStart: UIGestureRecognizer {
    private let began: @MainActor () -> Void

    init(_ began: @escaping @MainActor () -> Void) {
        self.began = began
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if (event.touches(for: self)?.count ?? 0) == touches.count { began() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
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
