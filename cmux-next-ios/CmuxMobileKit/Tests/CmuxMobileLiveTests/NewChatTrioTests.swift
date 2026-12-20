import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Every New Agent Chat button shows the person's most used agents as a trio: acpmux's
/// `newChatTrio` (`_acpmux/harnesses`), kept with the Mac's catalog so a launch shows it at once,
/// the placeholder only before any catalog was read, and no trio when the Mac sends none.
@Suite @MainActor struct NewChatTrioTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func catalog(_ trio: String) throws -> AgentCatalog {
        try AgentCatalog(harnesses: json("""
        {"defaultHarness": "claude",
         "harnesses": {"claude": {"argv": ["claude"], "family": "claude"},
                       "codex": {"argv": ["codex", "app-server"], "family": "codex"},
                       "gemini": {"argv": ["gemini"], "family": "gemini"}}
         \(trio)}
        """))
    }

    @Test func readsTheDaemonsTrio() throws {
        #expect(try catalog(#", "newChatTrio": ["codex", "claude", "codex", "", "gemini", "amp"]"#).newChatTrio
            == ["codex", "claude", "gemini"])
        // Empty: the Mac says show none.
        let none = try catalog(#", "newChatTrio": []"#)
        #expect(none.newChatTrio == [])
        #expect(none.newChatAgents.isEmpty)
        // An older Mac sends none: its last pick, its default, then the agents it can start.
        let older = try catalog("")
        #expect(older.newChatTrio == nil)
        // The default first, then the others in the catalog's own order (by name).
        #expect(older.newChatAgents == ["claude"] + older.harnesses.map(\.id).filter { $0 != "claude" })
        #expect(Set(older.newChatAgents) == ["claude", "codex", "gemini"])
        var picked = older
        picked.lastPicks = AgentLastPicks(lastAgent: "gemini")
        #expect(picked.newChatAgents == ["gemini", "claude", "codex"])
    }

    @Test func theTrioSurvivesTheDiskCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trio-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = try catalog(#", "newChatTrio": ["codex", "gemini"]"#)
        let data = try JSONEncoder().encode(AgentCatalogCache.Entry(catalog: kept, savedAt: Date()))
        #expect(try JSONDecoder().decode(AgentCatalogCache.Entry.self, from: data).catalog.newChatTrio == ["codex", "gemini"])
        // A file an older build wrote has no trio: it reads as nil, not as "show none".
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var oldCatalog = try #require(old["catalog"] as? [String: Any])
        oldCatalog.removeValue(forKey: "newChatTrio")
        old["catalog"] = oldCatalog
        let oldData = try JSONSerialization.data(withJSONObject: old)
        #expect(try JSONDecoder().decode(AgentCatalogCache.Entry.self, from: oldData).catalog.newChatTrio == nil)
    }

    @Test func storePlaceholderSeedAndAnswer() throws {
        let trios = NewChatTrios()
        // Nothing read yet: the placeholder.
        #expect(trios.agents(mac: "m1") == AgentTrio.placeholder)
        #expect(trios.agents(mac: nil) == AgentTrio.placeholder)
        // The kept catalog shows at once.
        trios.seed(try catalog(#", "newChatTrio": ["gemini"]"#), mac: "m1")
        #expect(trios.agents(mac: "m1") == ["gemini"])
        // The Mac's answer replaces it; a later seed does not undo the answer.
        trios.note(try catalog(#", "newChatTrio": ["codex", "claude"]"#), mac: "m1")
        trios.seed(try catalog(#", "newChatTrio": ["gemini"]"#), mac: "m1")
        #expect(trios.agents(mac: "m1") == ["codex", "claude"])
        // A Mac that says none: no trio for it; one not read yet shows the last answer.
        trios.note(try catalog(#", "newChatTrio": []"#), mac: "m2")
        #expect(trios.agents(mac: "m2").isEmpty)
        #expect(trios.agents(mac: "m3").isEmpty)
        trios.removeAll()
        #expect(trios.agents(mac: "m1") == AgentTrio.placeholder)
    }

    #if os(iOS) // LiveCoordinator is iOS only.
    /// acpmux's `_acpmux/harnesses_changed {newChatTrio}`: the trio updates live and is kept with the
    /// Mac's catalog for the next launch; a note without `harnesses` never empties the catalog.
    @Test func harnessesChangedNoteUpdatesTheTrioLive() throws {
        let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
        ServiceStub.install(host: host) { _ in nil }
        let clock = LinkTestClock()
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-trio-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = LiveCoordinator(
            store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory()),
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: "user-trio", deviceName: "iPhone", transport: .wireGuard, dialer: MockDialer(fail: false),
            feedStore: FeedStore(items: []), snapshots: LiveSnapshotStore(directory: directory), clock: clock,
            watchesConnectivity: false
        )
        defer {
            live.stop()
            clock.stop()
        }
        let trios = NewChatTrios()
        let cache = AgentCatalogCache(directory: nil)
        live.newChatTrios = trios
        live.catalogCache = cache
        let kept = try catalog(#", "newChatTrio": ["claude"]"#)
        cache.save(kept, account: "user-trio", mac: "m1")
        live.harnessesChanged(try json(#"{"newChatTrio": ["codex", "gemini"]}"#), macID: "m1", account: "user-trio")
        #expect(trios.agents(mac: "m1") == ["codex", "gemini"])
        let saved = try #require(cache.entry(account: "user-trio", mac: "m1")?.catalog)
        #expect(saved.newChatTrio == ["codex", "gemini"])
        // The note never stands for the catalog: the kept agents stay.
        #expect(saved.harnesses.map(\.id) == kept.harnesses.map(\.id))
        // A note without a trio (another harness change) leaves the trio alone until the Mac is read.
        live.harnessesChanged(try json(#"{"harness": "claude"}"#), macID: "m1", account: "user-trio")
        #expect(trios.agents(mac: "m1") == ["codex", "gemini"])
    }
    #endif
}
