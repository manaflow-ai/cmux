import CmuxCore
import CmuxDesignSystem
import FeatureSupport
import FeedFeature
import HomeFeature
import OnboardingFeature
import SettingsFeature
import SwiftUI
import WorkspacesFeature

/// The app's root: the launch mark until the session is known, then Welcome or the shell.
public struct RootView: View {
    @State private var model: AppModel
    let version: String
    @AppStorage(AppearanceChoice.settingKey) private var appearance = AppearanceChoice.system
    @Environment(\.theme) private var theme

    /// - Parameter initialTab: the tab a new session opens on (a launch argument picks it for screenshots).
    public init(dependencies: Dependencies, version: String, initialTab: RootTab = .home) {
        _model = State(initialValue: AppModel(dependencies: dependencies, initialTab: initialTab))
        self.version = version
    }

    public var body: some View {
        ZStack {
            switch model.destination {
            case .launching:
                LaunchMarkView()
            case .welcome:
                WelcomeView(session: model.dependencies.session) { model.signedIn($0) }
                    .transition(.opacity)
            case let .shell(account):
                if let shell = model.shell {
                    ShellView(shell: shell, account: account, isSampleData: model.dependencies.isSampleData, version: version) {
                        Task { await model.signOut() }
                    }
                    .transition(.opacity)
                }
            }
        }
        .themeAnimation(\.smooth, value: model.destination)
        .themedRoot()
        .preferredColorScheme(appearance.colorScheme)
        .task { await model.start() }
    }
}

/// The signed-in shell: four tabs, the team switcher, and the toast every feature can raise.
struct ShellView: View {
    @Bindable var shell: ShellModel
    let account: Account
    let isSampleData: Bool
    let version: String
    let signOut: () -> Void
    @State private var toast: Toast?
    @Environment(\.theme) private var theme

    var body: some View {
        TabView(selection: $shell.tab) {
            Tab("Home", systemImage: "house", value: RootTab.home) {
                HomeScreen(model: shell.home)
            }
            Tab("Workspaces", systemImage: "square.stack.3d.up", value: RootTab.workspaces) {
                WorkspacesScreen(model: shell.workspaces)
            }
            .badge(shell.workspaces.attentionCount)
            Tab("Feed", systemImage: "bubble.left.and.text.bubble.right", value: RootTab.feed) {
                FeedScreen(model: shell.feed)
            }
            .badge(shell.feed.needsYouCount)
            Tab("Settings", systemImage: "gearshape", value: RootTab.settings) {
                SettingsScreen(account: account, macs: shell.macs, isSampleData: isSampleData, version: version, signOut: signOut)
            }
        }
        .tabBarMinimizeBehavior(.never)
        .environment(\.shellActions, ShellActions(
            openTeams: { shell.showsTeams = true },
            showToast: { toast = $0 }
        ))
        .toast($toast)
        .sensoryFeedback(trigger: shell.tab) { _, _ in theme.haptics.isEnabled ? .selection : nil }
        .sheet(isPresented: $shell.showsTeams) {
            TeamSwitcher(shell: shell)
                .presentationDetents([.medium, .large])
                .presentationBackground(theme.colors.sheet)
        }
        .task {
            await shell.loadDirectory()
            // The badges need their lists before their tabs are opened.
            async let workspaces: Void = shell.workspaces.load()
            async let feed: Void = shell.feed.load()
            _ = await (workspaces, feed)
        }
    }
}

/// The team switcher: each space with its avatar and its Macs' presence dots.
struct TeamSwitcher: View {
    @Bindable var shell: ShellModel
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LoadableList(shell.teams, skeletonLeadingSquare: theme.metrics.teamAvatar, retry: shell.loadDirectory) { team in
                Button {
                    theme.haptics.selection()
                    shell.selectedTeamID = team.id
                    dismiss()
                } label: {
                    ListRow(Text(verbatim: team.name).fontWeight(.medium)) {
                        Avatar(name: team.name, colorHex: team.colorHex, glyph: team.glyph)
                    } trailing: {
                        HStack(spacing: theme.metrics.macDotSpacing) {
                            ForEach(shell.macs(in: team).prefix(theme.metrics.macDotLimit)) { mac in
                                StatusDot(mac.isOnline ? .online : .offline, size: theme.metrics.macDot)
                            }
                        }
                    }
                    .padding(.horizontal, theme.metrics.radii.selectedRow - 4)
                    .frame(minHeight: theme.metrics.teamRowHeight - 16)
                    .background(
                        team.id == shell.selectedTeamID ? AnyShapeStyle(theme.colors.fillSelected) : AnyShapeStyle(.clear),
                        in: .rect(cornerRadius: theme.metrics.radii.selectedRow, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
            } empty: {
                EmptyStateView(symbol: "person.2", title: "No Teams")
            }
            .navigationTitle("Teams")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
