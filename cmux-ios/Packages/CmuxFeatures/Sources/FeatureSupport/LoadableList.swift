import CmuxCore
import CmuxDesignSystem
import SwiftUI

/// A list drawn from a `Loadable`: skeleton while it loads, a failure card with Retry, an empty
/// state, or the rows. Every list screen in the app is this plus its own row.
public struct LoadableList<Item: Identifiable & Sendable, Row: View, Empty: View, Header: View>: View {
    let state: Loadable<[Item]>
    let skeletonLeadingSquare: CGFloat?
    let retry: () async -> Void
    let header: Header
    let row: (Item) -> Row
    let empty: Empty
    @Environment(\.theme) private var theme

    public init(
        _ state: Loadable<[Item]>,
        skeletonLeadingSquare: CGFloat? = nil,
        retry: @escaping () async -> Void,
        @ViewBuilder header: () -> Header,
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: () -> Empty
    ) {
        self.state = state
        self.skeletonLeadingSquare = skeletonLeadingSquare
        self.retry = retry
        self.header = header()
        self.row = row
        self.empty = empty()
    }

    public var body: some View {
        switch state {
        case .idle, .loading:
            VStack(spacing: 0) {
                header
                SkeletonList(leadingSquare: skeletonLeadingSquare)
                Spacer(minLength: 0)
            }
        case let .failed(message):
            VStack(spacing: 0) {
                header
                FailureCard(title: "Couldn't load", message: LocalizedStringKey(message)) { Task { await retry() } }
                    .padding(theme.metrics.sideMargin)
                Spacer(minLength: 0)
            }
        case let .loaded(items) where items.isEmpty:
            VStack(spacing: 0) {
                header
                empty
            }
        case let .loaded(items):
            List {
                header
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                ForEach(items) { item in
                    row(item)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: theme.metrics.sideMargin, bottom: 8, trailing: theme.metrics.sideMargin))
                }
            }
            .listStyle(.plain)
            .refreshable { await retry() }
        }
    }
}

extension LoadableList where Header == EmptyView {
    public init(
        _ state: Loadable<[Item]>,
        skeletonLeadingSquare: CGFloat? = nil,
        retry: @escaping () async -> Void,
        @ViewBuilder row: @escaping (Item) -> Row,
        @ViewBuilder empty: () -> Empty
    ) {
        self.init(state, skeletonLeadingSquare: skeletonLeadingSquare, retry: retry, header: { EmptyView() }, row: row, empty: empty)
    }
}
