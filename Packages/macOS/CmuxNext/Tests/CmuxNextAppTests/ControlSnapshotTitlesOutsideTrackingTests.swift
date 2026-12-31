// test-category: guard why=chat-titles-built-inside-the-control-publishers-tracking-copied-its-access-list-7.8-percent-of-main-at-940-workspaces
import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// The control snapshot publisher named each workspace's agent chats (Search Tabs' titles) inside its own Observation
/// tracking. Each workspace's titles are built in a tracking of their own (`ControlTabTitleCache`), and a tracking that
/// ends inside another copies the outer one's whole access list to add its reads to it: a publish that named W
/// workspaces' chats copied a list that grew with every one of them (5.2% of main-thread samples at about 850
/// workspaces, 7.8% at about 940, in `generateAccessList` under `ControlTabTitleCache.make`). The publisher's tracking
/// then also held every read of every title, so a change only a title reads woke it too.
///
/// The titles are built before the publisher's tracking, so no title read reaches it. What this counts, in a session
/// of 10 workspaces and in one of 1,000, for a change only one chat's title reads (its tab becomes a New Tab page):
/// - the publisher's tracking does not wake (it woke once before the titles moved out: it held that title's reads);
/// - the next publish names one workspace's chats, and visits as many workspaces at 1,000 as at 10;
/// - the snapshot is stale inside the change, so a control read that comes before the publish builds the new title;
/// - the published titles are what a fresh build makes.
/// It counts builds, visits and wakes, never time: the copy itself is inside Observation and has no counter.
@MainActor @Suite(.serialized)
struct ControlSnapshotTitlesOutsideTrackingTests {
    private struct Rig {
        let services: AppServices
        let router: ControlRouter
        let frames: ControlSnapshotSequenceTests.ManualFrames
        let publisher: ControlSnapshotPublisher
        var store: DaemonStore { services.daemon.store }
    }

    /// What one title change cost.
    private struct Cost: Equatable {
        /// Wakes of the publisher's own tracking inside the change.
        var publisherWakes: Int
        /// Workspaces whose chats the next publish named.
        var titleBuilds: Int
        /// Workspaces the next publish's topology pass visited.
        var workspaceVisits: Int
    }

    /// The surface of the chat whose title changes.
    private static let changed = SurfaceID(rawValue: 3)

    /// `count` workspaces, each one pane holding an agent chat (titled with its page's address, as chats' records are)
    /// and a terminal.
    private static func tree(_ count: UInt64) -> DaemonTree {
        DaemonTree(workspaces: (1...count).map { id in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, title: "about:blank")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:titles-outside-tracking", session: "s-\(id)", harness: "claude"))
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [chat, TabSnapshot(surface: SurfaceID(rawValue: 1_000_000 + id), kind: .pty)])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        })
    }

    /// A started publisher on frames the test runs, over `count` workspaces; its first publish is done. No suspension
    /// point: nothing else on the main actor runs between the first publish and what the caller does next.
    private static func rig(workspaces count: UInt64) -> Rig {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: tree(count))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: ControlSnapshotSequenceTests.Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ControlSnapshotSequenceTests.ManualFrames()
        // A private center, as in ControlSnapshotSequenceTests: other suites' windows never publish this snapshot.
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        return Rig(services: services, router: router, frames: frames, publisher: publisher)
    }

    /// Makes the changed chat's tab a New Tab page: only its title reads that (`RestoredNewTabPages.shows`, one key of
    /// the observed page ids); the topology does not.
    private static func showNewTabPage(on chat: TabModel, _ rig: Rig) {
        let key = rig.services.agentTabs.tabKey(chat.id, machine: MachineRegistry.localID)
        rig.services.agentTabs.newTabPages[key] = (AgentPaneNewTab(kind: .agent),
                                                   NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in }))
    }

    /// The cost of one chat's title change in a session of `count` workspaces, and of the publish after it. One
    /// synchronous stretch from the publisher's first publish to the end, so no other main-actor work is counted.
    private static func costOfOneTitleChange(workspaces count: UInt64) throws -> Cost {
        let rig = Self.rig(workspaces: count)
        defer { rig.publisher.stop() }
        let cache = rig.publisher.workspaceInfos
        try #require(cache.tabTitles.workspaceBuilds == Int(count), "fixture: the first publish named \(cache.tabTitles.workspaceBuilds) of \(count) workspaces' chats")
        let chat = try #require(rig.store.tab(surface: changed))
        func published() -> String? { rig.router.snapshots.current.tabSearch.titles[chat.id] }
        let before = try #require(published(), "fixture: the first publish did not name the chat")

        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { showNewTabPage(on: chat, rig) }
        // Inside the change, before any hop: a control read now builds the snapshot instead of answering with the old title.
        #expect(rig.router.snapshots.isStale, "one chat's title change left the snapshot fresh at \(count) workspaces: a read before the publish answers with the old title")
        let publisherWakes = wakes.bySite.filter { $0.key.hasPrefix("CmuxNextApp/ControlSnapshotPublisher.swift:") }.values.reduce(0, +)

        let (builds, visits) = (cache.tabTitles.workspaceBuilds, cache.workspaceVisits)
        rig.publisher.publishNow()
        let cost = Cost(publisherWakes: publisherWakes, titleBuilds: cache.tabTitles.workspaceBuilds - builds,
                        workspaceVisits: cache.workspaceVisits - visits)
        try #require(published() != before, "fixture: the chat is still titled \(before): the change did not reach its title")
        #expect(rig.router.snapshots.current.tabSearch.titles == TabSearchFactsBuilder.titles(rig.store.workspaces, TabTitleResolver(services: rig.services)),
                "the published titles differ from a fresh build at \(count) workspaces")
        return cost
    }

    @Test(.timeLimit(.minutes(3)))
    func oneTitleChangeCostsTheSameAtTenWorkspacesAndAtAThousand() throws {
        let small = try Self.costOfOneTitleChange(workspaces: 10)
        let large = try Self.costOfOneTitleChange(workspaces: 1_000)
        // Every count, also when the test passes.
        print("one title change, 10 workspaces: \(small)")
        print("one title change, 1,000 workspaces: \(large)")
        #expect(large == small, "one chat's title change cost \(small) at 10 workspaces and \(large) at 1,000")
        #expect(small.titleBuilds == 1, "the publish after one chat's title change named \(small.titleBuilds) workspaces' chats (want 1)")
        #expect(large.titleBuilds == 1, "the publish after one chat's title change named \(large.titleBuilds) of 1,000 workspaces' chats (want 1)")
        #expect(small.publisherWakes == 0 && large.publisherWakes == 0,
                "a change only a chat's title reads woke the publisher's tracking (\(small.publisherWakes) at 10, \(large.publisherWakes) at 1,000): the titles were built inside it")
    }

    /// With the titles outside the publisher's tracking, their own tracking still marks the snapshot stale: the read
    /// after a title change builds the snapshot and answers with the new title. No frame publishes it with no reader
    /// (a publish on the frame after every change built the topology on each display frame while agents streamed).
    @Test func aTitleChangeReachesTheNextRead() async throws {
        let rig = Self.rig(workspaces: 10)
        defer { rig.publisher.stop() }
        let chat = try #require(rig.store.tab(surface: Self.changed))
        let before = rig.router.snapshots.current.tabSearch.titles[chat.id]
        let builds = rig.publisher.builds
        Self.showNewTabPage(on: chat, rig)
        let wanted = TabSearchFactsBuilder.titles(rig.store.workspaces, TabTitleResolver(services: rig.services))[chat.id]
        try #require(wanted != before, "fixture: the change did not reach the chat's title")
        // The hop the change queued and any frame it asked for: a bounded number of turns, never a wait for time.
        for _ in 0..<8 {
            for _ in 0..<8 { await Task.yield() }
            rig.frames.fire()
        }
        #expect(rig.publisher.builds == builds, "\(rig.publisher.builds - builds) snapshot builds for a title change with no reader (want 0)")
        let read = await rig.router.snapshots.fresh()
        #expect(read.tabSearch.titles[chat.id] == wanted, "the read after the change answers with the old title: nothing marked the snapshot stale for it")
        #expect(rig.publisher.builds - builds == 1, "\(rig.publisher.builds - builds) builds for one read after the change (want 1)")
    }
}
