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
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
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
        await sync.unbind()
    }

    /// While a tab zoom runs (`WorkspaceSync.holdsPublication`), what the frames gather waits and
    /// goes out as one publication in the first frame after it; a motion that does not end holds
    /// it a bounded number of frames.
    @Test(.timeLimit(.minutes(1))) func aZoomHoldsPublicationsUntilItsFrameAfter() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 30))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var moving = true
        sync.motionHold = { moving }
        var rows: [Set<String>] = []
        sync.onRows = { _, ids, _ in rows.append(ids) }
        let before = sync.publications
        func runFrame() {
            let now = frames
            frames = []
            for frame in now { frame() }
        }
        sync.handle(.titleChanged(surface: 1, title: "during"))
        await sync.waitForUpdates()
        for _ in 0..<5 { runFrame() }
        #expect(sync.publications == before, "nothing is published while the zoom runs")
        #expect(frames.count == 1, "the publication waits for the next frame")
        moving = false
        runFrame()
        #expect(sync.publications == before + 1)
        #expect(rows.count == 1)

        // A motion that never ends holds a publication `motionHoldFrames` frames, no more.
        moving = true
        sync.handle(.titleChanged(surface: 2, title: "stuck"))
        await sync.waitForUpdates()
        for _ in 0...WorkspaceSync.motionHoldFrames { runFrame() }
        #expect(sync.publications == before + 2)
        #expect(frames.isEmpty)
        await sync.daemon?.close()
        await sync.unbind()
    }

    /// Titles that wait for the drain while newer ones arrive for the same terminals are dropped:
    /// the queue holds one title a terminal, however far behind the drain is. It held every one
    /// (a 10,000-row list being read while 500 agents' spinners turned: the list then ran minutes
    /// behind the Mac, and the queue grew without end).
    @Test(.timeLimit(.minutes(1))) func aWaitingTitleIsDroppedForANewerOneOfItsTerminal() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 30))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var rows: Set<String> = []
        sync.onRows = { _, ids, _ in rows.formUnion(ids) }
        let dropped = sync.supersededTitles
        // 100 rounds over 30 terminals before the drain runs once.
        for round in 0..<3000 {
            sync.handle(.titleChanged(surface: round % 30 + 1, title: "t\(round)"))
        }
        #expect(sync.backlog <= 30, "\(sync.backlog) events wait: one title a terminal at most")
        #expect(sync.supersededTitles - dropped >= 2940)
        await sync.waitForUpdates()
        #expect(sync.backlog == 0)
        for frame in frames { frame() }
        // Every terminal's row, at its newest title.
        #expect(rows.count == 30)
        for surface in [1, 15, 30] {
            let row = sync.tree?.workspaces.first { $0.id == "rig-ws-\(surface)" }
            #expect(row?.tabs.first?.title == "t\(2970 + surface - 1)")
        }
        await sync.daemon?.close()
        await sync.unbind()
    }

    /// The wait between two whole-tree publications grows with the list: none under 1,000
    /// workspaces, a second at 10,000 and beyond.
    @Test func aLongListsWholeTreesWaitLongerTheLongerItIs() {
        #expect(WorkspaceSync.topologyInterval(rows: 0) == 0)
        #expect(WorkspaceSync.topologyInterval(rows: 999) == 0)
        #expect(WorkspaceSync.topologyInterval(rows: 1_000) == 0.1)
        #expect(WorkspaceSync.topologyInterval(rows: 5_000) == 0.5)
        #expect(WorkspaceSync.topologyInterval(rows: 10_000) == 1)
        #expect(WorkspaceSync.topologyInterval(rows: 50_000) == 1)
    }

    /// A workspace added on the fake Mac, as its daemon announces one (`LiveFloodDaemon.addWorkspace`).
    private func added(_ surface: Int, revision: Int) throws -> DaemonEvent {
        let row: [String: Any] = [
            "id": surface, "key": "rig-ws-\(surface)", "name": "Agent \(surface)",
            "screens": [["id": surface, "active": true, "active_pane": surface,
                         "panes": [["id": surface, "active_tab": 0,
                                    "tabs": [["surface": surface, "kind": "pty", "title": "zsh", "cwd": "/tmp"]]]]]],
        ]
        let event: [String: Any] = ["event": "workspace-added", "workspace": surface, "index": 0,
                                    "workspace_revision": revision, "entity": row]
        return DaemonEvent.parse(try JSONSerialization.data(withJSONObject: event))
    }

    /// A long list's whole tree (a workspace came, went or moved) goes out at once after a quiet
    /// interval, then waits for the interval: the rows the store holds take their changes
    /// meanwhile, and one tree with everything since follows. Each one published on its own was a
    /// pass over every row of the store, the inbox and the Feed, several times a second.
    @Test(.timeLimit(.minutes(1))) func aLongListsWholeTreeWaitsForItsInterval() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5, rows: 1_200))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        #expect(sync.tree?.workspaces.count == 1_200)
        var frames: [@MainActor () -> Void] = []
        sync.nextFrame = { frames.append($0) }
        var now: TimeInterval = 1_000
        sync.clock = { now }
        var timers: [@MainActor () -> Void] = []
        sync.after = { _, work in timers.append(work) }
        var trees: [Int] = []
        var rows: [Set<String>] = []
        sync.onTree = { trees.append($0.workspaces.count) }
        sync.onRows = { _, ids, _ in rows.append(ids) }
        func frame() {
            let due = frames
            frames = []
            for run in due { run() }
        }
        // The first after a quiet interval: at once.
        sync.handle(try added(1_201, revision: 2))
        await sync.waitForUpdates()
        frame()
        #expect(trees == [1_201])
        // Inside the interval (0.12 s at 1,200 rows): the tree waits, the rows held go on.
        now += 0.01
        sync.handle(try added(1_202, revision: 3))
        sync.handle(.titleChanged(surface: 1, title: "one"))
        await sync.waitForUpdates()
        frame()
        #expect(trees == [1_201])
        #expect(timers.count == 1)
        #expect(sync.heldTopologies == 1)
        #expect(rows.last?.contains("rig-ws-1") == true)
        sync.handle(try added(1_203, revision: 4))
        await sync.waitForUpdates()
        frame()
        #expect(trees == [1_201])
        #expect(timers.count == 1, "one wait for the trees held")
        // The interval ends: one tree, with both.
        now += 1
        for timer in timers { timer() }
        #expect(trees == [1_201, 1_203])
        // Quiet again: the next one goes out at once.
        now += 1
        sync.handle(try added(1_204, revision: 5))
        await sync.waitForUpdates()
        frame()
        #expect(trees == [1_201, 1_203, 1_204])
        await sync.daemon?.close()
        await sync.unbind()
    }

    /// An agent's change and a title after it, in one frame: the frame's one publication still says
    /// an agent changed, so the coordinator hands the rows to the Feed's agent check (an ask the
    /// person answered in the Mac's terminal resolves, `TerminalFeed.treeChanged`). A frame that
    /// kept only its last event's flag let a spinner title erase the agent's change.
    @Test(.timeLimit(.minutes(1))) func aFramesAgentChangeSurvivesATitleAfterIt() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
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
        await sync.unbind()
    }

    /// A caller that lists right after a change (create, duplicate) reads the change, even when
    /// it still waits for the frame and the Mac answers the list with `unchanged`.
    @Test(.timeLimit(.minutes(1))) func aListReadsWhatWaitsForTheFrame() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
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
        await sync.unbind()
    }

    /// A rig workspace's terminal title (the flood daemon's rows have one tab each).
    static func title(_ tree: DaemonTree?, _ surface: Int) -> String? {
        tree?.workspaces.first { $0.id == "rig-ws-\(surface)" }?.tabs.first?.title
    }

    /// The line goes (an unbind, a failed setup) with a frame's row changes still waiting: they
    /// reach the store then, so a row that changed in that frame shows its last state while the Mac
    /// is away. No whole tree goes out: the store would read it as a live list (#47342 review, finding 5).
    /// (A frame's agent flag and a frame that changed which rows exist, as the line goes:
    /// `WorkspaceSyncReplayTests.Store.aFramesAgentChangeAnswersTheAskWhenTheLineGoes`.)
    @Test(.timeLimit(.minutes(1))) func theLastFramesRowsArePublishedWhenTheLineGoes() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 5))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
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
        await sync.unbind()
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

    #endif
}
