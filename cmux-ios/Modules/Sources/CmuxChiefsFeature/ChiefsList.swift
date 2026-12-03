import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// What sits above the rows, besides the pinned tiles.
struct ChiefsListChrome: Equatable {
    /// A create runs: its row shows at the top.
    var isCreating = false
    /// Why the last create was refused.
    var createError: String?
    /// How many Chiefs Delete Conversation from List keeps off the list.
    var hiddenCount = 0
}

/// One paged list of Chiefs: the whole list (pinned tiles above the rows) or a search's results
/// (rows only, pinned ones included).
struct ChiefsList: View {
    let feed: PagedFeed<Chief>
    let isSearch: Bool
    let actions: ChiefRowActions
    let open: @MainActor (Chief) -> Void
    var chrome = ChiefsListChrome()
    var showHidden: @MainActor () -> Void = {}
    @State private var pinned = PinnedChiefs()

    var body: some View {
        list
            .pagedOnSelect { open($0) }
            .pagedSwipeActions(allowsFullSwipe: false) { actions.swipe($0) }
            .pagedLabels(loading: "Loading conversations…", failure: "Couldn't load conversations")
            .pagedRefresh { await feed.refresh() }
            .pagedIdentifier("chiefs.list")
            // Under the bars once it has loaded, so the bar follows its scrolling and the search
            // field tucks away; its loading and failed states stay between the bars.
            .pullDownSearchList(form)
    }

    /// What the list draws, for the search field above it.
    private var form: PullDownSearchListForm {
        let model = feed.model
        if !model.items.isEmpty { return .rows }
        guard model.phase == .loaded else { return .waiting }
        // A header or a footer keeps the list a list, with no row.
        return !isSearch && (showsHeader || chrome.hiddenCount > 0) ? .rows : .empty
    }

    /// The list has a header: its tiles or first row's separator, the Chief being created, or why
    /// the create was refused.
    private var showsHeader: Bool {
        !feed.model.items.isEmpty || chrome.isCreating || chrome.createError != nil
    }

    /// The list with its header and footer, which it takes only when they have something to draw:
    /// a list with either never shows its loading, failure or empty state.
    private var list: PagedList<Chief, ChiefRow, ChiefsEmptyNote> {
        let model = feed.model
        let isSearch = isSearch
        let actions = actions
        let open = open
        let chrome = chrome
        // One stamp for every row of this pass.
        let stamp = ChiefListStamp()
        let isLoaded = model.phase == .loaded
        let tiles = isSearch ? [] : pinned.tiles(in: model.items, atNewestEnd: model.newerEdge == .end)
        let hasRows = !model.items.isEmpty
        var list = PagedList(model) { items in
            // The pinned Chiefs are the grid's; a search lists them as rows, first.
            [PagedListSection("chiefs", items: isSearch ? items : items.filter { !$0.isPinned })]
        } row: { chief in
            ChiefRow(chief: chief, stamp: stamp.string(for: chief.lastActivity), actions: actions)
        } empty: {
            ChiefsEmptyNote(isSearch: isSearch)
        }
        guard isLoaded, !isSearch else { return list }
        if showsHeader {
            list = list.pagedHeader {
                ChiefsListHeader(tiles: tiles, chrome: chrome, actions: actions, open: open)
            }
        }
        if chrome.hiddenCount > 0 {
            let showHidden = showHidden
            list = list.pagedFooter {
                VStack(spacing: 0) {
                    ChiefsShowHiddenButton(count: chrome.hiddenCount, action: showHidden)
                    if !hasRows, !chrome.isCreating { ChiefsEmptyNote(isSearch: false) }
                }
            }
        }
        return list
    }
}

/// Above the rows: the pinned grid, then the Chief being created or why the create was refused.
/// With neither, the first row's top separator.
struct ChiefsListHeader: View {
    let tiles: [Chief]
    let chrome: ChiefsListChrome
    let actions: ChiefRowActions
    let open: @MainActor (Chief) -> Void
    @ScaledMetric(relativeTo: .body) private var scaledAvatar: CGFloat = Sizing.avatar

    var body: some View {
        VStack(spacing: 0) {
            if !tiles.isEmpty {
                ChiefTileGrid(chiefs: tiles, actions: actions, open: open)
            }
            if chrome.isCreating {
                ChiefCreatingRow()
                    .transition(.opacity)
            } else if let error = chrome.createError {
                ChiefsErrorLine(text: error)
            } else if tiles.isEmpty {
                // A plain list draws a separator above its first row, from the text column.
                ChiefRowSeparator(
                    leading: ChiefsSizing.gutter + min(max(scaledAvatar, Sizing.avatar), ChiefsSizing.avatarMax) + ChiefsSizing.avatarGap
                )
                .padding(.trailing, Spacing.l)
            }
        }
    }
}

/// A search's results: a list of its own for each text, read through the repository's search.
struct ChiefsSearchResults: View {
    let actions: ChiefRowActions
    let open: @MainActor (Chief) -> Void
    @State private var feed: PagedFeed<Chief>

    init(chiefs: any ChiefRepository, text: String, actions: ChiefRowActions, open: @escaping @MainActor (Chief) -> Void) {
        self.actions = actions
        self.open = open
        _feed = State(initialValue: PagedFeed<Chief>(chiefs.search(text)))
    }

    var body: some View {
        ChiefsList(feed: feed, isSearch: true, actions: actions, open: open)
            .task { await feed.run() }
    }
}
