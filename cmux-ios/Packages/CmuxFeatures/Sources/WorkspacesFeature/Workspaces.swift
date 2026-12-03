import CmuxCore
import CmuxDesignSystem
import FeatureSupport
import SwiftUI

/// The Workspaces tab's state: every workspace, the Macs they run on, and the search text.
@MainActor
@Observable
public final class WorkspacesModel {
    public private(set) var workspaces: Loadable<[Workspace]> = .idle
    public private(set) var macs: [Mac] = []
    public var searchText = ""
    /// nil shows every Mac.
    public var macFilter: Mac.ID?

    private let client: WorkspacesClient
    private let directory: DirectoryClient

    public init(client: WorkspacesClient, directory: DirectoryClient) {
        self.client = client
        self.directory = directory
    }

    public var visible: Loadable<[Workspace]> {
        workspaces.map { Self.arrange($0, mac: macFilter, matching: searchText) }
    }

    /// How many workspaces want the person: the tab's badge.
    public var attentionCount: Int {
        workspaces.value?.count { $0.activity == .needsYou } ?? 0
    }

    public func macName(for workspace: Workspace) -> String {
        macs.first { $0.id == workspace.macID }?.name ?? ""
    }

    public func load() async {
        if workspaces.value == nil { workspaces = .loading }
        async let macs = try? directory.macs()
        if let state = await Loadable.fetching(client.list) { workspaces = state }
        if let macs = await macs { self.macs = macs }
    }

    nonisolated static func arrange(_ workspaces: [Workspace], mac: Mac.ID?, matching query: String) -> [Workspace] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return workspaces
            .filter { mac == nil || $0.macID == mac }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.detail.localizedCaseInsensitiveContains(query) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }
}

/// The Workspaces tab.
public struct WorkspacesScreen: View {
    @Bindable var model: WorkspacesModel
    @State private var path: [Workspace] = []
    @Environment(\.theme) private var theme
    @Environment(\.shellActions) private var shell

    public init(model: WorkspacesModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack(path: $path) {
            LoadableList(model.visible, retry: model.load) { workspace in
                NavigationLink(value: workspace) { WorkspaceRow(workspace: workspace, macName: model.macName(for: workspace)) }
            } empty: {
                if model.searchText.isEmpty && model.macFilter == nil {
                    EmptyStateView(symbol: "square.stack.3d.up", title: "No Workspaces", message: "Open a workspace on your Mac, or start one here.")
                } else {
                    EmptyStateView(symbol: "magnifyingglass", title: "No Results")
                }
            }
            .tabRootChrome("Workspaces")
            .searchable(text: $model.searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Mac", selection: $model.macFilter) {
                            Label("All Macs", systemImage: "square.stack.3d.up").tag(Mac.ID?.none)
                            ForEach(model.macs) { mac in
                                Text(verbatim: mac.name).tag(Mac.ID?.some(mac.id))
                            }
                        }
                    } label: {
                        Label("Filter", systemImage: model.macFilter == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    }
                    Button { shell.showToast(Toast("New Workspace arrives with the live link", symbol: "square.and.pencil")) } label: {
                        Label("New Workspace", systemImage: "square.and.pencil")
                    }
                }
            }
            .navigationDestination(for: Workspace.self) { WorkspacePlaceholder(workspace: $0) }
        }
        .task { await model.load() }
    }
}

/// One workspace: title, folder line, its Mac, and what its agents are doing.
struct WorkspaceRow: View {
    let workspace: Workspace
    let macName: String
    @Environment(\.theme) private var theme

    var body: some View {
        ListRow(
            Text(verbatim: workspace.title).fontWeight(workspace.isUnread ? .semibold : .regular),
            subtitle: Text(verbatim: macName.isEmpty ? workspace.detail : "\(macName) · \(workspace.detail)")
        ) {
            ZStack {
                RoundedRectangle(cornerRadius: theme.metrics.radii.avatar, style: .continuous).fill(theme.colors.fill)
                Image(systemName: "apple.terminal").font(.system(size: theme.metrics.glassSymbol)).foregroundStyle(theme.colors.label)
            }
            .frame(width: theme.metrics.teamAvatar, height: theme.metrics.teamAvatar)
        } trailing: {
            HStack(spacing: theme.metrics.spacing.s) {
                if let tone = workspace.activity.tone { StatusDot(tone) }
                RowMeta(Text(verbatim: workspace.updatedAt.rowTimestamp()))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A workspace's page until its tabs land.
struct WorkspacePlaceholder: View {
    let workspace: Workspace
    @Environment(\.theme) private var theme

    var body: some View {
        EmptyStateView(symbol: "square.on.square", title: "\(workspace.tabCount) Tabs", message: "Terminals, agent chats and browser tabs arrive with the live link to your Mac.")
            .background(theme.colors.background)
            .navigationTitle(Text(verbatim: workspace.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
    }
}
