#if os(iOS)
import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import Observation
import Testing
@testable import CmuxMobileShell

/// The tab bar's badges (``TabBadges``) change at most once an interval: each change updated the
/// whole tab view and laid out the tab on screen again, and a busy Mac changed the Workspaces count
/// several times a second, which dropped frames from the Settings list being scrolled.
@MainActor
@Suite struct TabBadgesTests {
    static func workspace(_ index: Int, attention: Bool) -> Workspace {
        Workspace(id: "w\(index)", macID: "m1", title: "Workspace \(index)", directory: "~/src",
                  tabs: [WorkspaceTab(id: "t\(index)", kind: .terminal, title: "zsh", subtitle: "~/src")],
                  lastActivityAt: Date(timeIntervalSince1970: 1_000_000 + Double(index)), needsAttention: attention)
    }

    static func store() -> AppStore {
        AppStore(teams: [Team(id: "t", name: "T", macs: [MacDevice(id: "m1", name: "Mac", isOnline: true)])],
                 activeTeamID: "t", workspaces: (0..<8).map { workspace($0, attention: false) }, feed: [],
                 tabMemory: .inMemory())
    }

    /// `count` of the eight workspaces need attention.
    static func attention(_ store: AppStore, _ count: Int) {
        store.updateWorkspaces(macID: "m1", rows: (0..<8).map { workspace($0, attention: $0 < count) })
    }

    /// A clock the test moves, and a wait that ends when the test says.
    @MainActor final class ManualClock {
        var now = ContinuousClock.now
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var waiting: Int { waiters.count }

        func wait(_ duration: Duration) async {
            await withCheckedContinuation { waiters.append($0) }
        }

        func advance(_ duration: Duration) {
            now = now.advanced(by: duration)
            let done = waiters
            waiters = []
            for waiter in done { waiter.resume() }
        }

        func badges(_ store: AppStore, feed: FeedStore = FeedStore(items: []), chief: ChiefCount = ChiefCount()) -> TabBadges {
            TabBadges(store: store, feedStore: feed, chief: { chief.count }, interval: .seconds(1), now: { [unowned self] in self.now },
                      wait: { [unowned self] in await self.wait($0) })
        }
    }

    /// The main Chief's unread count, as ``ChiefSources/tabBadge`` gives it.
    @MainActor @Observable final class ChiefCount {
        var count = 0
    }

    /// Each value the Workspaces badge changed to.
    @MainActor final class Seen {
        var values: [Int] = []
        func watch(_ badges: TabBadges) {
            withObservationTracking { _ = badges.workspaces } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.values.append(badges.workspaces)
                    self.watch(badges)
                }
            }
        }
    }

    /// Lets the badges' change handlers (main actor tasks) run.
    static func settle() async {
        for _ in 0..<8 { await Task.yield() }
    }

    @Test func aChangeAfterAQuietIntervalShowsAtOnce() async {
        let clock = ManualClock()
        let store = Self.store()
        let badges = clock.badges(store)
        #expect(badges.workspaces == 0)
        Self.attention(store, 1)
        await Self.settle()
        #expect(badges.workspaces == 1)
        clock.advance(.seconds(2))
        Self.attention(store, 3)
        await Self.settle()
        #expect(badges.workspaces == 3)
        #expect(clock.waiting == 0)
    }

    @Test func aBurstOfChangesIsOneChangeThenTheLatestCount() async {
        let clock = ManualClock()
        let store = Self.store()
        let badges = clock.badges(store)
        let seen = Seen()
        seen.watch(badges)
        // A busy Mac: the count moves ten times within one interval.
        for step in 1...10 {
            Self.attention(store, step % 8 + 1)
            await Self.settle()
        }
        #expect(store.attentionCount == 3)
        #expect(seen.values == [2], "the first change shows at once, the rest wait")
        #expect(clock.waiting == 1)
        clock.advance(.seconds(1))
        await Self.settle()
        #expect(badges.workspaces == 3)
        #expect(seen.values == [2, 3], "one more change at the interval's end, to the latest count")
    }

    @Test func theFeedBadgeFollowsItsOpenAsks() async {
        let clock = ManualClock()
        let feed = FeedStore(items: [], answersLocally: true)
        let badges = clock.badges(Self.store(), feed: feed)
        #expect(badges.feed == 0)
        feed.insert(FeedItem(id: "ask", kind: .needsInput, workspaceID: "w1", tabID: "t", agentName: "Claude", harness: "claude",
                             workspaceTitle: "cmux", markdown: "body", quote: nil, createdAt: Date(timeIntervalSince1970: 1_000_000)),
                    atTop: true)
        await Self.settle()
        #expect(feed.needsYouCount == 1)
        #expect(badges.feed == 1)
        feed.resolveElsewhere("ask", text: "Answered in the terminal")
        await Self.settle()
        #expect(badges.feed == 1, "within the interval it waits")
        clock.advance(.seconds(1))
        await Self.settle()
        #expect(badges.feed == 0)
    }

    /// Chief's tab counts the main Chief's unread messages, drawn and paced as Workspaces' count is.
    @Test func theChiefBadgeFollowsItsUnreadCount() async {
        let clock = ManualClock()
        let chief = ChiefCount()
        let badges = clock.badges(Self.store(), chief: chief)
        #expect(badges.chief == 0)
        chief.count = 1
        await Self.settle()
        #expect(badges.chief == 1, "a reply off screen shows at once")
        chief.count = 0
        await Self.settle()
        #expect(badges.chief == 1, "within the interval it waits")
        clock.advance(.seconds(1))
        await Self.settle()
        #expect(badges.chief == 0, "read, the badge clears")
    }
}
#endif
