import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Testing

/// A control work-queue frame (a script's CLI calls, 1000 a second under load) marks the control snapshot stale
/// instead of building it: each drained frame mapped the topology and walked every mounted pane on the main thread,
/// a full publish every display frame while a script ran. The snapshot is built when a read needs it, once for
/// any number of frames before that read, and still covers the writes those frames made (read-your-writes).
@MainActor @Suite(.serialized)
struct ControlSnapshotLazyPublishTests {
    @MainActor final class Executor: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// Runs each frame's work on the next main-actor turn (no display link in a test process).
    struct SoonFrames: ControlFrameSource {
        func scheduleFrame(_ work: @escaping @MainActor @Sendable () -> Void) { Task { @MainActor in work() } }
    }

    /// The same frames on the app's main-thread budget, as the app's control frames are.
    final class BudgetedSoonFrames: ControlFrameSource {
        // Read only on the main actor (mainFrameBudget); the budget is a main-actor class made there.
        nonisolated(unsafe) private let budgetRef: MainFrameBudget
        let mainTaskBoard: MainTaskBoard?

        @MainActor init(budget: MainFrameBudget) {
            budgetRef = budget
            mainTaskBoard = budget.board
        }

        @MainActor var mainFrameBudget: MainFrameBudget? { budgetRef }
        func scheduleFrame(_ work: @escaping @MainActor @Sendable () -> Void) { Task { @MainActor in work() } }
    }

    /// On the app's budget, a burst of CLI writes with no reader builds no snapshot and charges one automation task
    /// per write, none for a publish: a work-queue frame only marks the snapshot stale, inside its own drain (the
    /// separate `control.publish` task each frame paid while every frame published is gone).
    ///
    /// Both tests give the publisher a private notification center: in the full parallel run the windows other suites
    /// open, key and close post on the default one, and each publish counted as a build here (4 and 11 extra builds,
    /// jobs 122238887723 and 122242789085).
    @Test func budgetedWorkQueueFramesWithNoReaderBuildNothingAndChargeNoPublishTask() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let budget = MainFrameBudget()
        let frames = BudgetedSoonFrames(budget: budget)
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)), frameSource: frames)
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: SoonFrames(), notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        for _ in 0..<8 { await Task.yield() }
        let builds = publisher.builds
        let tasks = budget.stats.tasks[1]

        for _ in 0..<100 {
            try await router.workQueue.run(method: "test.write", deadline: .now + .seconds(10)) {}
        }
        for _ in 0..<8 { await Task.yield() }
        #expect(publisher.builds == builds, "\(publisher.builds - builds) snapshot builds for 100 work-queue frames with no reader (want 0)")
        #expect(budget.stats.tasks[1] - tasks == 100, "\(budget.stats.tasks[1] - tasks) automation tasks for 100 writes (want 100: one per write, no publish task)")
        #expect(router.snapshots.isStale, "the frames did not mark the snapshot stale")
    }

    @Test func workQueueFramesWithNoReaderBuildNothingAndOneReadBuildsOnce() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)), frameSource: SoonFrames())
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: SoonFrames(), notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        for _ in 0..<8 { await Task.yield() }
        let builds = publisher.builds

        for _ in 0..<100 {
            try await router.workQueue.run(method: "test.write", deadline: .now + .seconds(10)) {}
        }
        for _ in 0..<8 { await Task.yield() }
        #expect(publisher.builds == builds, "\(publisher.builds - builds) snapshot builds for 100 work-queue frames with no reader (want 0)")

        // One read: the snapshot is built for it, once.
        let reply = await router.handle(ControlRequest(method: "snapshot.get"))
        #expect((try? reply.get()) != nil)
        #expect(publisher.builds == builds + 1, "\(publisher.builds - builds) builds for one read after the frames (want 1)")
        // A second read with nothing changed builds nothing.
        _ = await router.handle(ControlRequest(method: "snapshot.get"))
        #expect(publisher.builds == builds + 1)
    }

    /// A liveness probe and the stall and queue reports read no snapshot, so a stale one is not built for them: they
    /// answer without the main actor, also during a main-thread stall (the build waited for the stall to end, and a
    /// probe with a timeout called the app dead). The snapshot stays stale until a read of it, which builds it once.
    @Test func diagnosticMethodsBuildNoStaleSnapshotAndASnapshotReadBuildsOnce() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)), frameSource: SoonFrames())
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: SoonFrames(), notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        for _ in 0..<8 { await Task.yield() }
        _ = await router.snapshots.fresh()
        try await router.workQueue.run(method: "test.write", deadline: .now + .seconds(10)) {}
        for _ in 0..<8 { await Task.yield() }
        #expect(router.snapshots.isStale, "the write did not mark the snapshot stale")
        let builds = publisher.builds

        for method in ["system.ping", "app.hangs", "debug.hangs", "debug.queue"] {
            let reply = await router.handle(ControlRequest(method: method))
            #expect((try? reply.get()) != nil, "\(method) failed: \(reply)")
        }
        #expect(publisher.builds == builds, "\(publisher.builds - builds) snapshot builds for 4 diagnostic calls (want 0)")
        #expect(router.snapshots.isStale, "a diagnostic call built the stale snapshot")

        _ = try await router.handle(ControlRequest(method: "snapshot.get")).get()
        #expect(publisher.builds == builds + 1, "\(publisher.builds - builds) builds for one snapshot read (want 1)")
        #expect(!router.snapshots.isStale)
    }

    // MARK: Model changes in a large session

    /// A started publisher over a store of `others + 1` workspaces (``ActionWakesSession/tree(others:)``: the STRESS mix
    /// and agent chat workspaces, no window), on display frames the test runs; its first build is done.
    private static func session(others: Int) async -> (ControlRouter, DaemonStore, ControlSnapshotSequenceTests.ManualFrames, ControlSnapshotPublisher) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: ActionWakesSession.tree(others: others))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ControlSnapshotSequenceTests.ManualFrames()
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        for _ in 0..<8 { await Task.yield() }
        _ = await router.snapshots.fresh()
        return (router, store, frames, publisher)
    }

    /// Adds tab `index` (titled `lazy-<index>`) to the session's acted pane, as the daemon's `tab-added` at the next sequence.
    private static func addTab(_ index: Int, to store: DaemonStore) {
        let surface = SurfaceID(rawValue: UInt64(900_100 + index))
        let delta = TabDelta(workspace: ActionWakesSession.handle, screen: ActionWakesSession.screen, pane: ActionWakesSession.p1,
                             surface: surface, index: nil, entity: TabSnapshot(surface: surface, title: "lazy-\(index)"), clientTransactionID: nil)
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: store.appliedSequence + 1, event: .tabAdded(delta))])
    }

    /// 20 new tabs with no control reader build no snapshot and ask for no frame, in a session of 200 workspaces and
    /// of 1,200 (each change built it on the next frame: 42% of the main thread's stalls at 1,283 workspaces). Then one
    /// `snapshot.get` lists all 20, and its build maps only the changed workspace again.
    @Test(.timeLimit(.minutes(5)), arguments: [199, 1_199])
    func newTabsWithNoReaderBuildNothingAndOneReadListsThemAll(others: Int) async throws {
        let (router, store, frames, publisher) = await Self.session(others: others)
        defer { publisher.stop() }
        let before = try #require(try await router.handle(ControlRequest(method: "snapshot.get")).get()["tab_count"]?.intValue)
        let (builds, asked) = (publisher.builds, frames.asked)
        let (infos, titles) = (publisher.workspaceInfos.entryBuilds, publisher.workspaceInfos.tabTitles.builds)

        for index in 0..<20 { Self.addTab(index, to: store) }
        for _ in 0..<8 { await Task.yield() }
        #expect(publisher.builds == builds, "\(publisher.builds - builds) snapshot builds for 20 new tabs with no reader (want 0)")
        #expect(frames.asked == asked, "\(frames.asked - asked) frames asked for 20 new tabs with no reader (want 0)")

        let reply = try await router.handle(ControlRequest(method: "snapshot.get")).get()
        #expect(reply["tab_count"]?.intValue == before + 20, "the read lists \(reply["tab_count"]?.intValue ?? -1) tabs, not \(before + 20)")
        let shown = Set(router.snapshots.current.topology.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.title))
        #expect((0..<20).allSatisfy { shown.contains("lazy-\($0)") }, "the read misses new tabs")
        #expect(publisher.builds == builds + 1, "\(publisher.builds - builds) builds for one read (want 1)")
        #expect(publisher.workspaceInfos.entryBuilds - infos <= 1, "the read mapped \(publisher.workspaceInfos.entryBuilds - infos) workspaces again (want 1)")
        #expect(publisher.workspaceInfos.tabTitles.builds - titles <= 1, "the read named the chats of \(publisher.workspaceInfos.tabTitles.builds - titles) workspaces again (want 1)")
    }

    /// A read that waits on a write barrier is never left waiting by the lazy publish: whether it starts waiting before
    /// the daemon's change lands or after (then nothing was built for it), it gets the change without a display frame.
    @Test(.timeLimit(.minutes(2)))
    func aBarrierReadGetsAChangeThatLandsBeforeOrAfterItWaits() async throws {
        let (router, store, frames, publisher) = await Self.session(others: 2)
        defer { publisher.stop() }
        // After: the change landed with no waiter (only marked stale), then the read waits on its sequence.
        Self.addTab(0, to: store)
        let landed = store.appliedSequence
        let after = await router.snapshots.snapshot(reflecting: landed, deadline: .now + .seconds(10))
        #expect(after.map { $0.topology.daemonSequence >= landed } == true, "a read after the change timed out")
        // Before: the read waits first, then the change lands.
        let target = store.appliedSequence + 1
        let waiting = Task { await router.snapshots.snapshot(reflecting: target, deadline: .now + .seconds(10)) }
        for _ in 0..<8 { await Task.yield() }
        Self.addTab(1, to: store)
        let before = await waiting.value
        #expect(before.map { $0.topology.daemonSequence >= target } == true, "a read waiting before the change timed out")
        #expect(frames.isEmpty, "the publisher asked for a display frame")
    }
}
