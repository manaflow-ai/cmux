import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// The chat header's watch (``AgentChatHeaderWatch``) reads its chat's state from the daemon store
/// (``AgentChatSplitToggles/headerState(chat:store:pullRequest:)``: the chat's tab, its pane and its workspace's tabs).
/// One chat's change must wake that chat's header only, never every open chat's. The watch first got this guard for
/// the reads it made of a chat's Cloud place: whole-dictionary reads and store-wide counters woke every header on each
/// change of one chat, and each woken header started a read of its own whose landing woke every header again: up to
/// N² header reads per change in a 1,451-chat session. Those reads left with Cloud v1; the store reads the header
/// makes now are held to the same rule.
/// Counted, never timed: the header reads one change costs at 200 chats and at 2,000 must be the same small number.
@MainActor @Suite(.serialized)
struct ChatHeaderWakesDoNotGrowWithSessionTests {
    /// The session: one workspace per chat, each with a terminal and an agent chat in one pane.
    typealias Session = DrainCostDoesNotGrowWithSessionTests

    /// The workspace whose chat's surroundings change (``Session/tabOpens(in:)`` is about it); every other chat must stay asleep.
    static let target = 1

    /// Each header's state reads and pushes, counted.
    @MainActor final class Counts {
        var reads: [String: Int] = [:]
        var pushes = 0
        var total: Int { reads.values.reduce(0, +) }
    }

    @MainActor struct Rig {
        let store: DaemonStore
        let counts: Counts
        /// The chat tab of each workspace, in workspace order.
        let chats: [String]
        let watches: [AgentChatHeaderWatch]
        var target: String { chats[ChatHeaderWakesDoNotGrowWithSessionTests.target - 1] }
    }

    /// `chats` open chats, each with its header's watch armed as the app wires it (AgentTabs+Header.swift).
    private static func rig(chats: Int) throws -> Rig {
        let store = DaemonStore()
        store.apply(snapshot: Session.tree(chats))
        let ids: [String] = try (1...chats).map { workspace in
            let tabs = store.pane(PaneID(rawValue: UInt64(workspace)))?.tabs ?? []
            return try #require(tabs.first(where: { $0.kind == .conversation })?.id, "fixture: workspace \(workspace) lists no chat")
        }
        let counts = Counts()
        let watches = ids.map { chat in
            let toggles = AgentChatSplitToggles()
            return AgentChatHeaderWatch(state: {
                counts.reads[chat, default: 0] += 1
                return toggles.headerState(chat: chat, store: store)
            }, push: { _ in counts.pushes += 1 })
        }
        for watch in watches { watch.read() }
        try #require(counts.reads.count == chats, "fixture: \(counts.reads.count) of \(chats) headers read their state")
        counts.reads = [:]
        return Rig(store: store, counts: counts, chats: ids, watches: watches)
    }

    /// Lets the main actor run what is queued: a fixed number of yields.
    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    private static func report(_ name: String, chats: Int, wakes: Int, rig: Rig) {
        print("[chat-header-wakes] \(name) chats=\(chats) headerReads=\(rig.counts.total) trackingWakes=\(wakes) pushes=\(rig.counts.pushes) readers=\(rig.counts.reads.keys.sorted())")
    }

    /// A chat tab that opens in workspace ``target``'s pane: its header's "N chats" goes from 1 to 2.
    private static func chatOpens(in count: Int) -> [DaemonEventEnvelope] {
        let surface = SurfaceID(rawValue: UInt64(count * 4 + 200))
        var chat = TabSnapshot(surface: surface, kind: .conversation, title: "chat", browserRenderer: "frontend")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
        let workspace = UInt64(target)
        return [DaemonEventEnvelope(sequence: 1, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: workspace), screen: ScreenID(rawValue: workspace), pane: PaneID(rawValue: workspace),
            surface: surface, index: 2, entity: chat, clientTransactionID: nil)))]
    }

    /// A terminal tab that opens beside one chat (a daemon batch about that chat's workspace alone) wakes that chat's
    /// header only: one wake and one read of that one header, at any session size.
    @Test(arguments: [200, 2_000])
    func aTabThatOpensBesideOneChatWakesOneHeader(chats: Int) async throws {
        let rig = try Self.rig(chats: chats)
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { _ = rig.store.apply(batch: Session.tabOpens(in: chats)) }
        await Self.drainMain()
        Self.report("tab-opens", chats: chats, wakes: wakes.count, rig: rig)
        #expect(rig.counts.reads.keys.sorted() == [rig.target])
        #expect(rig.counts.total == 1)
        #expect(wakes.count == 1)
    }

    /// A second chat that opens in one chat's workspace changes what that chat's header shows (its "N chats"): that
    /// header reads once and pushes once, and no other header reads.
    @Test(arguments: [200, 2_000])
    func aChatThatOpensBesideOneChatWakesOneHeader(chats: Int) async throws {
        let rig = try Self.rig(chats: chats)
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { _ = rig.store.apply(batch: Self.chatOpens(in: chats)) }
        await Self.drainMain()
        Self.report("chat-opens", chats: chats, wakes: wakes.count, rig: rig)
        #expect(rig.counts.reads.keys.sorted() == [rig.target])
        #expect(rig.counts.total == 1)
        #expect(wakes.count == 1)
        #expect(rig.counts.pushes == 1)
    }

    /// A page read while the header's registration is armed arms no other: reads never add watchers.
    @Test func pageReadsArmNoWatchers() async throws {
        let rig = try Self.rig(chats: 20)
        let watch = rig.watches[Self.target - 1]
        let before = watch.armings
        for _ in 0..<50 { watch.read() }
        #expect(watch.armings == before)
        _ = rig.store.apply(batch: Self.chatOpens(in: 20))
        await Self.drainMain()
        #expect(watch.armings == before + 1, "a change re-arms once")
    }
}
