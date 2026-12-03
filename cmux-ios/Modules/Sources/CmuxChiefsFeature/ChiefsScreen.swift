import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// The Chiefs tab's root: the account's Chiefs as Messages lists conversations. The pinned Chiefs
/// are a grid of tiles, then every other Chief is a row, newest first, each with its avatar, name,
/// where it runs, preview, time, unread dot and typing. The bar has compose; search is the
/// drawer under the bar, shown by a pull-down.
///
/// The list is paged and windowed (``PagedFeed``): an account with thousands of Chiefs opens as
/// fast as one with three.
public struct ChiefsScreen: View {
    let chiefs: any ChiefRepository
    let open: @MainActor (Chief) -> Void
    @State private var feed: PagedFeed<Chief>
    @State private var query = ""
    @State private var chrome = ChiefsListChrome()
    /// A row's change the repository refused.
    @State private var failure: UserFacingError?
    /// Delete Conversation from List's question is up for this Chief.
    @State private var deleting: Chief?

    public init(chiefs: any ChiefRepository, open: @escaping @MainActor (Chief) -> Void) {
        self.chiefs = chiefs
        self.open = open
        let feed = PagedFeed<Chief>(chiefs)
        // A failed read says what the repository said, in its own words.
        feed.model.message = { error in
            (error as? UserFacingError)?.message ?? String(localized: "Check your connection and try again.")
        }
        _feed = State(initialValue: feed)
    }

    public var body: some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let actions = ChiefRowActions(chiefs: chiefs, report: { failure = $0 }, askToDelete: { deleting = $0 })
        Group {
            if needle.isEmpty {
                ChiefsList(feed: feed, isSearch: false, actions: actions, open: open, chrome: chrome, showHidden: showHidden)
                    // Back on the list: its first page is read again, then it follows live changes.
                    .task { await feed.run() }
            } else {
                // A new text is a new list: its own pages, window and scroll position.
                ChiefsSearchResults(chiefs: chiefs, text: needle, actions: actions, open: open)
                    .id(needle)
            }
        }
        .background { Palette.bg.color.ignoresSafeArea() }
        // Rows kept while a refresh failed: the toast takes its own room and covers no row.
        .safeAreaInset(edge: .top, spacing: 0) {
            ChiefsRefreshBanner(isShown: needle.isEmpty && feed.model.refreshFailure != nil) {
                Task { await feed.refresh() }
            }
        }
        // The search field, as the native drawer revealed by a pull-down.
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .background { ChiefsPullDownSearch(isReady: feed.model.phase == .loaded && !feed.model.items.isEmpty) }
        // No visible title: the list sits right under the toolbar. The title still names the
        // screen for VoiceOver and the back menu.
        .navigationTitle("Chiefs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Chief", systemImage: "square.and.pencil") { create() }
                    .disabled(chrome.isCreating)
                    .accessibilityIdentifier("home.compose")
            }
        }
        .confirmationDialog(
            "Are you sure you want to delete this conversation?", isPresented: deletingShown, titleVisibility: .visible,
            presenting: deleting
        ) { chief in
            Button("Delete", role: .destructive) { hide(chief) }
                .accessibilityIdentifier("home.delete.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It leaves your Chiefs list on this iPhone. A new message brings it back, and Show Hidden Conversations lists it again.")
        }
        .alert(failure?.title ?? "", isPresented: failureShown, presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let message = failure.message { Text(message) }
        }
        .task {
            for await count in chiefs.hiddenCount() {
                chrome.hiddenCount = count
            }
        }
    }

    private var deletingShown: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    /// Creating is instant: no form. The new Chief shows as a row at once and opens as soon as it exists.
    private func create() {
        guard !chrome.isCreating else { return }
        chrome.isCreating = true
        chrome.createError = nil
        Task {
            defer { chrome.isCreating = false }
            do throws(UserFacingError) {
                let chief = try await chiefs.create()
                open(chief)
            } catch {
                chrome.createError = [error.title, error.message].compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    private func hide(_ chief: Chief) {
        Haptics.selection()
        Task {
            do throws(UserFacingError) {
                try await chiefs.hide(chief.id)
            } catch {
                failure = error
            }
        }
    }

    private func showHidden() {
        Task { await chiefs.showHidden() }
    }
}
