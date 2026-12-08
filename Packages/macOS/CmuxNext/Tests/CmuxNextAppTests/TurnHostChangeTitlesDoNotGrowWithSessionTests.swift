// test-category: guard why=one-turn-state-host-write-made-every-workspaces-chat-titles-stale-at-once-tab-title-fan-out-2026-12-06
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextControl
import CmuxNextDaemon
import Foundation
import Testing

/// Every agent chat's title asks the turn-state store whether the chat's host is fed here (`AgentTurnStateStore`: this
/// Mac's acpmux or a mirrored one). That read was of the store's whole `localHost` and `mirroredHosts`, so one write
/// of either (a Chief home's acpmux starting, a kept face restored) made the titles of every workspace stale at once:
/// the next control snapshot publish named every workspace's chats again, whatever host they were on.
///
/// The store keeps one observed cell per host, and a title reads its own host's cell. This counts the workspaces whose
/// chats are named again (`ControlTabTitleCache.workspaceBuilds`) after one host becomes mirrored and after it stops
/// being mirrored, in a session of 200 workspaces and in one of 2,000 where one workspace's chat is on that host:
/// one each time, at both sizes. It counts builds, never time.
@MainActor @Suite(.serialized)
struct TurnHostChangeTitlesDoNotGrowWithSessionTests {
    /// `count` workspaces, each one pane holding an agent chat and a terminal; the chat of workspace `other` is on
    /// `otherHost`, every other chat on `host`. A chat's record is titled with its page's address, as real ones are:
    /// only such a chat asks for the name that reads the turn-state store (a tab with a title of its own never does).
    private static func tree(_ count: UInt64, host: String, other: UInt64, otherHost: String) -> DaemonTree {
        DaemonTree(workspaces: (1...count).map { id in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, title: "about:blank")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: id == other ? otherHost : host, session: "s-\(id)", harness: "claude"))
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [chat, TabSnapshot(surface: SurfaceID(rawValue: 1_000_000 + id), kind: .pty)])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        })
    }

    /// The workspaces named again after `otherHost` becomes mirrored, and after it stops being mirrored, in a session
    /// of `count` workspaces. One synchronous stretch: no other main-actor work (another suite's write of the shared
    /// store) runs inside it.
    private static func buildsOfOneHostChange(workspaces count: UInt64) throws -> (mirrored: Int, unmirrored: Int) {
        let unique = UUID().uuidString.prefix(8)
        let (host, otherHost) = ("install:turn-hosts-\(unique)", "chief:turn-hosts-\(unique)")
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: tree(count, host: host, other: 7, otherHost: otherHost))
        let cache = ControlWorkspaceInfoCache()
        // The app's title rule for a chat (`AgentChatTabTitle.untitled`, the shared turn-state store), fixed New Tab pages.
        let resolver = TabTitleResolver()
        func named(_ change: () -> Void) -> Int {
            change()
            let before = cache.tabTitles.workspaceBuilds
            _ = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
            return cache.tabTitles.workspaceBuilds - before
        }
        let turns = AgentTurnStateStore.shared
        try #require(!turns.mirroredHosts.contains(otherHost))
        defer { turns.mirroredHosts.remove(otherHost) }
        try #require(named {} == Int(count), "fixture: the first build did not name every workspace's chats")
        try #require(named {} == 0, "fixture: an unchanged build named chats again")
        let mirrored = named { turns.mirroredHosts.insert(otherHost) }
        let unmirrored = named { turns.mirroredHosts.remove(otherHost) }
        return (mirrored, unmirrored)
    }

    @Test(.timeLimit(.minutes(3)))
    func oneHostChangeNamesOnlyTheChatsOfThatHost() throws {
        let small = try Self.buildsOfOneHostChange(workspaces: 200)
        let large = try Self.buildsOfOneHostChange(workspaces: 2_000)
        // Every count, also when the test passes.
        print("workspaces named again after one host change, 200 workspaces: \(small)")
        print("workspaces named again after one host change, 2,000 workspaces: \(large)")
        #expect(small.mirrored == 1 && small.unmirrored == 1,
                "one host's change named \(small.mirrored) and \(small.unmirrored) of 200 workspaces' chats again (want 1 and 1: the one workspace with a chat on that host)")
        #expect(large.mirrored == 1 && large.unmirrored == 1,
                "one host's change named \(large.mirrored) and \(large.unmirrored) of 2,000 workspaces' chats again (want 1 and 1: the one workspace with a chat on that host)")
    }

    /// The whole values still read as written, and a write of the same value changes nothing a title reads.
    @Test func theHostsReadAsWrittenAndAnEqualWriteNamesNothing() throws {
        let unique = UUID().uuidString.prefix(8)
        let host = "chief:turn-hosts-equal-\(unique)"
        let turns = AgentTurnStateStore.shared
        defer { turns.mirroredHosts.remove(host) }
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: Self.tree(10, host: host, other: 0, otherHost: host))
        let cache = ControlWorkspaceInfoCache()
        let resolver = TabTitleResolver()
        func named() -> Int {
            let before = cache.tabTitles.workspaceBuilds
            _ = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
            return cache.tabTitles.workspaceBuilds - before
        }
        #expect(named() == 10)
        turns.mirroredHosts.insert(host)
        #expect(turns.mirroredHosts.contains(host))
        #expect(named() == 10, "every chat here is on the host that became mirrored")
        turns.mirroredHosts.insert(host)
        turns.mirroredHosts = turns.mirroredHosts
        #expect(named() == 0, "a write of the same hosts named chats again")
        turns.mirroredHosts.remove(host)
        #expect(!turns.mirroredHosts.contains(host))
        #expect(named() == 10)
    }
}
