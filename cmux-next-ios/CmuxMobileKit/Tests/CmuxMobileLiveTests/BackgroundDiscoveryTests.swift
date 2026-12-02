import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// Mac discovery (`GET /me/macs`) starts once the service answers with the
/// account's teams (#55048: the cached roster alone does not start it), and the
/// background leaves it running; the foreground looks again at once.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct BackgroundDiscoveryCoordinatorTests {
    @Test func discoveryStartsWithTheServiceAnswerAndTheForegroundLooksAgain() async {
        let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
        // No answers: requests stay open, so only the lifecycle calls change anything.
        ServiceStub.install(host: host) { _ in nil }
        let clock = LinkTestClock()
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-bg-quiet-\(UUID().uuidString)")
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let userID = "user-\(UUID().uuidString)"
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: MockDialer(fail: false),
            feedStore: FeedStore(items: []), snapshots: LiveSnapshotStore(directory: directory), clock: clock,
            watchesConnectivity: false
        )
        defer {
            live.stop()
            clock.stop()
        }
        // Until Stack answers, the sidebar shows the cached roster without starting discovery.
        LiveCoordinator.showAccountTeams([], selectedID: nil, userID: userID, in: store)
        #expect(store.activeTeamID == "personal-\(userID)")
        LiveCoordinator.showAccountTeams([AppStore.AccountTeam(id: "kept", name: "Kept")], selectedID: "kept", userID: userID, in: store)
        #expect(store.teams.map(\.id) == ["kept", "personal-\(userID)"])
        #expect(!live.isDiscovering)
        live.applyAccountTeams([AppStore.AccountTeam(id: "t1", name: "One")], selectedID: "t1")
        #expect(store.teams.map(\.id) == ["t1", "personal-\(userID)"])
        #expect(live.isDiscovering)
        live.background()
        #expect(live.isDiscovering)
        live.foreground()
        #expect(live.isDiscovering)
    }
}
#endif
