import Foundation
import Testing
@testable import CmuxMobileLive

/// The chat list's watch pauses while no chat list is on screen and follows from its cursor when
/// one comes back (`AcpmuxHub+ListPause.swift`). Leo, on a throttled cellular plan: "it's just a
/// refreshed thing that doesnt even serve up the cache". Returning must show the Mac's list as it
/// is now, never a blank or an old one: the regression these guard.
@MainActor
@Suite struct AcpmuxListPauseTests {
    typealias Mac = AcpmuxListFollowTests.Mac
    typealias Channel = AcpmuxListFollowTests.Channel

    static func hub(holding mac: Mac, pauses: Bool = true) async -> AcpmuxHub {
        let (hub, _) = await AcpmuxListFollowTests.hubHoldingTheList(of: mac)
        hub.listPauseEnabled = { pauses }
        return hub
    }

    /// Hidden: one pause, and the Mac stops sending the list. Back: the rows changed and gone
    /// while it was hidden are on screen at once, read as the changes only, and the watch is on.
    @Test func returnShowsFreshContent() async throws {
        let mac = Mac(chats: 500)
        let hub = await Self.hub(holding: mac)
        var events: [AcpmuxHub.WatchEvent] = []
        hub.onWatchEvent = { events.append($0) }
        mac.forget()

        hub.listShown(false)
        await hub.listWatchTask?.value
        #expect(mac.methods == ["_acpmux/watch"])
        #expect(mac.rowsRead == 0)
        #expect(!mac.isWatching)
        #expect(hub.sessions.count == 500, "the rows held stay")

        // While hidden: two chats change, one goes.
        mac.change("s1")
        mac.change("s2", status: "waiting")
        mac.remove("s499")
        mac.forget()

        hub.listShown(true)
        await hub.listWatchTask?.value
        #expect(mac.isWatching)
        #expect(mac.methods.first == "_acpmux/watch")
        #expect(mac.rowsRead == 2, "only the changes are read")
        #expect(hub.sessions["s1"]?.status == "running")
        #expect(hub.sessions["s2"]?.status == "waiting")
        #expect(hub.sessions["s499"] == nil)
        #expect(hub.sessions.count == 499)
        #expect(events.contains { if case .sessionsChanged = $0 { true } else { false } })
    }

    /// A hub that does not hold the whole list (no cursor to follow) reads the newest page on
    /// return: the list is current, not left as it was.
    @Test func returnWithoutACursorReadsTheNewestPage() async throws {
        let mac = Mac(chats: 20)
        mac.follows = false
        let hub = await Self.hub(holding: mac)
        hub.listShown(false)
        await hub.listWatchTask?.value
        #expect(!mac.isWatching)
        mac.change("s3")
        hub.listShown(true)
        await hub.listWatchTask?.value
        #expect(mac.isWatching)
        #expect(hub.sessions["s3"]?.status == "running")
        #expect(hub.sessions.count == 20)
    }

    /// A reconnect while the list is hidden watches (its first page) and then pauses again, and
    /// the return after it still follows.
    @Test func aReconnectWhileHiddenPausesAgain() async throws {
        let mac = Mac(chats: 50)
        let hub = await Self.hub(holding: mac)
        hub.listShown(false)
        await hub.listWatchTask?.value
        #expect(!mac.isWatching)
        await hub.bind(Channel(mac))
        #expect(await hub.waitUntilReady(timeout: AcpmuxListFollowTests.wait, clock: ContinuousClock()))
        await hub.listWatchTask?.value
        #expect(!mac.isWatching, "the new connection's watch is paused again")
        mac.change("s7")
        hub.listShown(true)
        await hub.listWatchTask?.value
        #expect(mac.isWatching)
        #expect(hub.sessions["s7"]?.status == "running")
    }

    /// Off by default: hiding the list sends nothing and the watch stays on.
    @Test func offByDefaultNothingPauses() async throws {
        #expect(!AcpmuxListPause.enabled(UserDefaults(suiteName: "list-pause-\(UUID())")!))
        let mac = Mac(chats: 10)
        let hub = await Self.hub(holding: mac, pauses: false)
        mac.forget()
        hub.listShown(false)
        await hub.listWatchTask?.value
        #expect(mac.methods.isEmpty)
        #expect(mac.isWatching)
    }

    /// A pull to refresh while paused (a follow turns the watch on) leaves the list paused.
    @Test func aFollowWhilePausedPausesAgain() async throws {
        let mac = Mac(chats: 10)
        let hub = await Self.hub(holding: mac)
        hub.listShown(false)
        await hub.listWatchTask?.value
        mac.change("s4")
        _ = try await hub.followList(timeout: .seconds(5))
        #expect(hub.sessions["s4"]?.status == "running")
        await hub.listWatchTask?.value
        #expect(!mac.isWatching)
    }
}
