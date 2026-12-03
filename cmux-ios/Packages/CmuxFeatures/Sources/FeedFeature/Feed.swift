import CmuxCore
import CmuxDesignSystem
import FeatureSupport
import SwiftUI

/// Which Feed entries show.
public enum FeedFilter: Sendable, Hashable, CaseIterable {
    case all, needsYou, finished, errors

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .needsYou: "Needs you"
        case .finished: "Finished"
        case .errors: "Errors"
        }
    }

    func includes(_ item: FeedItem) -> Bool {
        switch self {
        case .all: true
        case .needsYou: item.kind == .needsYou
        case .finished: item.kind == .finished
        case .errors: item.kind == .failed
        }
    }
}

/// The Feed's state.
@MainActor
@Observable
public final class FeedModel {
    public private(set) var items: Loadable<[FeedItem]> = .idle
    public var filter: FeedFilter = .all

    private let client: FeedClient

    public init(client: FeedClient) {
        self.client = client
    }

    public var visible: Loadable<[FeedItem]> {
        items.map { items in items.filter(filter.includes).sorted { $0.date > $1.date } }
    }

    /// Unread entries that want the person: the tab's badge.
    public var needsYouCount: Int {
        count(for: .needsYou, unreadOnly: true)
    }

    public func count(for filter: FeedFilter, unreadOnly: Bool = false) -> Int {
        items.value?.count { filter.includes($0) && (!unreadOnly || !$0.isRead) } ?? 0
    }

    public func load() async {
        if items.value == nil { items = .loading }
        if let state = await Loadable.fetching(client.list) { items = state }
    }

    /// Marks one entry at once and tells the service; a failure puts the mark back.
    public func setRead(_ id: FeedItem.ID, _ isRead: Bool) async {
        guard var list = items.value, let index = list.firstIndex(where: { $0.id == id }) else { return }
        let before = list[index].isRead
        list[index].isRead = isRead
        items = .loaded(list)
        do {
            try await client.markRead(id, isRead)
        } catch {
            guard var list = items.value, let index = list.firstIndex(where: { $0.id == id }) else { return }
            list[index].isRead = before
            items = .loaded(list)
        }
    }

    public func markAllRead() async {
        for item in items.value ?? [] where !item.isRead { await setRead(item.id, true) }
    }
}

/// The Feed tab: what the agents did and what they need.
public struct FeedScreen: View {
    @Bindable var model: FeedModel
    @Environment(\.theme) private var theme

    public init(model: FeedModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            LoadableList(model.visible, retry: model.load) {
                ChipRow {
                    ForEach(FeedFilter.allCases, id: \.self) { filter in
                        Chip(filter.title, count: filter == .all ? nil : model.count(for: filter, unreadOnly: true), isSelected: model.filter == filter) {
                            theme.haptics.selection()
                            model.filter = filter
                        }
                    }
                }
                .padding(.vertical, theme.metrics.spacing.s)
            } row: { item in
                FeedRow(item: item)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button { Task { await model.setRead(item.id, !item.isRead) } } label: {
                            Label(item.isRead ? "Unread" : "Read", systemImage: item.isRead ? "envelope.badge" : "envelope.open")
                        }
                        .tint(theme.colors.offline.color)
                    }
            } empty: {
                EmptyStateView(symbol: "checkmark.circle", title: "All Caught Up", message: "Nothing here needs you.")
            }
            .tabRootChrome("Feed")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { Task { await model.markAllRead() } } label: { Label("Mark All Read", systemImage: "envelope.open") }
                    } label: {
                        Label("Filter", systemImage: "line.3.horizontal.decrease")
                    }
                }
            }
        }
        .task { await model.load() }
    }
}

/// One Feed entry: what happened, where, and when.
struct FeedRow: View {
    let item: FeedItem
    @Environment(\.theme) private var theme

    private var tone: StatusTone {
        switch item.kind {
        case .needsYou: .needsYou
        case .finished: .online
        case .failed: .failed
        }
    }

    var body: some View {
        ListRow(
            Text(verbatim: item.title).fontWeight(item.isRead ? .regular : .semibold),
            subtitle: Text(verbatim: "\(item.workspaceTitle) · \(item.detail)"),
            subtitleLines: 2
        ) {
            StatusDot(tone).opacity(item.isRead ? 0.35 : 1)
        } trailing: {
            RowMeta(Text(verbatim: item.date.rowTimestamp()))
        }
        .accessibilityElement(children: .combine)
    }
}
