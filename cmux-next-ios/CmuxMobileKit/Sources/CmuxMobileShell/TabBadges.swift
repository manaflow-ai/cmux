#if os(iOS)
import CmuxMobileFeed
import CmuxMobileModel
import Observation

/// The tab bar's badge counts, at most one change a second.
///
/// Every badge change updates the whole `TabView` in ``ShellTabs``, and that update lays out the
/// tab on screen again. While a Mac's agents are busy the Workspaces count can change several
/// times a second, and each update dropped frames from whatever the person was scrolling, the
/// Settings list included. The first change after a quiet second shows at once; later ones in
/// that second wait for its end, so the badge always settles on the latest count.
@MainActor
@Observable
final class TabBadges {
    private(set) var workspaces: Int
    private(set) var feed: Int

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let feedStore: FeedStore
    @ObservationIgnored private let interval: Duration
    /// The clock and the wait for a second's end: the tests step both.
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let wait: @MainActor (Duration) async -> Void
    @ObservationIgnored private var lastApplied: ContinuousClock.Instant?
    @ObservationIgnored private var pending = false

    init(store: AppStore, feedStore: FeedStore = .shared, interval: Duration = .seconds(1),
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.store = store
        self.feedStore = feedStore
        self.interval = interval
        self.now = now
        self.wait = wait
        workspaces = store.attentionCount
        feed = feedStore.needsYouCount
        follow()
    }

    private func follow() {
        withObservationTracking {
            _ = store.attentionCount
            _ = feedStore.needsYouCount
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.changed()
                self.follow()
            }
        }
    }

    private func changed() {
        guard !pending else { return }
        let elapsed = lastApplied.map { now() - $0 }
        guard let elapsed, elapsed < interval else { return apply() }
        pending = true
        Task { @MainActor [weak self, interval, wait] in
            await wait(interval - elapsed)
            guard let self else { return }
            self.pending = false
            self.apply()
        }
    }

    private func apply() {
        lastApplied = now()
        let workspaces = store.attentionCount
        let feed = feedStore.needsYouCount
        if workspaces != self.workspaces { self.workspaces = workspaces }
        if feed != self.feed { self.feed = feed }
    }
}
#endif
