import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// Redundant-UI audit workspaces-09 (I40): the live layer never dials a teammate's Mac (its
/// `listedMacs`), and the store's `teammateMacIDs` names the same Macs so the Workspaces list and
/// the tab badge leave them out, from the first frame a cold launch restores.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct TeammateMacsLeftOutTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"

    @Test func aRestoredTeammatesMacIsNamedBeforeTheServiceAnswers() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-teammate-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: "t1", teamName: "One",
            macs: [MacDevice(id: "mine", name: "Studio", isOnline: true, ownerUserID: userID),
                   MacDevice(id: "theirs", name: "Lawrence's Mac", isOnline: true, ownerUserID: "someone-else"),
                   MacDevice(id: "unknown", name: "Old Mac", isOnline: false)],
            linkedMacID: "mine",
            workspaces: ["mine": .init(workspaces: [], savedAt: saved)]
        ), accountID: userID)
        snapshots.flush()
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: MockDialer(fail: false),
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
        defer { live.stop() }
        // The snapshot's own Macs and one with no owner (an older snapshot) stay listed.
        #expect(store.teammateMacIDs == ["theirs"])
        #expect(!live.canLink(macID: "theirs"))
        #expect(live.canLink(macID: "mine"))
    }
}
#endif
