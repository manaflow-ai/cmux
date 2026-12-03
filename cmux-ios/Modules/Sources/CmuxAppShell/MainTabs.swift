import CmuxChiefsFeature
import CmuxDesignSystem
import CmuxDomain
import CmuxSettingsFeature
import CmuxWorkspacesFeature
import SwiftUI

/// The three tabs. Each owns a `NavigationStack`, so a push in one tab never moves another, and
/// each stack's path is plain data (``Route``) that a notification or a link can set.
///
/// The tabs are the card of the team drawer (docs/team-drawer.md): the drawer's page sits under
/// them, and each tab's root has the menu button that pushes them aside to show it.
struct MainTabs: View {
    enum TabID: String, Hashable {
        case chiefs, workspaces, settings

        /// `-cmux-tab NAME` opens on that tab, so a UI test or a screenshot can start anywhere.
        static var atLaunch: TabID {
            UserDefaults.standard.string(forKey: "cmux-tab").flatMap(TabID.init(rawValue:)) ?? .chiefs
        }
    }

    let scope: AccountScope
    let session: any SessionService
    let build: BuildInfo
    let isSampleData: Bool
    /// The app target's screen of one workspace. Nil: the tabs screen without tab content.
    var workspaceScreen: WorkspaceScreenBuilder?
    @State private var tab = TabID.atLaunch
    @State private var chiefsPath: [Route] = []
    @State private var workspacesPath: [Route] = []
    @State private var settingsPath: [Route] = []
    @State private var needsYou = 0
    @State private var drawer = TeamDrawerModel()
    /// A short message over the whole app (the drawer's: an invitation sent, a failure).
    @State private var toast: Toast?

    var body: some View {
        TeamDrawerHost(model: drawer) {
            TeamDrawer(
                session: session, macs: scope.macs,
                willSwitch: {
                    // The old team's lists fade into the new team's, and a page that shows the
                    // old team's Mac (an open workspace) closes. Chiefs and Settings stay.
                    drawer.crossfadeContent()
                    workspacesPath.removeAll()
                },
                close: { drawer.close() },
                notify: { toast = $0 }
            )
            // Each side of the drawer is hosted on its own: the app's tint is set again inside.
            .tint(Palette.accent.color)
        } content: {
            tabs.tint(Palette.accent.color)
        }
        .ignoresSafeArea()
        .toast($toast)
        // A rightward pan opens the drawer only on a tab's root; on a pushed page it is Back.
        .onChange(of: isAtRoot, initial: true) { _, atRoot in drawer.allowsInteractiveOpen = atRoot }
        .modifier(SharedMacChoice(session: session, macs: scope.macs))
        #if DEBUG
        // `-cmux-drawer YES` opens the team drawer at launch, for a UI test or a screenshot.
        .task {
            if UserDefaults.standard.bool(forKey: "cmux-drawer") { drawer.open() }
        }
        #endif
    }

    /// Whether the selected tab shows its root (nothing pushed).
    private var isAtRoot: Bool {
        switch tab {
        case .chiefs: chiefsPath.isEmpty
        case .workspaces: workspacesPath.isEmpty
        case .settings: settingsPath.isEmpty
        }
    }

    /// Whether the Chiefs bar has the Mac button: the directory lets the person choose whose
    /// Chiefs show, and there is a choice to make (more than one Mac).
    private var showsMacButton: Bool {
        scope.macs.offersFocus && scope.macs.macs.count > 1
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Chiefs", systemImage: "message", value: TabID.chiefs) {
                NavigationStack(path: $chiefsPath) {
                    ChiefsScreen(chiefs: scope.chiefs) { chiefsPath.append(.chief($0)) }
                        // The menu button, and the Mac button before the screen's own compose.
                        .barItemsBefore {
                            TeamsBarItem(drawer: drawer)
                            if showsMacButton {
                                ToolbarItem(placement: .topBarTrailing) {
                                    // The Mac it picks is the Workspaces filter's Mac too.
                                    ChiefsMacMenu(macs: scope.macs) { MacChoice.choose($0) }
                                }
                            }
                        }
                        .modifier(SampleDataNotice(isShown: isSampleData))
                        .navigationDestination(for: Route.self) { destination($0) }
                }
                .modifier(TabBarVisibility(isHidden: chiefsPath.contains(where: \.hidesTabBar)))
            }
            Tab("Workspaces", systemImage: "square.stack.3d.up", value: TabID.workspaces) {
                NavigationStack(path: $workspacesPath) {
                    WorkspacesScreen(
                        workspaces: scope.workspaces, macs: scope.macs,
                        open: { workspacesPath.append(.workspace($0)) },
                        connectMac: { workspacesPath.append(.macs) }
                    )
                    .toolbar { TeamsBarItem(drawer: drawer) }
                    .modifier(SampleDataNotice(isShown: isSampleData))
                    .navigationDestination(for: Route.self) { destination($0) }
                }
                .modifier(TabBarVisibility(isHidden: workspacesPath.contains(where: \.hidesTabBar)))
            }
            .badge(needsYou)
            Tab("Settings", systemImage: "gearshape", value: TabID.settings) {
                NavigationStack(path: $settingsPath) {
                    SettingsScreen(session: session, macs: scope.macs, build: build)
                        .toolbar { TeamsBarItem(drawer: drawer) }
                        .navigationDestination(for: Route.self) { destination($0) }
                }
                .modifier(TabBarVisibility(isHidden: settingsPath.contains(where: \.hidesTabBar)))
            }
        }
        // The tab bar never shrinks into a pill on scroll: the three tabs stay one tap away.
        .tabBarMinimizeBehavior(.never)
        .task {
            for await count in scope.workspaces.needsYouCount() {
                needsYou = count
            }
        }
        #if DEBUG
        .task { await openRequestedAtLaunch() }
        #endif
    }

    #if DEBUG
    /// `-cmux-open chief|workspace|macs` (DEBUG) pushes the first Chief, the first workspace or the
    /// Macs page at launch, so a UI test or a screenshot can start on a pushed screen.
    private func openRequestedAtLaunch() async {
        switch UserDefaults.standard.string(forKey: "cmux-open") {
        case "chief":
            guard let chief = try? await scope.chiefs.page(after: nil).items.first else { return }
            tab = .chiefs
            chiefsPath = [.chief(chief)]
        case "workspace":
            // `-cmux-workspace ID` picks one of the first page's workspaces; else the first.
            guard let page = try? await scope.workspaces.list(.all).page(after: nil).items else { return }
            let wanted = UserDefaults.standard.string(forKey: "cmux-workspace")
            guard let workspace = page.first(where: { $0.id == wanted }) ?? page.first else { return }
            tab = .workspaces
            workspacesPath = [.workspace(workspace)]
        case "macs":
            tab = .settings
            settingsPath = [.macs]
        case "catalog":
            // `-cmux-catalog SECTION` shows one section of the design catalog.
            tab = .settings
            settingsPath = [.catalog(UserDefaults.standard.string(forKey: "cmux-catalog"))]
        default:
            break
        }
    }
    #endif

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .chief(chief):
            if let conversations = scope.conversations {
                ChiefConversationScreen(chief: chief, conversations: conversations)
            } else {
                ChiefDetailScreen(chief: chief)
            }
        case let .workspace(workspace):
            if let tabs = scope.workspaces.tabs(of: workspace) {
                if let workspaceScreen {
                    workspaceScreen(workspace, tabs)
                } else {
                    WorkspaceScreen(workspace: workspace, tabs: tabs)
                }
            } else {
                WorkspaceDetailScreen(workspace: workspace)
            }
        case .macs: MacsScreen(macs: scope.macs)
        case let .catalog(section):
            DesignCatalog(section: section)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Every screen a tab's stack can push, as data.
enum Route: Hashable {
    case chief(Chief)
    case workspace(Workspace)
    case macs
    /// The design system's catalog, or one section of it (DEBUG launches only).
    case catalog(String?)

    /// Whether the page takes the whole screen, tab bar included (`TabBarVisibility`).
    var hidesTabBar: Bool {
        switch self {
        case .chief, .workspace: true
        case .macs, .catalog: false
        }
    }

    static func == (lhs: Route, rhs: Route) -> Bool {
        switch (lhs, rhs) {
        case let (.chief(a), .chief(b)): a.id == b.id
        case let (.workspace(a), .workspace(b)): a.id == b.id
        case (.macs, .macs): true
        case let (.catalog(a), .catalog(b)): a == b
        default: false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case let .chief(chief): hasher.combine(0); hasher.combine(chief.id)
        case let .workspace(workspace): hasher.combine(1); hasher.combine(workspace.id)
        case .macs: hasher.combine(2)
        case let .catalog(section): hasher.combine(3); hasher.combine(section)
        }
    }
}

/// Says the rows on screen are made up. Shown on the list roots only, above the tab bar, so a
/// person can never mistake sample data for their own.
private struct SampleDataNotice: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if isShown {
                StatusBanner("Sample data", symbol: "theatermasks")
                    .padding(.bottom, Spacing.s)
                    .accessibilityIdentifier("shell.sampleData")
            }
        }
    }
}
