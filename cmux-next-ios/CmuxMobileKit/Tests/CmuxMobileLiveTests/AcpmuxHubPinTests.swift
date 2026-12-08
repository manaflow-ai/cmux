import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive
#if os(iOS)
@testable import CmuxMobileWorkspaces
#endif

/// MEM-CAP: what the capped hub keeps and reads (`AcpmuxHub+SessionCap.swift`). A Mac that serves
/// its pending set and rows by id is read only to its newest rows, then those; the chats screens
/// pin are kept and read by id when a list asks for one; a chat the cap lets go is no change of it,
/// so a list showing it keeps its row.
@MainActor
@Suite(.serialized) struct AcpmuxHubPinTests {
    typealias Mac = AcpmuxHubMemCapTests.Mac
    static let capped = [AcpmuxSessionCap.pendingCapability, AcpmuxSessionCap.idsCapability]

    static func session(_ id: String, updated: Double, pending: Bool = false) throws -> AcpmuxSession {
        var row = try #require(AcpmuxSession(.object(["sessionId": .string(id), "harness": .string("claude")])))
        row.updatedAt = Date(timeIntervalSince1970: updated)
        row.pendingPermissions = pending ? 1 : 0
        return row
    }

    /// The asks open before the watch are read in list order, newest chat first, so the Feed
    /// (each ask above the ones before it) is the same on every launch. The hub holds its rows in
    /// a dictionary, whose order changes from launch to launch: the Feed of a capture of 3,000
    /// chats showed its seven asks in a different order on each run.
    @Test func seedOrderIsNewestFirstWithTiesByID() throws {
        let rows = try [
            Self.session("s2", updated: 100), Self.session("s9", updated: 300),
            Self.session("s1", updated: 100), Self.session("s5", updated: 200),
        ]
        #expect(AcpmuxHub.seedOrder(rows).map(\.id) == ["s9", "s5", "s1", "s2"])
        #expect(AcpmuxHub.seedOrder(rows.reversed()).map(\.id) == ["s9", "s5", "s1", "s2"])
    }

    @Test func theAsksOpenBeforeTheWatchAreReadNewestChatFirst() async throws {
        let mac = Mac(count: 3_000, pendingEvery: 500, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let read = mac.calls("_acpmux/events").compactMap { $0["sessionId"] as? String }
        // Row i is older than row i - 1: the newest chat that waits is s499.
        let order = read.compactMap { Int($0.dropFirst()) }
        #expect(!order.isEmpty)
        #expect(order == order.sorted(), "the asks were read out of list order: \(read)")
    }

    @Test func theCapIsTheOneTheMemoryTestsHold() {
        #expect(AcpmuxSessionCap.limit == AcpmuxHubMemCapTests.cap)
        #expect(AcpmuxSessionCap.trimmedTo < AcpmuxSessionCap.limit)
        #expect(AcpmuxSessionCap.newestRows + AcpmuxSessionPins.limit < AcpmuxSessionCap.limit)
    }

    // MARK: The policy

    /// Past the cap the oldest rows go down to ``AcpmuxSessionCap/trimmedTo``; a kept chat (open,
    /// pinned) never; one that waits on an ask only after every other; a chat a notice told of
    /// lately counts as that new.
    @Test func evictionsLetTheOldestGoAndKeepWhatScreensNeed() throws {
        var rows: [String: AcpmuxSession] = [:]
        for i in 0..<(AcpmuxSessionCap.limit + 10) {
            rows["c\(i)"] = try Self.session("c\(i)", updated: 1_000_000 - Double(i), pending: i == AcpmuxSessionCap.limit + 9)
        }
        let oldest = "c\(AcpmuxSessionCap.limit + 8)"
        let told = "c\(AcpmuxSessionCap.limit + 7)"
        let drop = AcpmuxSessionCap.evictions(rows, keeping: [oldest], heard: [told: Date(timeIntervalSince1970: 2_000_000)])
        #expect(drop.count == rows.count - AcpmuxSessionCap.trimmedTo)
        #expect(!drop.contains(oldest), "a pinned chat went")
        #expect(!drop.contains("c\(AcpmuxSessionCap.limit + 9)"), "a chat that waits on an ask went before older ones")
        #expect(!drop.contains(told), "a chat told of just now went")
        #expect(!drop.contains("c0") && drop.contains("c\(AcpmuxSessionCap.limit + 6)"))
        #expect(AcpmuxSessionCap.evictions(Dictionary(rows.prefix(AcpmuxSessionCap.limit).map { ($0.key, $0.value) }) { a, _ in a },
                                           keeping: [], heard: [:]).isEmpty, "rows under the cap went")
    }

    /// Each holder's pins replace its last; together at most 256, a small holder's first.
    @Test func pinsAreBoundedAndReplacedByHolder() {
        var pins = AcpmuxSessionPins()
        let rows = pins.set((0..<300).map { "w\($0)" }, for: "rows")
        #expect(rows)
        #expect(pins.ids.count == AcpmuxSessionPins.limit)
        let opened = pins.set(["open"], for: "opened")
        #expect(opened)
        #expect(pins.ids.contains("open"), "the opened chat lost to a list's rows")
        #expect(pins.ids.count == AcpmuxSessionPins.limit)
        let again = pins.set(["open"], for: "opened")
        #expect(!again, "the same pins changed something")
        let cleared = pins.set([], for: "rows")
        #expect(cleared)
        #expect(pins.ids == ["open"])
    }

    // MARK: Through the wire

    /// A Mac that serves its pending set and rows by id: the hub reads its newest 600, then every
    /// chat that waits on an ask and the pinned chats it did not list by `{ids}` (64 a read), and
    /// no more pages: 10,000 chats cost five requests, not twenty-one.
    @Test func aCappedMacIsReadToItsNewestThenPendingAndPinnedByID() async throws {
        let mac = Mac(count: 10_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        let pinned = (0..<70).map { "s\(9_000 + $0)" }
        hub.pin(pinned, for: .workspaceRows)
        await AcpmuxHubMemCapTests.load(hub, mac)
        let pages = mac.calls("_acpmux/sessions").filter { $0["cursor"] != nil }
        #expect(pages.count == 1, "\(pages.count) later pages read")
        #expect(mac.calls("_acpmux/sessions").contains { $0["pendingOnly"] as? Bool == true })
        let byID = mac.calls("_acpmux/sessions").compactMap { $0["ids"] as? [String] }
        #expect(byID.map(\.count) == [64, 6], "the pinned chats were read \(byID.map(\.count)) a read")
        #expect(Set(byID.flatMap { $0 }) == Set(pinned))
        #expect(hub.sessions.count <= AcpmuxSessionCap.limit)
        for id in pinned { #expect(hub.sessions[id] != nil, "pinned \(id) not held") }
        for id in AcpmuxHubMemCapTests.pendingIDs(10_000) { #expect(hub.sessions[id] != nil, "\(id) waits on an ask") }
        #expect(hub.sessions["s599"] != nil && hub.sessions["s600"] == nil)
        #expect(!hub.listWhole)
    }

    /// A list asks for a chat the hub does not hold (a tap, a link): the hub reads it by `{ids}`, and
    /// a chat the Mac has not got is missing, not loading forever.
    @Test func aListAskingForAChatGetsItByID() async throws {
        let mac = Mac(count: 10_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        #expect(hub.sessions["s7777"] == nil)
        hub.pin(["s7777", "gone"], for: .openedChat)
        #expect(hub.isResolving("s7777"))
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s7777"] != nil && hub.isMissing("gone") }
        #expect(hub.sessions["s7777"]?.title == "Chat 7777")
        #expect(hub.isMissing("gone") && !hub.isResolving("s7777"))
        #expect(mac.calls("_acpmux/sessions").last?["ids"] as? [String] == ["gone", "s7777"])
    }

    /// A read by id that fails leaves the chat neither held, missing nor loading; the screen asking
    /// again (a second tap pins the same id) reads it again. It used to wait for the pins to change.
    @Test func aFailedReadByIDIsReadAgainWhenAsked() async throws {
        let mac = Mac(count: 10_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        mac.failIDReads = 1
        hub.pin(["s7777"], for: .openedChat)
        await AcpmuxHubMemCapTests.waitUntil { !hub.isResolving("s7777") }
        #expect(hub.sessions["s7777"] == nil && !hub.isMissing("s7777"))
        hub.pin(["s7777"], for: .openedChat)
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s7777"] != nil }
        #expect(hub.sessions["s7777"]?.title == "Chat 7777")
        #expect(mac.calls("_acpmux/sessions").filter { $0["ids"] != nil }.count == 2)
    }

    /// An acpmux without `{ids}` would answer its whole list to it: the hub never sends it there,
    /// and reads a pinned chat by `_acpmux/info` instead.
    @Test func anOlderMacIsNeverSentIDs() async throws {
        let mac = Mac(count: 3_000)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        hub.pin(["s2500"], for: .openedChat)
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s2500"] != nil }
        #expect(hub.sessions["s2500"] != nil)
        #expect(!mac.calls("_acpmux/sessions").contains { $0["ids"] != nil || $0["pendingOnly"] != nil })
        #expect(mac.calls("_acpmux/info").contains { $0["sessionId"] as? String == "s2500" })
        #expect(hub.sessions.count <= AcpmuxSessionCap.limit)
    }

    /// The cap letting chats go moves no revision and names no chat; a chat that comes back with a
    /// notice is a change of it.
    @Test func lettingChatsGoIsNoChangeOfThem() async throws {
        let mac = Mac(count: 2_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let start = hub.listRevision
        for n in 0..<600 {
            let row = Mac.row(20_000 + n, pending: false, updated: Mac.epoch + Double(n + 1) * 1000)
            mac.notify("_acpmux/session_changed", #"{"session":\#(row),"kind":"updated","recordKind":"turn_result","seq":1}"#)
        }
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s20599"] != nil }
        #expect(hub.sessions["s599"] == nil, "the oldest held chat was kept past the cap")
        #expect(hub.sessions.count <= AcpmuxSessionCap.limit)
        #expect(hub.listRevision == start + 600, "the cap moved the revision")
        let told = try #require(hub.changedSessions(since: start))
        #expect(told == Set((0..<600).map { "s\(20_000 + $0)" }), "a chat the cap let go was named changed")
        // The Mac tells of a chat the cap let go: it is back, as a change of it.
        mac.notify("_acpmux/session_changed", #"{"session":\#(Mac.row(599, pending: false, updated: Mac.epoch + 900_000)),"kind":"updated"}"#)
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s599"] != nil }
        #expect(hub.changedSessions(since: start + 600) == ["s599"])
    }

    /// The Feed's pull to refresh on a Mac that serves its pending set reads the newest rows and
    /// the pending set, never the whole list, and reads the open asks of a waiting chat far past
    /// the newest rows.
    @Test func feedRefreshReadsThePendingSetNotTheWholeList() async throws {
        let mac = Mac(count: 5_000, pendingEvery: 2_500, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let store = FeedStore(items: [])
        let feed = LiveFeed(store: store, hub: hub, place: { _ in nil })
        feed.cardsOverride = true // the newest turn's card is part of this test; FeedGate hides cards by default (#73886)
        store.actions = feed
        let watches = mac.calls("_acpmux/watch").count
        await store.refresh()
        #expect(store.refreshError == nil)
        #expect(mac.calls("_acpmux/watch").count == watches, "the refresh read the whole list")
        #expect(mac.calls("_acpmux/sessions").last { $0["pendingOnly"] as? Bool == true } != nil)
        #expect(mac.calls("_acpmux/sessions").contains { ($0["limit"] as? Int) == AcpmuxSessionCap.newestRows && $0["cursor"] == nil })
        // s4999 waits on an ask, far past the newest rows: the refresh read its open asks.
        #expect(mac.calls("_acpmux/events").contains { $0["sessionId"] as? String == "s4999" },
                "the asks of a waiting chat past the newest rows were not read")
        #expect(store.item(id: "turn-s0-t0") != nil, "the newest chat's turn has no card")
        #expect(hub.sessions.count <= AcpmuxSessionCap.limit)
    }

    /// The Feed's refresh reads the pending set, then the newest rows: an ask answered between the
    /// two reads is answered (the later read wins), so its asks are not read as open again.
    @Test func feedRefreshTakesTheNewestRowOverAnEarlierPendingOne() async throws {
        let mac = Mac(count: 2_000, pendingEvery: 500, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let store = FeedStore(items: [])
        let feed = LiveFeed(store: store, hub: hub, place: { _ in nil })
        store.actions = feed
        // s499 waits on an ask and is one of the newest rows; it is answered between the reads.
        mac.answerAfterPendingRead = [499]
        let before = mac.calls("_acpmux/events").count
        await store.refresh()
        #expect(store.refreshError == nil)
        let read = mac.calls("_acpmux/events").dropFirst(before).compactMap { $0["sessionId"] as? String }
        #expect(!read.contains("s499"), "the refresh read the asks of a chat whose ask was answered before its newest row")
        // s999 still waits (not one of the newest rows): its asks are read.
        #expect(read.contains("s999"))
    }

    /// A read by id answers with the row the hub holds when a notice told of the chat since the
    /// watch began: the notice's row is newer than a read that left before it, and a Feed told of
    /// the read must not find the ask the notice brought answered.
    @Test func aReadByIDReturnsTheRowANoticeToldSince() async throws {
        let mac = Mac(count: 10, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        mac.notify("_acpmux/session_changed", #"{"session":\#(Mac.row(5, pending: true)),"kind":"updated"}"#)
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s5"]?.pendingPermissions == 1 }
        let stale = try Self.session("s5", updated: 1, pending: false)
        let read = hub.layRead([stale], missing: [])
        #expect(read.first?.pendingPermissions == 1, "the read said the ask a newer notice brought was answered")
        #expect(hub.sessions["s5"]?.pendingPermissions == 1)
    }

    /// A purge notice for a chat the hub does not hold lets no other row go: the held rows did not
    /// grow. It used to add the row, trim the held rows to make room, then remove it.
    @Test func aPurgeOfAChatTheHubDoesNotHoldLetsNoneGo() async throws {
        let mac = Mac(count: 2_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let fill = AcpmuxSessionCap.limit - hub.sessions.count
        #expect(fill > 0)
        for n in 0..<fill {
            let row = Mac.row(20_000 + n, pending: false, updated: Mac.epoch + Double(n + 1) * 1000)
            mac.notify("_acpmux/session_changed", #"{"session":\#(row),"kind":"updated"}"#)
        }
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions.count == AcpmuxSessionCap.limit }
        #expect(hub.sessions.count == AcpmuxSessionCap.limit)
        let evicted = hub.evictedCount
        mac.notify("_acpmux/session_changed", #"{"session":\#(Mac.row(30_000, pending: false)),"kind":"purged"}"#)
        await AcpmuxHubMemCapTests.waitUntil { hub.purgedSinceWatch.contains("s30000") }
        #expect(hub.purgedSinceWatch.contains("s30000"))
        #expect(hub.evictedCount == evicted, "a purge of a chat the hub did not hold let other rows go")
        #expect(hub.sessions.count == AcpmuxSessionCap.limit)
    }

    /// A chat a connection found missing is not missing on the next one: it may have come back while
    /// the phone was away, and the new connection's list says again.
    @Test func aReconnectForgetsWhatTheLastConnectionFoundMissing() async throws {
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, Mac(count: 10))
        hub.pin(["s50"], for: .openedChat)
        #expect(hub.isMissing("s50"))
        await AcpmuxHubMemCapTests.load(hub, Mac(count: 60))
        #expect(hub.sessions["s50"] != nil)
        #expect(!hub.isMissing("s50"), "a chat the new connection lists still reads as missing")
    }

    #if os(iOS)
    /// Agent Chats over the hub, as `LiveAgentChats.swift` reads it.
    final class HubChats: AgentChatsBackend {
        let hub: AcpmuxHub
        var page: AgentChatPage
        init(_ hub: AcpmuxHub, page: AgentChatPage) {
            self.hub = hub
            self.page = page
        }

        func canListAgentChats(on macID: String) -> Bool { true }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage { page }
        func agentChatsRevision(on macID: String) -> Int { hub.listRevision }
        func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
            AgentChatChanges(revision: hub.listRevision, ids: hub.changedSessions(since: revision))
        }
        func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? { hub.sessions[id].map(LiveWorkspaceCreationBackend.live) }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw WorkspaceCreationError("no") }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing { chat }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
    }

    /// An open Agent Chats list keeps the rows of chats the cap let go (the parent session's
    /// CHATS-LIVE rule: a chat that leaves the hub is not a chat that went), on a pass over the
    /// chats told and on a full pass; a chat purged on the Mac still leaves.
    @Test func anOpenAgentChatsListKeepsTheRowsOfChatsTheCapLetGo() async throws {
        let mac = Mac(count: 2_000, capabilities: Self.capped)
        let hub = AcpmuxHub()
        await AcpmuxHubMemCapTests.load(hub, mac)
        let shown = (500..<600).map { "s\($0)" }
        let listed = shown.compactMap { hub.sessions[$0].map { AgentChatListing(id: $0.id, title: $0.title, harness: $0.harness, cwd: $0.cwd,
                                                                                 status: $0.status, updatedAt: $0.updatedAt, archived: false) } }
        #expect(listed.count == 100)
        let backend = HubChats(hub, page: AgentChatPage(chats: listed, nextCursor: "more"))
        let model = AgentChatsModel(macID: "m", backend: backend, memory: nil)
        await model.load()
        #expect(model.chats.map(\.id) == shown)
        for n in 0..<600 {
            let row = Mac.row(20_000 + n, pending: false, updated: Mac.epoch + Double(n + 1) * 1000)
            mac.notify("_acpmux/session_changed", #"{"session":\#(row),"kind":"updated","recordKind":"turn_result","seq":1}"#)
        }
        await AcpmuxHubMemCapTests.waitUntil { hub.sessions["s20599"] != nil }
        #expect(shown.allSatisfy { hub.sessions[$0] == nil }, "the cap kept the shown chats; the test proves nothing")
        model.liveChanged()
        await model.headRead?.value
        #expect(model.chats.map(\.id).filter { $0.hasPrefix("s5") } == shown, "rows of chats the cap let go left the list")
        // A full pass (a page landed: no chat named) keeps them too.
        hub.sessions = hub.sessions
        model.liveChanged()
        #expect(model.chats.map(\.id).filter { $0.hasPrefix("s5") } == shown)
        // A chat purged on the Mac still leaves.
        mac.notify("_acpmux/session_changed", #"{"session":\#(Mac.row(550, pending: false)),"kind":"purged"}"#)
        await AcpmuxHubMemCapTests.waitUntil { hub.changedSessions(since: hub.listRevision - 1) == ["s550"] }
        model.liveChanged()
        #expect(!model.chats.contains { $0.id == "s550" }, "a purged chat stayed")
        #expect(model.chats.count(where: { $0.id.hasPrefix("s5") }) == 99)
    }

    /// The chats the workspace rows are bound to stay in the hub, read by id when they are older
    /// than its newest rows, so an unnamed chat tab and its row read as the chat's title.
    @Test func chatsBoundToWorkspaceRowsKeepTheirTitles() async throws {
        let link = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        let session = MacSession(macID: "m", name: "Mac", link: link, deviceID: "d", deviceName: "iPhone",
                                 feedStore: FeedStore(items: []))
        var frames: [@MainActor () -> Void] = []
        session.nextFrame = { frames.append($0) }
        let reply = Data(#"""
        {"ok":true,"data":{"workspace_revision":3,"workspaces":[
          {"id":7,"key":"ws-7","name":"workspace-7","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[
            {"surface":11,"kind":"conversation","title":"","conversation":{"agent_session":{"session":"s7000","harness":"claude"}}},
            {"surface":12,"kind":"conversation","title":"","conversation":{"agent_session":{"session":"s3","harness":"claude"}}}
          ]}]}]}
        ]}}
        """#.utf8)
        let tree = try DaemonTree(reply: reply, macID: "m")
        #expect(MacSession.boundChats(tree) == ["s7000", "s3"])
        session.tree = tree
        #expect(session.acpmux.pinnedIDs == ["s7000", "s3"])
        let mac = Mac(count: 10_000, capabilities: Self.capped)
        await AcpmuxHubMemCapTests.load(session.acpmux, mac)
        #expect(session.acpmux.sessions["s7000"]?.title == "Chat 7000")
        session.schedulePendingSync()
        for frame in frames { frame() }
        #expect(session.workspaces.chatAsks.titles["s7000"] == "Chat 7000", "the bound chat's title is not on its row")
        #expect(session.workspaces.chatAsks.titles["s3"] == "Chat 3")
    }
    #endif
}
