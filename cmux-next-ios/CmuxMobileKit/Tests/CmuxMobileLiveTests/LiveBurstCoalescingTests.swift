import CmuxMobileAgentChat
@testable import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A busy Mac (45 working agents, a spinner in every terminal title) sends hundreds of events a
/// second. Each one used to reach the store, the lists and the Feed on its own, on the main
/// thread, while the person scrolled (Aziz, 2026-11-18). These pin the coalescing: one
/// publication a display frame, one Feed change per ledger read or batch.
@MainActor
@Suite(.serialized) struct LiveBurstCoalescingTests {
    /// 1000 title changes on 30 workspaces before a frame: nothing reaches the store until the
    /// frame, then one publication with the 30 distinct rows at their newest titles (WS-9, WS-14).
    @Test(.timeLimit(.minutes(1))) func aBurstPublishesOnceAFrame() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 30))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac")
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var rows: [Set<String>] = []
        var trees = 0
        sync.onRows = { _, ids, _ in rows.append(ids) }
        sync.onTree = { _ in trees += 1 }
        let before = sync.publications
        for round in 0..<1000 {
            sync.handle(.titleChanged(surface: round % 30 + 1, title: "t\(round)"))
        }
        await sync.waitForUpdates()
        #expect(sync.publications == before, "nothing is published before the frame")
        #expect(rows.isEmpty)
        #expect(frames.count == 1, "one frame scheduled for the whole burst")
        for frame in frames { frame() }
        #expect(sync.publications == before + 1)
        #expect(rows.count == 1)
        #expect(trees == 0)
        #expect(rows.first?.count == 30)
        // The newest title of each row (surface 30's last change was round 989).
        let last = sync.tree?.workspaces.first { $0.id == "rig-ws-30" }
        #expect(last?.tabs.first?.title == "t989")
        await sync.daemon?.close()
        await sync.bind(nil, macID: "mac")
    }

    /// A caller that lists right after a change (create, duplicate) reads the change, even when
    /// it still waits for the frame and the Mac answers the list with `unchanged`.
    @Test(.timeLimit(.minutes(1))) func aListReadsWhatWaitsForTheFrame() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac")
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var published = 0
        sync.onRows = { _, _, _ in published += 1 }
        sync.onTree = { _ in published += 1 }
        sync.handle(.titleChanged(surface: 2, title: "fresh"))
        await sync.waitForUpdates()
        #expect(frames.count == 1)
        #expect(published == 0)
        let tree = try await sync.listNow()
        #expect(tree.workspaces.first { $0.id == "rig-ws-2" }?.tabs.first?.title == "fresh")
        #expect(published == 1, "published once, by the list")
        for frame in frames { frame() }
        #expect(published == 1, "the frame finds nothing left to publish")
        await sync.daemon?.close()
        await sync.bind(nil, macID: "mac")
    }

    /// A rig workspace's terminal title (the flood daemon's rows have one tab each).
    static func title(_ tree: DaemonTree?, _ surface: Int) -> String? {
        tree?.workspaces.first { $0.id == "rig-ws-\(surface)" }?.tabs.first?.title
    }

    /// A `catch-up` reply's whole tree for the flood daemon's first `count` workspaces.
    static func catchUpTree(_ count: Int, titles: [Int: String]) throws -> Data {
        let rows: [[String: Any]] = (1...count).map { surface in
            ["id": surface, "key": "rig-ws-\(surface)", "name": "Agent \(surface)",
             "screens": [["id": surface, "active": true, "active_pane": surface,
                          "panes": [["id": surface, "active_tab": 0,
                                     "tabs": [["surface": surface, "kind": "pty", "title": titles[surface] ?? "idle \(surface)",
                                               "cwd": "/Users/aziz/Development/cmux"]]]]]]]
        }
        return try JSONSerialization.data(withJSONObject: ["tree_revision": "catch-up", "workspace_revision": 99, "workspaces": rows])
    }

    /// A foreground catch-up's tree lands before the frame that holds the events applied before it:
    /// that frame never publishes its older tree over the catch-up (#47342 review, finding 3).
    @Test(.timeLimit(.minutes(1))) func aCatchUpIsNeverOverwrittenByTheFrameBeforeIt() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac")
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var published: [String?] = []
        sync.onRows = { tree, _, _ in published.append(Self.title(tree, 2)) }
        sync.onTree = { tree in published.append(Self.title(tree, 2)) }
        sync.handle(.titleChanged(surface: 2, title: "before the catch-up"))
        await sync.waitForUpdates()
        #expect(frames.count == 1, "the event waits for the frame")
        #expect(published.isEmpty)
        let start = try #require(await sync.catchUpStart())
        let applied = await sync.applyCatchUp(try Self.catchUpTree(5, titles: [2: "caught up"]), unchanged: false,
                                              coveredThrough: start.coveredThrough)
        #expect(applied)
        #expect(published == ["caught up"])
        for frame in frames { frame() }
        #expect(published == ["caught up"], "the frame published the tree from before the catch-up: \(published)")
        #expect(Self.title(sync.tree, 2) == "caught up")
        await sync.bind(nil, macID: "mac")
    }

    /// The line goes (an unbind, a failed setup) with a frame's row changes still waiting: they
    /// reach the store then, so a row that changed in that frame shows its last state while the Mac
    /// is away. No whole tree goes out: the store would read it as a live list (#47342 review, finding 5).
    @Test(.timeLimit(.minutes(1))) func theLastFramesRowsArePublishedWhenTheLineGoes() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac")
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var rows: [String?] = []
        var trees = 0
        sync.onRows = { tree, ids, _ in if ids.contains("rig-ws-3") { rows.append(Self.title(tree, 3)) } }
        sync.onTree = { _ in trees += 1 }
        sync.handle(.titleChanged(surface: 3, title: "last word"))
        await sync.waitForUpdates()
        #expect(frames.count == 1)
        #expect(rows.isEmpty)
        await sync.bind(nil, macID: "mac")
        #expect(rows == ["last word"], "the frame's rows never reached the store")
        #expect(trees == 0)
        #expect(Self.title(sync.tree, 3) == "last word")
        for frame in frames { frame() }
        #expect(rows == ["last word"], "published once")
    }

    // MARK: Feed (FEED-6)

    static func ledger(_ range: ClosedRange<Int>) -> [String: Any] {
        let rows: [[String: Any]] = range.map { index in
            ["id": "n\(index)", "title": "Codex finished", "body": "turn \(index)", "level": "info", "surface": 1,
             "created_at_ms": 1_700_000_000_000 + index * 1000, "source": "agent", "acknowledged": false]
        }
        return ["ok": true, "data": ["notifications": rows]]
    }

    /// A ledger read that brings 30 new events is one Feed change: one `items` change, one run of
    /// the derived lists and read marks, one `onItemsChange` (each upsert ran all of them).
    @Test func aLedgerReadIsOneFeedChange() {
        let store = FeedStore(items: [])
        let feed = TerminalFeed(store: store)
        feed.treeChanged(TerminalFeedTests.tree(codex: "working"), macID: "mac", connection: 1)
        feed.apply(ledger: Self.ledger(1...5))
        #expect(store.items.count == 5)
        var changes = 0
        store.onItemsChange = { _ in changes += 1 }
        let runs = store.derivedRuns
        feed.apply(ledger: Self.ledger(1...35))
        #expect(store.items.count == 35)
        #expect(changes == 1)
        #expect(store.derivedRuns == runs + 1)
    }

    /// `batch`: many writes, one derived run, one `onItemsChange`, lookups right inside it.
    @Test func aBatchRunsTheDerivedWorkOnce() {
        let store = FeedStore(items: [])
        var changes = 0
        store.onItemsChange = { _ in changes += 1 }
        let runs = store.derivedRuns
        store.batch {
            for index in 0..<100 {
                store.upsert(FeedStoreChurnTests.item("e\(index)", ago: Double(100 - index)), atTop: true)
                #expect(store.item(id: "e\(index)") != nil)
            }
            store.remove("e3")
            store.markRead(["e4", "e5"])
        }
        #expect(changes == 1)
        #expect(store.derivedRuns == runs + 1)
        #expect(store.items.count == 99)
        #expect(store.item(id: "e3") == nil)
        #expect(store.item(id: "e4")?.isRead == true)
        #expect(store.visibleItems.count == 99)
    }

    /// A batch that changes nothing changes nothing.
    @Test func anEmptyBatchIsNoChange() {
        let store = FeedStore(items: [FeedStoreChurnTests.item("a")])
        var changes = 0
        store.onItemsChange = { _ in changes += 1 }
        store.batch { store.upsert(FeedStoreChurnTests.item("a"), atTop: true) }
        #expect(changes == 0)
    }
    // MARK: One Feed pass a display frame (FEED-6)

    /// Separate Feed writes in one frame (a notification's ledger read, a tree change, a Needs You
    /// set, a mark read): none runs the derived lists until the frame, then one pass for all.
    @Test func separateFeedWritesInOneFrameShareOneDerivedPass() {
        let store = FeedStore(items: [])
        var frames: [@MainActor () -> Void] = []
        store.derivedScheduler = { frames.append($0) }
        var changes = 0
        store.onItemsChange = { _ in changes += 1 }
        let runs = store.derivedRuns
        store.upsert(FeedStoreChurnTests.item("a"), atTop: true)
        store.batch {
            for index in 0..<5 { store.upsert(FeedStoreChurnTests.item("b\(index)", ago: Double(index)), atTop: true) }
        }
        store.upsert(FeedStoreChurnTests.item("c", kind: .needsInput), atTop: true)
        store.markRead(["a"])
        #expect(store.item(id: "c") != nil, "lookups stay right before the frame")
        #expect(frames.count == 1, "one frame scheduled for the frame's writes")
        #expect(store.derivedRuns == runs, "a write ran the derived lists before the frame")
        #expect(changes == 0)
        for frame in frames { frame() }
        #expect(store.derivedRuns == runs + 1)
        #expect(changes == 1)
        #expect(store.visibleItems.count == 7)
        #expect(store.needsYouCount == 1)
        #expect(store.hasUnread)
    }

    // MARK: Watch events: one pending sync a frame

    #if os(iOS)  // MacSession is iOS only, as its file is: the kit's macOS swift test builds this file too.

    /// A burst of acpmux watch events (a busy Mac's agents streaming) maps every session's asks
    /// and titles into the workspace rows once, at the next frame (each one mapped them all).
    @Test func watchEventsInOneFrameMapPendingAsksOnce() {
        let link = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        let session = MacSession(macID: "m", name: "Mac", link: link, deviceID: "d", deviceName: "iPhone",
                                 feedStore: FeedStore(items: []))
        var frames: [@MainActor () -> Void] = []
        session.nextFrame = { frames.append($0) }
        for _ in 0..<50 { session.schedulePendingSync() }
        #expect(frames.count == 1, "one frame for 50 watch events")
        #expect(session.pendingSyncs == 0, "mapped before the frame")
        for frame in frames { frame() }
        #expect(session.pendingSyncs == 1)
        session.schedulePendingSync()
        #expect(frames.count == 2, "the next frame's events schedule again")
    }

    /// One chat's watch events map only the chats they named, at the frame: the union of a frame's
    /// chats, a chat that went clears its entry, and every other chat's entry stands until a whole
    /// list (nil) maps every chat again, even when per-chat events come after it in that frame.
    @Test func perChatWatchEventsMapOnlyTheirChats() throws {
        let link = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        let session = MacSession(macID: "m", name: "Mac", link: link, deviceID: "d", deviceName: "iPhone",
                                 feedStore: FeedStore(items: []))
        var frames: [@MainActor () -> Void] = []
        session.nextFrame = { frames.append($0) }
        func runFrames() { let next = frames; frames = []; for frame in next { frame() } }
        func chat(_ id: String, asks: Int, title: String) throws -> AcpmuxSession {
            let line = #"{"sessionId":"\#(id)","name":"","title":"\#(title)","harness":"cmux","cwd":"/tmp","status":"ready","pendingPermissions":\#(asks),"lastSeq":1}"#
            return try #require(AcpmuxSession(JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))))
        }
        var agents: AgentStates { session.workspaces.agents }

        session.acpmux.sessions = ["a": try chat("a", asks: 0, title: "A"), "b": try chat("b", asks: 1, title: "B"),
                                   "c": try chat("c", asks: 0, title: "C")]
        session.schedulePendingSync()
        runFrames()
        #expect(agents.pending == ["a": false, "b": true, "c": false])
        #expect(agents.chatTitles == ["a": "A", "b": "B", "c": "C"])

        // a asks, b changes with no event naming it, c goes: events for a and c in one frame.
        session.acpmux.sessions = ["a": try chat("a", asks: 2, title: "A2"), "b": try chat("b", asks: 0, title: "B2")]
        session.schedulePendingSync(chats: ["a"])
        session.schedulePendingSync(chats: ["c"])
        #expect(frames.count == 1, "one frame for the two chats' events")
        runFrames()
        #expect(agents.pending == ["a": true, "b": true], "a mapped, c cleared, b's entry stands")
        #expect(agents.chatTitles == ["a": "A2", "b": "B"])

        // A whole list in the frame maps every chat, the per-chat events around it too.
        session.schedulePendingSync(chats: ["a"])
        session.schedulePendingSync()
        session.schedulePendingSync(chats: ["a"])
        runFrames()
        #expect(agents.pending == ["a": true, "b": false])
        #expect(agents.chatTitles == ["a": "A2", "b": "B2"])

        // The next frame is per-chat again.
        session.acpmux.sessions["b"] = try chat("b", asks: 1, title: "B3")
        session.acpmux.sessions["a"] = try chat("a", asks: 0, title: "A3")
        session.schedulePendingSync(chats: ["b"])
        runFrames()
        #expect(agents.pending == ["a": true, "b": true])
        #expect(agents.chatTitles == ["a": "A2", "b": "B3"])
    }
    #endif
}
