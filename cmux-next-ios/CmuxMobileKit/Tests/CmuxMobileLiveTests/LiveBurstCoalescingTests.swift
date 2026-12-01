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
        await sync.bind(daemon, macID: "mac", owner: nil)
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
        await sync.bind(nil, macID: "mac", owner: nil)
    }

    /// An agent's change and a title after it, in one frame: the frame's one publication still says
    /// an agent changed, so the coordinator hands the rows to the Feed's agent check (an ask the
    /// person answered in the Mac's terminal resolves, `TerminalFeed.treeChanged`). A frame that
    /// kept only its last event's flag let a spinner title erase the agent's change.
    @Test(.timeLimit(.minutes(1))) func aFramesAgentChangeSurvivesATitleAfterIt() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: nil)
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var rows: [(ids: Set<String>, agentChanged: Bool)] = []
        var trees = 0
        sync.onRows = { _, ids, agentChanged in rows.append((ids, agentChanged)) }
        sync.onTree = { _ in trees += 1 }
        // The rig's agents all work: surface 2's asks for approval.
        sync.handle(.agentChanged(surface: 2, state: "blocked", agent: "codex"))
        sync.handle(.titleChanged(surface: 3, title: "after the agent"))
        await sync.waitForUpdates()
        #expect(frames.count == 1, "one frame for both changes")
        #expect(rows.isEmpty)
        for frame in frames { frame() }
        #expect(trees == 0)
        #expect(rows.count == 1)
        #expect(rows.first?.ids == ["rig-ws-2", "rig-ws-3"])
        #expect(rows.first?.agentChanged == true, "the title after it cleared the frame's agent change")
        #expect(sync.tree?.workspaces.first { $0.id == "rig-ws-2" }?.tabs.first?.agentStatus == .waiting)
        #expect(Self.title(sync.tree, 3) == "after the agent")
        await sync.daemon?.close()
        await sync.bind(nil, macID: "mac", owner: nil)
    }

    /// A caller that lists right after a change (create, duplicate) reads the change, even when
    /// it still waits for the frame and the Mac answers the list with `unchanged`.
    @Test(.timeLimit(.minutes(1))) func aListReadsWhatWaitsForTheFrame() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: nil)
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
        await sync.bind(nil, macID: "mac", owner: nil)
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
        await sync.bind(daemon, macID: "mac", owner: nil)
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
                                              coveredThrough: start.coveredThrough, line: start.line)
        #expect(applied)
        #expect(published == ["caught up"])
        for frame in frames { frame() }
        #expect(published == ["caught up"], "the frame published the tree from before the catch-up: \(published)")
        #expect(Self.title(sync.tree, 2) == "caught up")
        await sync.bind(nil, macID: "mac", owner: nil)
    }

    /// The line goes (an unbind, a failed setup) with a frame's row changes still waiting: they
    /// reach the store then, so a row that changed in that frame shows its last state while the Mac
    /// is away. No whole tree goes out: the store would read it as a live list (#47342 review, finding 5).
    /// (A frame's agent flag and a frame that changed which rows exist, as the line goes:
    /// `WorkspaceSyncReplayTests.Store.aFramesAgentChangeAnswersTheAskWhenTheLineGoes`.)
    @Test(.timeLimit(.minutes(1))) func theLastFramesRowsArePublishedWhenTheLineGoes() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: nil)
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
        await sync.bind(nil, macID: "mac", owner: nil)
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

    /// What a frame's pending sync maps into the rows: the chats its watch events changed, each
    /// as it is now (its open asks, its title; a chat that went, gone), every other chat's entry
    /// as it was, and every chat after a whole list (nil). A sync that mapped no chats, or others
    /// than the events named, left a chat's Needs you wrong until the next list.
    @Test func aPendingSyncMapsTheChatsItsEventsChanged() throws {
        let link = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        let session = MacSession(macID: "m", name: "Mac", link: link, deviceID: "d", deviceName: "iPhone",
                                 feedStore: FeedStore(items: []))
        var frames: [@MainActor () -> Void] = []
        session.nextFrame = { frames.append($0) }
        func chat(_ id: String, asks: Int, title: String) throws -> AcpmuxSession {
            try #require(AcpmuxSession(.object(["sessionId": .string(id), "harness": .string("claude"), "title": .string(title),
                                                "pendingPermissions": .number(Double(asks))])))
        }
        func runFrames() {
            let due = frames
            frames = []
            for frame in due { frame() }
        }
        session.acpmux.sessions = ["a": try chat("a", asks: 1, title: "A"), "b": try chat("b", asks: 0, title: "B")]
        session.schedulePendingSync()
        runFrames()
        #expect(session.workspaces.chatAsks.pending == ["a": true, "b": false], "a whole list maps every chat")
        #expect(session.workspaces.chatAsks.titles == ["a": "A", "b": "B"])
        // One frame: a's ask answered, c new with two asks; b renamed with no event for it.
        session.acpmux.sessions["a"] = try chat("a", asks: 0, title: "A")
        session.acpmux.sessions["b"] = try chat("b", asks: 0, title: "B renamed")
        session.acpmux.sessions["c"] = try chat("c", asks: 2, title: "C")
        session.schedulePendingSync(chats: ["a"])
        session.schedulePendingSync(chats: ["c"])
        #expect(frames.count == 1)
        runFrames()
        #expect(session.workspaces.chatAsks.pending == ["a": false, "b": false, "c": true])
        #expect(session.workspaces.chatAsks.titles == ["a": "A", "b": "B", "c": "C"], "a chat no event named was mapped")
        // A chat that went leaves the rows.
        session.acpmux.sessions["a"] = nil
        session.schedulePendingSync(chats: ["a"])
        runFrames()
        #expect(session.workspaces.chatAsks.pending == ["b": false, "c": true])
        #expect(session.workspaces.chatAsks.titles == ["b": "B", "c": "C"])
    }
    #endif
}
