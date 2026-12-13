import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A cold launch into a terminal (a shaped pair, 2026-12-13, 10 of 10 launches): the tab on
/// screen attached only after the Mac's whole Workspaces list was read, because its session is
/// made from the list's tree (`LiveCoordinator.terminalSession`). The first key waited about 5 s
/// and the keys typed before that were lost. A session is now made from what the phone kept of
/// the tab (`KeptTerminals`) and attaches as soon as the link serves, once the Mac confirms that
/// terminal is still on that surface; anything else waits for the list, as before.
@MainActor @Suite(.timeLimit(.minutes(3))) struct KeptTerminalAttachTests {
    func kept(_ daemon: FakeTerminalDaemon, _ channels: ChannelLog) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, terminalID: "term_a", open: {
            DaemonClient(channel: try await channels.open(on: link))
        }, fromKept: true)
        session.reattachBackoff = [0.02, 0.02, 0.02]
        return session
    }

    func commands(_ daemon: FakeTerminalDaemon) -> [String] {
        daemon.recorded.compactMap { $0["cmd"] as? String }
    }

    func typed(_ daemon: FakeTerminalDaemon) -> Data {
        daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
            .reduce(into: Data()) { $0.append($1) }
    }

    @Test func aKeptTerminalStillOnItsSurfaceAttachesWithoutTheList() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let session = kept(daemon, ChannelLog())
        defer { session.stop() }
        var stale = 0
        session.onKeptStale = { stale += 1 }
        session.start { _ in }
        try await waitUntil("the kept terminal to attach") { session.isAttached }
        let order = commands(daemon)
        let asked = try #require(order.firstIndex(of: "resolve-terminal"), "the Mac is asked where the kept terminal is")
        #expect(asked < order.firstIndex(of: "attach-surface")!, "before anything is attached")
        #expect(daemon.recorded.first { $0["cmd"] as? String == "resolve-terminal" }?["terminal_id"] as? String == "term_a")
        #expect(session.fromKept, "still a guess for the next attach until the list names the tab")
        #expect(!session.waitsForList)
        #expect(stale == 0)
    }

    /// The Mac's daemon restarted since the last run: the kept terminal is on another surface now,
    /// and surface 7 is some other tab. Nothing is attached until the list says what tab s7 is.
    @Test func aKeptTerminalOnAnotherSurfaceWaitsForTheListAndNeverAttachesByNumber() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 15, "term_b": 7]
        let session = kept(daemon, ChannelLog())
        defer { session.stop() }
        var stale = 0
        session.onKeptStale = { stale += 1 }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the stale kept terminal to wait for the list", within: .seconds(15)) { session.waitsForList }
        #expect(stale == 1)
        #expect(!commands(daemon).contains("attach-surface"), "never attached to whatever surface 7 is now")
        #expect(session.connectionState == .connecting(mac: nil), "it waits as a tab does before its list: no error, no exit")
        // The link's return and the person's Retry attach nothing either.
        session.reconnect()
        session.retryNow()
        for _ in 0..<50 { await Task.yield() }
        #expect(!commands(daemon).contains("attach-surface"))
        // Typed while it waits: held, in order.
        for key in ["l", "s", "\r"] { session.send(Data(key.utf8)) }

        // The list names tab s7: another terminal. The session attaches it, as a session made from the list does.
        session.listed(terminalID: "term_b")
        try await waitUntil("the listed tab to attach") { session.isAttached }
        #expect(!session.fromKept)
        #expect(!session.waitsForList)
        #expect(session.terminalID == "term_b")
        #expect(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" }?["surface"] as? Int == 7)
        try await waitUntil("the held keys") { typed(daemon) == Data("ls\r".utf8) }
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
        #expect(!events.contains { if case .exited = $0 { true } else { false } })
        #expect(stale == 1, "said once")
    }

    @Test func aKeptTerminalTheMacNoLongerHasWaitsForTheList() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = [:]
        let session = kept(daemon, ChannelLog())
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the unknown kept terminal to wait for the list", within: .seconds(15)) { session.waitsForList }
        #expect(!commands(daemon).contains("attach-surface"))
        #expect(commands(daemon).filter { $0 == "resolve-terminal" }.count == 1, "no retry round: the list decides")
        #expect(!events.contains { if case .exited = $0 { true } else { false } }, "the list says whether the tab is gone, not a guess")
    }

    /// A daemon older than `resolve-terminal` cannot confirm the guess: today's path.
    @Test func aDaemonThatCannotSayWhereTheTerminalIsWaitsForTheList() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = nil
        let session = kept(daemon, ChannelLog())
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the unconfirmed kept terminal to wait for the list", within: .seconds(15)) { session.waitsForList }
        #expect(!commands(daemon).contains("attach-surface"))
        session.listed(terminalID: nil)
        try await waitUntil("the listed tab to attach") { session.isAttached }
        #expect(session.terminalID == nil)
    }

    /// At launch the session exists before the link does. It waits for the link (which
    /// reattaches every session when it serves), never through the retries into "Can't reach".
    @Test func aKeptTerminalMadeBeforeTheLinkWaitsForItAndKeysGoInOrder() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        channels.takeLinkDown()
        let session = kept(daemon, channels)
        defer { session.stop() }
        session.reattachBackoff = []
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the first attach to find no link") { channels.refusedOpens > 0 && !session.isAttaching }
        #expect(session.connectionState == .connecting(mac: nil), "not \"Can't reach\": the link has not come yet")
        for key in ["g", "i", "t", "\r"] { session.send(Data(key.utf8)) }
        for _ in 0..<50 { await Task.yield() }
        #expect(session.connectionState == .connecting(mac: nil))
        let opens = channels.refusedOpens
        #expect(opens == 1, "no retry spins while there is no link")

        channels.restoreLink()
        session.reconnect()
        try await waitUntil("the kept terminal to attach on the link") { session.isAttached }
        try await waitUntil("the keys typed before the attach") { typed(daemon) == Data("git\r".utf8) }
        for _ in 0..<50 { await Task.yield() }
        #expect(typed(daemon) == Data("git\r".utf8), "each key once, in order")
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
        let order = commands(daemon)
        #expect(order.firstIndex(of: "resolve-terminal")! < order.firstIndex(of: "attach-surface")!)
        #expect(order.firstIndex(of: "attach-surface")! < order.firstIndex(of: "send")!)
    }

    /// A session made from the list is as before: its first attach asks nothing first.
    @Test func aListedTerminalAttachesAsBefore() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 15]
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, terminalID: "term_a") {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the listed terminal to attach") { session.isAttached }
        #expect(!session.fromKept)
        #expect(!commands(daemon).contains("resolve-terminal"))
    }
}

#if os(iOS)
/// A dial that never answers: the relaunched phone has no link to the Mac yet.
private struct NoLinkYetDialer: MacLinkDialer {
    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        try await Task.sleep(for: .seconds(3600)) // test: the link never comes up; stop() cancels it
        throw LinkError(code: "test", message: "never answers")
    }
}

/// The coordinator's half: which tabs get a session before their Mac's list, and what the list does to it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct KeptTerminalCoordinatorTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"

    func relaunched(_ kept: [KeptTerminals.Entry]) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-kept-terminal-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        snapshots.save(LiveSnapshot(
            teamID: "t-kept-terminal", teamName: "One",
            macs: [MacDevice(id: "m1", name: "mini", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: Date(timeIntervalSince1970: 1_000))]
        ), accountID: userID)
        snapshots.flush()
        let live = LiveCoordinator(
            store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory()),
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: NoLinkYetDialer(),
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
        live.keptTerminals = .inMemory(kept)
        return live
    }

    func tree(surface: Int, terminal: String) throws -> DaemonTree {
        let tab: [String: Any] = ["surface": surface, "kind": "pty", "title": "zsh", "terminal_id": "host-\(terminal)",
                                  "terminal_resource_id": terminal, "cwd": "/tmp/w"]
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["workspaces": [
            ["id": 1, "key": "ws1", "name": "w", "screens": [["active": true, "active_pane": 1, "panes": [["id": 1, "active_tab": 0, "tabs": [tab]]]]]],
        ]]])
        return try DaemonTree(reply: reply, macID: "m1")
    }

    func entry(_ tab: String, _ terminal: String, account: String? = nil, mac: String = "m1") -> KeptTerminals.Entry {
        KeptTerminals.Entry(account: account ?? userID, mac: mac, tab: tab, terminal: terminal, directory: "/tmp/kept")
    }

    @Test func aRelaunchedTerminalTabHasItsSessionBeforeTheList() throws {
        let macKey = "cmuxMobile.live.mac.t-kept-terminal"
        UserDefaults.standard.removeObject(forKey: macKey)
        defer { UserDefaults.standard.removeObject(forKey: macKey) }
        let live = relaunched([entry("s7", "term_a"), entry("s9", "term_x", account: "someone-else"), entry("s11", "term_y", mac: "m2")])
        defer { live.stop() }
        let owner = try #require(live.sessions["m1"], "the snapshot's Mac has its session at launch")
        #expect(owner.tree == nil, "the Mac's list has not come")

        let session = try #require(live.terminalSession(tabID: "s7", programName: "zsh", macID: "m1"),
                                   "the tab the phone kept gets its session before the list")
        defer { session.stop() }
        #expect(session.surface == 7)
        #expect(session.terminalID == "term_a")
        #expect(session.fromKept, "a guess the Mac confirms before anything is attached")
        #expect(live.hasLiveSession(tabID: "s7", macID: "m1"), "a placeholder page takes it too")
        // Nothing kept, another account's, another Mac's: the list, as before.
        #expect(live.terminalSession(tabID: "s8", programName: "zsh", macID: "m1") == nil)
        #expect(live.terminalSession(tabID: "s9", programName: "zsh", macID: "m1") == nil)
        #expect(live.terminalSession(tabID: "s11", programName: "zsh", macID: "m1") == nil)
        #expect(!live.hasLiveSession(tabID: "s8", macID: "m1"))
    }

    @Test func theListEndsTheGuess() throws {
        let macKey = "cmuxMobile.live.mac.t-kept-terminal"
        UserDefaults.standard.removeObject(forKey: macKey)
        defer { UserDefaults.standard.removeObject(forKey: macKey) }
        let live = relaunched([entry("s7", "term_a"), entry("s8", "term_gone")])
        defer { live.stop() }
        let owner = try #require(live.sessions["m1"])
        let session = try #require(live.terminalSession(tabID: "s7", programName: "zsh", macID: "m1"))
        defer { session.stop() }
        let gone = try #require(live.terminalSession(tabID: "s8", programName: "zsh", macID: "m1"))
        defer { gone.stop() }

        // The list: tab s7 shows another terminal now, and there is no tab s8.
        let listed = try tree(surface: 7, terminal: "term_b")
        #expect(listed.surfaces["s7"] == 7)
        owner.tree = listed
        live.terminalsListed(listed, session: owner)
        #expect(!session.fromKept)
        #expect(session.terminalID == "term_b", "the list's word, not the kept one")
        #expect(live.keptTerminals.entry(account: userID, macID: "m1", tabID: "s7")?.terminal == "term_b", "kept for the next launch")
        #expect(live.keptTerminals.entry(account: userID, macID: "m1", tabID: "s7")?.directory == "/tmp/w")
        #expect(live.keptTerminals.entry(account: userID, macID: "m1", tabID: "s8") == nil, "a tab the Mac no longer lists is forgotten")
        #expect(gone.fromKept, "never confirmed: it stays unattached")

        // With the list there, a session is made from it and never from what was kept.
        #expect(live.terminalSession(tabID: "s8", programName: "zsh", macID: "m1") == nil)
        let fresh = try #require(live.terminalSession(tabID: "s7", programName: "zsh", macID: "m1"))
        defer { fresh.stop() }
        #expect(!fresh.fromKept)
        #expect(fresh.terminalID == "term_b")
    }

    @Test func aTabOpenedFromTheListIsKeptForTheNextLaunch() throws {
        let macKey = "cmuxMobile.live.mac.t-kept-terminal"
        UserDefaults.standard.removeObject(forKey: macKey)
        defer { UserDefaults.standard.removeObject(forKey: macKey) }
        let live = relaunched([])
        defer { live.stop() }
        let owner = try #require(live.sessions["m1"])
        owner.tree = try tree(surface: 7, terminal: "term_a")
        let session = try #require(live.terminalSession(tabID: "s7", programName: "zsh", macID: "m1"))
        defer { session.stop() }
        #expect(!session.fromKept)
        #expect(live.keptTerminals.entry(account: userID, macID: "m1", tabID: "s7")
            == KeptTerminals.Entry(account: userID, mac: "m1", tab: "s7", terminal: "term_a", directory: "/tmp/w"))
    }
}

#endif

@Suite struct KeptTerminalsStoreTests {
    @Test func keepsTheNewestAndForgets() {
        let kept = KeptTerminals.inMemory()
        for index in 0..<(KeptTerminals.limit + 5) {
            kept.note(account: "a", macID: "m", tabID: "s\(index)", terminalID: "term_\(index)", directory: nil)
        }
        #expect(kept.entry(account: "a", macID: "m", tabID: "s0") == nil, "bounded: the oldest went")
        #expect(kept.entry(account: "a", macID: "m", tabID: "s5")?.terminal == "term_5")
        kept.note(account: "a", macID: "m", tabID: "s5", terminalID: "term_new", directory: "/x")
        #expect(kept.entry(account: "a", macID: "m", tabID: "s5")?.terminal == "term_new")
        #expect(kept.entry(account: "b", macID: "m", tabID: "s5") == nil)
        kept.forget(account: "a", macID: "m", tabID: "s5")
        #expect(kept.entry(account: "a", macID: "m", tabID: "s5") == nil)
    }

    @Test func aTabIDNamesItsSurface() {
        #expect(DaemonTree.surface(tabID: "s7") == 7)
        #expect(DaemonTree.surface(tabID: DaemonTree.tabID(surface: 269)) == 269)
        #expect(DaemonTree.surface(tabID: "a7") == nil)
        #expect(DaemonTree.surface(tabID: "s07") == nil)
        #expect(DaemonTree.surface(tabID: "s-1") == nil)
        #expect(DaemonTree.surface(tabID: "new-1") == nil)
    }
}
