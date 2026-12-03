import CmuxCore
import CmuxDesignSystem
import FeatureSupport
import SwiftUI

/// Home's state: the conversations, pinned first, filtered by the search text.
@MainActor
@Observable
public final class HomeModel {
    public private(set) var conversations: Loadable<[Conversation]> = .idle
    public var searchText = ""

    private let client: ConversationsClient

    public init(client: ConversationsClient) {
        self.client = client
    }

    /// What the list shows: pinned first, then newest; only matches while searching.
    public var visible: Loadable<[Conversation]> {
        conversations.map { Self.arrange($0, matching: searchText) }
    }

    public func load() async {
        if conversations.value == nil { conversations = .loading }
        if let state = await Loadable.fetching(client.list) { conversations = state }
    }

    nonisolated static func arrange(_ conversations: [Conversation], matching query: String) -> [Conversation] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return conversations
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.preview.localizedCaseInsensitiveContains(query) }
            .sorted { ($0.isPinned ? 1 : 0, $0.updatedAt) > ($1.isPinned ? 1 : 0, $1.updatedAt) }
    }
}

/// The Home tab: conversations with Chief and the agents.
public struct HomeScreen: View {
    @Bindable var model: HomeModel
    @State private var path: [Conversation] = []
    @Environment(\.theme) private var theme
    @Environment(\.shellActions) private var shell

    public init(model: HomeModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack(path: $path) {
            LoadableList(model.visible, skeletonLeadingSquare: theme.metrics.accountAvatar, retry: model.load) { conversation in
                NavigationLink(value: conversation) { ConversationRow(conversation: conversation) }
            } empty: {
                if model.searchText.isEmpty {
                    EmptyStateView(symbol: "bubble.left.and.bubble.right", title: "No Conversations", message: "Message Chief or start an agent and it shows up here.")
                } else {
                    EmptyStateView(symbol: "magnifyingglass", title: "No Results")
                }
            }
            .tabRootChrome("Home")
            .searchable(text: $model.searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { shell.showToast(Toast("New Message arrives in the next build", symbol: "square.and.pencil")) } label: {
                        Label("New Message", systemImage: "square.and.pencil")
                    }
                }
            }
            .navigationDestination(for: Conversation.self) { ConversationPlaceholder(conversation: $0) }
        }
        .task { await model.load() }
    }
}

/// One conversation as a Messages-style row: unread dot, avatar, title and time, two preview lines.
struct ConversationRow: View {
    let conversation: Conversation
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.metrics.spacing.s) {
            Circle()
                .fill(theme.colors.needsYou)
                .frame(width: theme.metrics.statusDot, height: theme.metrics.statusDot)
                .opacity(conversation.isUnread ? 1 : 0)
            ListRow(
                Text(verbatim: conversation.title).fontWeight(conversation.isUnread ? .semibold : .regular),
                subtitle: Text(verbatim: conversation.preview),
                subtitleLines: 2
            ) {
                if conversation.kind == .chief {
                    ZStack {
                        Circle().fill(theme.colors.accent)
                        LogoMark().fill(theme.colors.onAccent).frame(width: 14, height: 20)
                    }
                    .frame(width: theme.metrics.accountAvatar, height: theme.metrics.accountAvatar)
                } else {
                    Avatar(name: conversation.title, size: theme.metrics.accountAvatar)
                }
            } trailing: {
                VStack(alignment: .trailing, spacing: theme.metrics.spacing.xs) {
                    RowMeta(Text(verbatim: conversation.updatedAt.rowTimestamp()))
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(theme.colors.label3).opacity(conversation.isPinned ? 1 : 0)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A conversation's page until the transcript lands.
struct ConversationPlaceholder: View {
    let conversation: Conversation
    @Environment(\.theme) private var theme

    var body: some View {
        EmptyStateView(symbol: "bubble.left.and.text.bubble.right", title: "Conversation", message: "The transcript and composer arrive with the live link to your Mac.")
            .background(theme.colors.background)
            .navigationTitle(Text(verbatim: conversation.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
    }
}
