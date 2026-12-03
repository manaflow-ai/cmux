#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

/// The Feed list's header (PagedList's `pagedHeader`): the filter chips, a refresh error, and the
/// connecting or empty state when no event shows. Its own view, so a chip's count or the selected chip
/// redraws it in place, and a change of its height above the reader moves nothing they read.
struct FeedListHeader: View {
    let store: FeedStore
    let reconnect: @MainActor () async -> Void

    /// The filter chips, a refresh error and an empty or connecting state, above the events.
    var body: some View {
        VStack(spacing: 0) {
            chips
            if let refreshError = store.refreshError {
                refreshErrorRow(refreshError)
            }
            switch FeedEmptyBody.resolve(isEmpty: store.visibleItems.isEmpty, sync: store.syncState,
                                         filter: store.filter, known: store.hasKnownData) {
            case .connecting: connectingState
            case .noEvents: noEventsState
            case nil: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.cmuxMobileBackground)
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(FeedFilter.allCases, id: \.self) { filter in
                    Button {
                        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { store.filter = filter }
                    } label: {
                        HStack(spacing: 10) {
                            Text(filter.rawValue)
                            if filter == .needsYou, store.needsYouCount > 0 {
                                Text("\(store.needsYouCount)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.cmuxMobileOnAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(Color.cmuxMobileAccent, in: .capsule)
                                    .contentTransition(.numericText())
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        // Grows with Dynamic Type: at AX sizes the text and badge stay inside the capsule.
                        .frame(minHeight: 36)
                        .cmuxMobilePressBackground(store.filter == filter ? Color.cmuxMobileFillSelected : Color.clear, in: .capsule)
                        // 44 pt target around the 36 pt capsule.
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFillInLabel)
                    .accessibilityAddTraits(store.filter == filter ? .isSelected : [])
                }
            }
            // 16 pt: the first chip's capsule shares a left edge with the rows' avatars
            // (FeedRowLayout's avatar x) and the navigation bar's leading button.
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .trailingOverflowFade(width: 32)
        .padding(.vertical, 2)
        .sensoryFeedback(.selection, trigger: store.filter)
    }

    private func refreshErrorRow(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            Text(message).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            RetryButton { await store.retry(reconnect: reconnect) }
                .accessibilityIdentifier("feed.retry")
            Button {
                store.clearRefreshError()
            } label: {
                Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(width: 28, height: 28)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    /// No events known yet and the Mac has not answered: not "Nothing yet".
    private var connectingState: some View {
        VStack(spacing: 10) {
            CmuxSpinner()
            Text("Connecting to your Mac…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 160)
        .accessibilityIdentifier("feed.connecting")
        .placeholderBound("feed.connecting", .milliseconds(0))
    }

    private var noEventsState: some View {
        VStack(spacing: 6) {
            Image(systemName: store.filter == .all ? "bubble.left.and.text.bubble.right" : "line.3.horizontal.decrease")
                .font(.system(size: 28))
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            Text(store.filter == .all ? "No events" : "No matching events").font(.headline)
            Text(store.filter == .all ? "Agent updates, questions and finished tasks show up here." : "Try another filter.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if store.filter != .all {
                Button("Show all") { store.filter = .all }
                    .buttonStyle(CmuxMobileCapsuleButtonStyle(.primary))
                    .padding(.top, 14)
            }
        }
        .padding(.top, 160)
    }

}

/// The "N new" pill (PagedList's newest-rows indicator): events that arrived above the reader while they
/// read further down, and new events the store counted while the Feed was away from its top. A tap goes
/// to the top. It stays through its jump, so a second tap on the same spot never reaches the row moving
/// under it.
struct FeedNewPill: View {
    let newest: PagedListNewest
    let store: FeedStore
    let model: FeedPagedModel

    var body: some View {
        let count = newest.unseen + store.unseenNewIDs.count
        Group {
            if count > 0, newest.isAway {
                Button {
                    newest.jump()
                    store.clearUnseen()
                } label: {
                    Label("\(count) new", systemImage: "arrow.up")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        // The whole capsule takes the tap.
                        .contentShape(.capsule)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityIdentifier("feed.newPill")
                .transition(.offset(y: -12).combined(with: .opacity))
            }
        }
        .onAppear { model.jumpToTop = newest.jump }
        .onChange(of: newest.isAway) { if !newest.isAway { store.clearUnseen() } }
    }
}
#endif
