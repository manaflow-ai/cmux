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

/// The whole path a relaunch takes, without the coordinator (which is iOS only and only calls
/// these): where the tab's session is made from, the attach on the link while the list is still
/// being read, and what the list does when it comes. Runs in the kit's macOS swift test.
@MainActor @Suite(.timeLimit(.minutes(3))) struct KeptTerminalBeforeTheListTests {
    func tree(surface: Int, terminal: String?, cwd: String = "/tmp/w") throws -> DaemonTree {
        var tab: [String: Any] = ["surface": surface, "kind": "pty", "title": "zsh", "cwd": cwd]
        if let terminal {
            tab["terminal_id"] = "host-\(terminal)"
            tab["terminal_resource_id"] = terminal
        }
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["workspaces": [
            ["id": 1, "key": "ws1", "name": "w", "screens": [["active": true, "active_pane": 1, "panes": [["id": 1, "active_tab": 0, "tabs": [tab]]]]]],
        ]]])
        return try DaemonTree(reply: reply, macID: "m1")
    }

    func kept(_ entries: [(tab: String, terminal: String, account: String, mac: String)]) -> KeptTerminals {
        .inMemory(entries.map { KeptTerminals.Entry(account: $0.account, mac: $0.mac, tab: $0.tab, terminal: $0.terminal, directory: "/tmp/kept") })
    }

    /// The session the coordinator makes at `place` (`LiveCoordinator.terminalSession`).
    func session(at place: KeptTerminals.Place, _ daemon: FakeTerminalDaemon, _ channels: ChannelLog,
                 store: KeptTerminals, tab: String) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: place.surface, terminalID: place.terminalID, tabResourceID: place.tabResourceID, open: {
            DaemonClient(channel: try await channels.open(on: link))
        }, fromKept: place.kept)
        session.reattachBackoff = [0.02, 0.02, 0.02]
        if place.kept { session.onKeptStale = { store.forget(account: "a", macID: "m1", tabID: tab) } }
        return session
    }

    func typed(_ daemon: FakeTerminalDaemon) -> Data {
        daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
            .reduce(into: Data()) { $0.append($1) }
    }

    @Test func beforeTheListOnlyAKeptTabOfThisAccountAndMacHasAPlace() throws {
        let store = kept([("s7", "term_a", "a", "m1"), ("s9", "term_x", "b", "m1"), ("s11", "term_y", "a", "m2"), ("new-1", "term_z", "a", "m1")])
        #expect(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil) == KeptTerminals.Place(surface: 7, terminalID: "term_a", kept: true))
        #expect(store.place(tabID: "s8", account: "a", macID: "m1", tree: nil) == nil, "nothing kept: the list, as before")
        #expect(store.place(tabID: "s9", account: "a", macID: "m1", tree: nil) == nil, "another account's")
        #expect(store.place(tabID: "s11", account: "a", macID: "m1", tree: nil) == nil, "another Mac's")
        #expect(store.place(tabID: "new-1", account: "a", macID: "m1", tree: nil) == nil, "a tab id that names no surface")
    }

    @Test func withTheListOnlyTheListCounts() throws {
        let store = kept([("s7", "term_a", "a", "m1"), ("s8", "term_gone", "a", "m1")])
        let listed = try tree(surface: 7, terminal: "term_b")
        #expect(store.place(tabID: "s7", account: "a", macID: "m1", tree: listed) == KeptTerminals.Place(surface: 7, terminalID: "term_b", kept: false))
        #expect(store.place(tabID: "s8", account: "a", macID: "m1", tree: listed) == nil, "kept, but the Mac lists no such tab")
        // A session made from the list is kept for the next launch; one made from a guess is not written back.
        let fresh = KeptTerminals.inMemory()
        fresh.opened(KeptTerminals.Place(surface: 7, terminalID: "term_b", kept: false), tabID: "s7", account: "a", macID: "m1", tree: listed)
        #expect(fresh.entry(account: "a", macID: "m1", tabID: "s7")
            == KeptTerminals.Entry(account: "a", mac: "m1", tab: "s7", terminal: "term_b", directory: "/tmp/w"))
        fresh.opened(KeptTerminals.Place(surface: 9, terminalID: "term_q", kept: true), tabID: "s9", account: "a", macID: "m1", tree: nil)
        #expect(fresh.entry(account: "a", macID: "m1", tabID: "s9") == nil)
    }

    /// A Mac that lists no terminal ids (the second slim row, `list-workspaces-slim-v2`) names the
    /// tab instead.
    func tabTree(surface: Int, tab resource: String) throws -> DaemonTree {
        let tab: [String: Any] = ["surface": surface, "kind": "pty", "title": "zsh", "cwd": "/tmp/w", "tab_resource_id": resource]
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["workspaces": [
            ["id": 1, "key": "ws1", "name": "w", "screens": [["active": true, "active_pane": 1, "panes": [["id": 1, "active_tab": 0, "tabs": [tab]]]]]],
        ]]])
        return try DaemonTree(reply: reply, macID: "m1")
    }

    /// A list that names no terminal: the tab is kept by its own id, and the next launch has the
    /// Mac confirm that tab is still on the surface before it attaches, as it does for a terminal id.
    @Test func aTabListedWithNoTerminalIsKeptByItsTabAndAttachesBeforeTheNextList() async throws {
        let listed = try tabTree(surface: 7, tab: "tab_a")
        let store = KeptTerminals.inMemory()
        let fromList = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: listed))
        #expect(fromList == KeptTerminals.Place(surface: 7, terminalID: nil, tabResourceID: "tab_a", kept: false))
        store.opened(fromList, tabID: "s7", account: "a", macID: "m1", tree: listed)
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")
            == KeptTerminals.Entry(account: "a", mac: "m1", tab: "s7", terminal: nil, tabResource: "tab_a", directory: "/tmp/w"))

        // The next launch, before the list.
        let place = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil), "a session before the list")
        #expect(place == KeptTerminals.Place(surface: 7, terminalID: nil, tabResourceID: "tab_a", kept: true))
        let daemon = FakeTerminalDaemon()
        daemon.tabs = ["tab_a": 7]
        let session = session(at: place, daemon, ChannelLog(), store: store, tab: "s7")
        defer { session.stop() }
        #expect(session.fromKept)
        session.start { _ in }
        try await waitUntil("the kept tab to attach with no list") { session.isAttached }
        let order = daemon.recorded.compactMap { $0["cmd"] as? String }
        let asked = try #require(order.firstIndex(of: "resolve-terminal"), "the Mac is asked where the kept tab is")
        #expect(asked < order.firstIndex(of: "attach-surface")!, "before anything is attached")
        #expect(daemon.recorded.first { $0["cmd"] as? String == "resolve-terminal" }?["tab"] as? String == "tab_a")

        // The list comes and agrees: nothing reattaches, the guess ends, the tab stays kept.
        let attaches = order.filter { $0 == "attach-surface" }.count
        store.listed(listed, account: "a", macID: "m1", sessions: [("s7", session)])
        for _ in 0..<50 { await Task.yield() }
        #expect(!session.fromKept)
        #expect(session.tabResourceID == "tab_a")
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == attaches, "no second attach")
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")?.tabResource == "tab_a")
    }

    /// The kept tab is on another surface now (the Mac's daemon restarted), or the daemon cannot
    /// say by tab (older than `terminal-by-tab-v1`): surface 7 is never attached by its number.
    @Test(arguments: [true, false]) func aKeptTabNotConfirmedOnItsSurfaceWaitsForTheList(daemonSaysByTab: Bool) async throws {
        let store = KeptTerminals.inMemory([KeptTerminals.Entry(account: "a", mac: "m1", tab: "s7", terminal: nil, tabResource: "tab_a", directory: nil)])
        let place = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil))
        let daemon = FakeTerminalDaemon()
        daemon.tabs = daemonSaysByTab ? ["tab_a": 15, "tab_b": 7] : nil
        let session = session(at: place, daemon, ChannelLog(), store: store, tab: "s7")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the unconfirmed kept tab to wait for the list", within: .seconds(15)) { session.waitsForList }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "attach-surface" }, "never attached to whatever surface 7 is now")
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7") == nil, "the next launch does not try it again")

        // The list names tab s7 as another tab: the session attaches it and follows that tab from now on.
        store.listed(try tabTree(surface: 7, tab: "tab_b"), account: "a", macID: "m1", sessions: [("s7", session)])
        try await waitUntil("the listed tab to attach") { session.isAttached }
        #expect(session.tabResourceID == "tab_b")
        #expect(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" }?["surface"] as? Int == 7)
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")?.tabResource == "tab_b")
    }

    /// The defect: the restored tab attached only once the whole list was in. Here the list never
    /// comes; the tab attaches on the link and takes the keys typed before it, in order.
    @Test func theRestoredTabAttachesAndTakesKeysWhileTheListIsStillBeingRead() async throws {
        let store = kept([("s7", "term_a", "a", "m1")])
        let place = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil), "a session before the list")
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        channels.takeLinkDown()
        let session = session(at: place, daemon, channels, store: store, tab: "s7")
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the first attach to find no link") { channels.refusedOpens > 0 && !session.isAttaching }
        for key in ["l", "s", "\r"] { session.send(Data(key.utf8)) }
        // The link serves (the coordinator reattaches its sessions then); no list has come.
        channels.restoreLink()
        session.reconnect()
        try await waitUntil("the restored tab to attach with no list") { session.isAttached }
        try await waitUntil("the keys typed before the attach") { typed(daemon) == Data("ls\r".utf8) }
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")?.terminal == "term_a", "confirmed: still kept")

        // The list comes and agrees: nothing reattaches, the guess ends.
        let attaches = daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count
        store.listed(try tree(surface: 7, terminal: "term_a"), account: "a", macID: "m1", sessions: [("s7", session)])
        for _ in 0..<50 { await Task.yield() }
        #expect(!session.fromKept)
        #expect(session.isAttached)
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == attaches, "no second attach")
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")?.directory == "/tmp/w", "renewed from the list")
    }

    /// The kept id is stale (the Mac's daemon restarted: surface 7 is another terminal now). The
    /// wrong surface is never attached; the list's word attaches the right one and the keys follow.
    @Test func aStaleKeptTabFallsBackToTheListAndNeverAttachesTheWrongSurface() async throws {
        let store = kept([("s7", "term_a", "a", "m1"), ("s8", "term_gone", "a", "m1")])
        let place = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil))
        let gonePlace = try #require(store.place(tabID: "s8", account: "a", macID: "m1", tree: nil))
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 15, "term_b": 7]
        let session = session(at: place, daemon, ChannelLog(), store: store, tab: "s7")
        defer { session.stop() }
        let goneDaemon = FakeTerminalDaemon()
        goneDaemon.terminals = [:]
        let gone = self.session(at: gonePlace, goneDaemon, ChannelLog(), store: store, tab: "s8")
        defer { gone.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        gone.start { _ in }
        try await waitUntil("both stale tabs to wait for the list", within: .seconds(15)) { session.waitsForList && gone.waitsForList }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "attach-surface" }, "surface 7 is another terminal: never attached by number")
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7") == nil, "forgotten: the next launch does not try it")
        for key in ["l", "s", "\r"] { session.send(Data(key.utf8)) }

        // The list: tab s7 shows term_b, and there is no tab s8.
        store.listed(try tree(surface: 7, terminal: "term_b"), account: "a", macID: "m1", sessions: [("s7", session), ("s8", gone)])
        try await waitUntil("the listed tab to attach") { session.isAttached }
        #expect(session.terminalID == "term_b")
        #expect(!session.fromKept)
        try await waitUntil("the held keys") { typed(daemon) == Data("ls\r".utf8) }
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7")?.terminal == "term_b", "kept again, as the list names it")
        // The tab the Mac no longer lists: nothing attached, nothing kept.
        for _ in 0..<50 { await Task.yield() }
        #expect(gone.waitsForList && !gone.isAttached)
        #expect(!goneDaemon.recorded.contains { $0["cmd"] as? String == "attach-surface" })
        #expect(store.entry(account: "a", macID: "m1", tabID: "s8") == nil)
    }

    /// A listed tab with no terminal id (not a pty the Mac names): the guess ends, attached by number as before.
    @Test func aListedTabWithNoTerminalIDEndsTheGuess() async throws {
        let store = kept([("s7", "term_a", "a", "m1")])
        let place = try #require(store.place(tabID: "s7", account: "a", macID: "m1", tree: nil))
        let daemon = FakeTerminalDaemon()
        daemon.terminals = [:]
        let session = session(at: place, daemon, ChannelLog(), store: store, tab: "s7")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the stale tab to wait for the list", within: .seconds(15)) { session.waitsForList }
        store.listed(try tree(surface: 7, terminal: nil), account: "a", macID: "m1", sessions: [("s7", session)])
        try await waitUntil("the listed tab to attach") { session.isAttached }
        #expect(session.terminalID == nil)
        #expect(store.entry(account: "a", macID: "m1", tabID: "s7") == nil)
    }
}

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
