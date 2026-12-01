import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// The Feed answers on the Mac whose agent asked (user report 2026-10-21: a
/// Codex "Needs permission" card from the second Mac said "Not connected to
/// your Mac. Nothing was sent." while both Macs read "Connected").
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct MultiMacFeedTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"
    static let teamKey = "cmuxMobile.live.mac.t-multimac-feed"

    /// The coordinator's clock: its links' heartbeats and probe bounds, the idle close and its
    /// other timers move only when a test moves it, never because the runner was slow.
    let clock = LinkTestClock()

    func coordinator(store: AppStore, feed: FeedStore, dialer: PerMacDialer) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-multimac-feed-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: "t-multimac-feed", teamName: "One",
            macs: [MacDevice(id: "m1", name: "Aziz's MacBook Pro", isOnline: true),
                   MacDevice(id: "m2", name: "Abdulaziz's MacBook Pro (2)", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: saved), "m2": .init(workspaces: [], savedAt: saved)]
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: feed, snapshots: snapshots, clock: clock
        )
    }

    func emptyStore() -> AppStore {
        AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
    }

    /// Ends a test: its coordinator stopped, the clock lets every timer still waiting go.
    func end(_ live: LiveCoordinator) {
        live.stop()
        clock.stop()
    }

    func settle(_ done: () -> Bool) async {
        // No deadline of its own: 3000 sleeps ended before a busy kit run's main actor had
        // applied the state waited for (cmux#40635). The suite's time limit bounds a hang.
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    /// The Feed keeps a way to answer for as long as the coordinator lives.
    /// Its actions were made and dropped at once (a weak reference), so every
    /// inline answer failed with "Not connected to your Mac. Nothing was sent."
    @Test func theFeedCanAnswerWhileSignedIn() {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let feed = FeedStore(items: [])
        let live = coordinator(store: emptyStore(), feed: feed, dialer: PerMacDialer())
        defer { end(live) }
        #expect(feed.actions != nil)
    }

    @Test func feedRecoverySkipsSleepingMacsAndStartsOnlineMacsTogether() async {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let store = emptyStore()
        let live = coordinator(store: store, feed: FeedStore(items: []), dialer: PerMacDialer())
        defer { end(live) }
        store.teams[0].macs.append(MacDevice(id: "sleeping", name: "Demo sleeping Mac", isOnline: false))
        let (entered, record) = AsyncStream<String>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        var started = Set<String>()
        let deadline = Task {
            // A watchdog only: it ends the streams if the two calls never both enter.
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            record.finish()
            resume.finish()
        }
        defer { deadline.cancel() }
        let work = Task { @MainActor in
            await live.reconnectFeeds { macID in
                started.insert(macID)
                record.yield(macID)
                // Both calls must enter before either can complete.
                if macID == "m1" { for await _ in release { break } }
            }
            record.finish()
        }
        for await _ in entered {
            if started.count == 2 { break }
        }
        #expect(started == ["m1", "m2"])
        resume.yield(())
        resume.finish()
        await work.value
    }
}
#endif
