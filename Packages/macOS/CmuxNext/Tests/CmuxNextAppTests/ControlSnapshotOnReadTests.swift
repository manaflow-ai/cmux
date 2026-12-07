import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
import CmuxNextAgentLanes
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The control snapshot (what `snapshot.get`, `cmux tree` and every control method read) is built when a reader needs
/// it, not after each change. Each change built it on the next display frame, on the main thread, with or without a
/// control client, and each build named the agent chats of the session for Search Tabs inside the build's observation
/// tracking, after a walk of every workspace's place in the list (in a large session: 9 to 14 % of the main thread's
/// busy samples while tabs, splits and workspaces were made and closed).
///
/// A read after a change still shows it: no reader gets a snapshot older than the change it follows.
@MainActor @Suite(.serialized)
struct ControlSnapshotOnReadTests {
    @MainActor final class Executor: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    private struct Rig {
        let services: AppServices
        let router: ControlRouter
        let publisher: ControlSnapshotPublisher
        var store: DaemonStore { services.daemon.store }
    }

    /// A started publisher on `frames` over `count` workspaces, each with one pane that holds an agent chat and a
    /// terminal (no window); its first build and a first read are done.
    private static func rig(workspaces count: Int, frames: any ControlFrameSource) async -> Rig {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...UInt64(count)).map { Self.workspace($0) }))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)))
        // A private notification center: the windows other suites open, key and close must not publish this snapshot.
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        for _ in 0..<8 { await Task.yield() }
        _ = await router.handle(ControlRequest(method: "snapshot.get"))
        return Rig(services: services, router: router, publisher: publisher)
    }

    /// Workspace `id`: one pane with an agent chat (surface `id`) and a terminal.
    private static func workspace(_ id: UInt64) -> WorkspaceSnapshot {
        var chat = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, title: "chat \(id)")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: "s-\(id)", harness: "claude"))
        let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [chat, TabSnapshot(surface: SurfaceID(rawValue: 100_000 + id), kind: .pty)])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
    }

    /// The daemon's `tab-added` of a terminal tab titled `on-read-<index>` in workspace `workspace`'s pane, at the next
    /// sequence; returns that sequence.
    @discardableResult
    private static func addTab(_ index: Int, workspace: UInt64 = 1, to store: DaemonStore) -> UInt64 {
        let surface = SurfaceID(rawValue: UInt64(900_000 + index))
        let delta = TabDelta(workspace: WorkspaceHandle(rawValue: workspace), screen: ScreenID(rawValue: workspace),
                             pane: PaneID(rawValue: workspace), surface: surface, index: nil,
                             entity: TabSnapshot(surface: surface, kind: .pty, title: "on-read-\(index)"), clientTransactionID: nil)
        let sequence = max(store.appliedSequence, store.snapshotBarrier) + 1
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: sequence, event: .tabAdded(delta))])
        return sequence
    }

    /// The tab titles the last published snapshot lists.
    private static func shownTitles(_ router: ControlRouter) -> Set<String> {
        Set(router.snapshots.current.topology.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.title))
    }

    /// Runs the main-actor hops the changes queued and the display frames they asked for, until none is left: a bounded
    /// number of turns, never a wait for time.
    private static func settle(_ frames: ControlSnapshotSequenceTests.ManualFrames) async {
        for _ in 0..<50 {
            for _ in 0..<8 { await Task.yield() }
            if frames.isEmpty { return }
            frames.fire()
        }
    }

    /// 20 new tabs with no control reader build no snapshot and ask for no display frame, in a session of 20 workspaces
    /// and in one of 300 (each change built it on the next frame). Then one `snapshot.get` lists all 20, and its one
    /// build names the agent chats of the changed workspace only and reads no workspace list for them (each build
    /// walked the list of every workspace).
    @Test(.timeLimit(.minutes(5)), arguments: [20, 300])
    func newTabsWithNoReaderBuildNothingAndOneReadListsThemAll(workspaces: Int) async throws {
        let frames = ControlSnapshotSequenceTests.ManualFrames()
        let rig = await Self.rig(workspaces: workspaces, frames: frames)
        defer { rig.publisher.stop() }
        await Self.settle(frames)
        let before = try #require(try await rig.router.handle(ControlRequest(method: "snapshot.get")).get()["tab_count"]?.intValue)
        let titles = rig.publisher.workspaceInfos.tabTitles
        let (builds, asked, named, listed) = (rig.publisher.builds, frames.asked, titles.workspaceBuilds, titles.workspacesListed)

        for index in 0..<20 { Self.addTab(index, to: rig.store) }
        await Self.settle(frames)
        #expect(rig.publisher.builds == builds, "\(rig.publisher.builds - builds) snapshot builds for 20 new tabs with no reader (want 0)")
        #expect(frames.asked == asked, "\(frames.asked - asked) display frames asked for 20 new tabs with no reader (want 0)")

        let reply = try await rig.router.handle(ControlRequest(method: "snapshot.get")).get()
        #expect(reply["tab_count"]?.intValue == before + 20, "the read lists \(reply["tab_count"]?.intValue ?? -1) tabs, not \(before + 20)")
        let shown = Self.shownTitles(rig.router)
        #expect((0..<20).allSatisfy { shown.contains("on-read-\($0)") }, "the read misses new tabs")
        #expect(rig.publisher.builds == builds + 1, "\(rig.publisher.builds - builds) snapshot builds for one read (want 1)")
        #expect(titles.workspaceBuilds - named <= 1, "the read named the chats of \(titles.workspaceBuilds - named) workspaces again (want 1)")
        #expect(titles.workspacesListed == listed,
                "the read walked a list of \(titles.workspacesListed - listed) workspaces to name the chats (want 0 of \(workspaces))")
    }

    /// The worst case of a build on read: a control action whose change lands in the store (the daemon's `tab-added`, in
    /// a workspace the snapshot keeps from its last build), then at once a read through the router, with no display
    /// frame in between (these frames never run). The read lists the new tab: with no barrier, with the sequence the
    /// action answered as its barrier, and when the read waits on its barrier before the change lands.
    @Test(.timeLimit(.minutes(2)))
    func aTabAnActionAddsIsListedByTheNextReadWithNoFrame() async throws {
        let rig = await Self.rig(workspaces: 3, frames: DebugMouseSnapshotTests.NeverFrames())
        defer { rig.publisher.stop() }
        // As `action.run` sends a new tab to the daemon: off the main actor, no work-queue frame; the daemon's event lands.
        rig.router.register([ControlMethod.async("test.tab_added") { [store = rig.store] call in
            let index = call.params["index"]?.intValue ?? 0
            let sequence = await MainActor.run { Self.addTab(index, to: store) }
            return ["sequence": .number(Double(sequence))]
        }])
        // A change in another workspace, then a read: the snapshot keeps workspace 1 from the build before.
        _ = rig.store.apply(.titleChanged(surface: 2, title: "renamed"))
        _ = try await rig.router.handle(ControlRequest(method: "snapshot.get")).get()

        _ = try await rig.router.handle(ControlRequest(method: "test.tab_added", params: ["index": .number(0)])).get()
        _ = try await rig.router.handle(ControlRequest(method: "snapshot.get")).get()
        #expect(Self.shownTitles(rig.router).contains("on-read-0"), "the read right after the action misses its tab")

        let answered = try await rig.router.handle(ControlRequest(method: "test.tab_added", params: ["index": .number(1)])).get()
        let barrier = try #require(answered["sequence"])
        _ = try await rig.router.handle(ControlRequest(method: "snapshot.get", params: ["after": barrier])).get()
        #expect(Self.shownTitles(rig.router).contains("on-read-1"), "the read after the action's sequence misses its tab")

        let next = max(rig.store.appliedSequence, rig.store.snapshotBarrier) + 1
        let waiting = Task { try await rig.router.handle(ControlRequest(method: "snapshot.get", params: ["after": .number(Double(next))])).get() }
        for _ in 0..<8 { await Task.yield() }
        Self.addTab(2, to: rig.store)
        _ = try await waiting.value
        #expect(Self.shownTitles(rig.router).contains("on-read-2"), "a read waiting on its barrier before the change misses its tab")
    }
}
