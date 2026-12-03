import CmuxChiefsFeature
import CmuxDesignSystem
import CmuxDomain
import CmuxSettingsFeature
import CmuxWorkspacesFeature
import SwiftUI

/// The three tabs. Each owns a `NavigationStack`, so a push in one tab never moves another, and
/// each stack's path is plain data (``Route``) that a notification or a link can set.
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
    @State private var tab = TabID.atLaunch
    @State private var chiefsPath: [Route] = []
    @State private var workspacesPath: [Route] = []
    @State private var settingsPath: [Route] = []
    @State private var needsYou = 0

    var body: some View {
        TabView(selection: $tab) {
            Tab("Chiefs", systemImage: "message", value: TabID.chiefs) {
                NavigationStack(path: $chiefsPath) {
                    ChiefsScreen(chiefs: scope.chiefs) { chiefsPath.append(.chief($0)) }
                        .modifier(SampleDataNotice(isShown: isSampleData))
                        .navigationDestination(for: Route.self) { destination($0) }
                }
            }
            Tab("Workspaces", systemImage: "square.stack.3d.up", value: TabID.workspaces) {
                NavigationStack(path: $workspacesPath) {
                    WorkspacesScreen(
                        workspaces: scope.workspaces, macs: scope.macs,
                        open: { workspacesPath.append(.workspace($0)) },
                        connectMac: { workspacesPath.append(.macs) }
                    )
                    .modifier(SampleDataNotice(isShown: isSampleData))
                    .navigationDestination(for: Route.self) { destination($0) }
                }
            }
            .badge(needsYou)
            Tab("Settings", systemImage: "gearshape", value: TabID.settings) {
                NavigationStack(path: $settingsPath) {
                    SettingsScreen(session: session, macs: scope.macs, build: build)
                        .navigationDestination(for: Route.self) { destination($0) }
                }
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
            guard let workspace = try? await scope.workspaces.list(.all).page(after: nil).items.first else { return }
            tab = .workspaces
            workspacesPath = [.workspace(workspace)]
        case "macs":
            tab = .settings
            settingsPath = [.macs]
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
        case let .workspace(workspace): WorkspaceDetailScreen(workspace: workspace)
        case .macs: MacsScreen(macs: scope.macs)
        }
    }
}

/// Every screen a tab's stack can push, as data.
enum Route: Hashable {
    case chief(Chief)
    case workspace(Workspace)
    case macs

    static func == (lhs: Route, rhs: Route) -> Bool {
        switch (lhs, rhs) {
        case let (.chief(a), .chief(b)): a.id == b.id
        case let (.workspace(a), .workspace(b)): a.id == b.id
        case (.macs, .macs): true
        default: false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case let .chief(chief): hasher.combine(0); hasher.combine(chief.id)
        case let .workspace(workspace): hasher.combine(1); hasher.combine(workspace.id)
        case .macs: hasher.combine(2)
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
