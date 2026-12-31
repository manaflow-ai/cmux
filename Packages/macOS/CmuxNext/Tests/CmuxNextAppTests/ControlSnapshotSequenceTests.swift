import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The control snapshot publisher's work per daemon change, with display frames the test runs itself (no display
/// link in a test process, no clock, no wait for time to pass):
/// - a daemon batch that changes nothing the topology shows (a busy terminal's activity, a status tick in another
///   workspace) moves the published sequence, so a CLI read waiting on its write barrier still wakes, but maps no
///   topology: each such batch rebuilt it (10 printing terminals in STRESS; perf-lead.md issue 5);
/// - a model change with no reader asks for no frame and builds nothing (it published on the frame after every
///   change, read or not: 237 to 336 publishes in a 10 s sidebar scroll at 1,500 workspaces while agents streamed);
///   the next read builds the snapshot once and shows the change, and so does a read that starts to wait for it.
@MainActor @Suite(.serialized)
struct ControlSnapshotSequenceTests {
    @MainActor final class Executor: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// Display frames the test runs: `fire()` runs the work asked for so far, as one frame.
    final class ManualFrames: ControlFrameSource, @unchecked Sendable { // touched on the main actor only
        nonisolated(unsafe) private var pending: [@MainActor @Sendable () -> Void] = [] // main actor only
        nonisolated(unsafe) private(set) var asked = 0 // main actor only
        func scheduleFrame(_ work: @escaping @MainActor @Sendable () -> Void) {
            asked += 1
            pending.append(work)
        }
        @MainActor func fire() {
            let due = pending
            pending = []
            due.forEach { $0() }
        }
        @MainActor var isEmpty: Bool { pending.isEmpty }
    }

    private struct Rig {
        let services: AppServices
        let router: ControlRouter
        let frames: ManualFrames
        let publisher: ControlSnapshotPublisher
        var store: DaemonStore { services.daemon.store }
    }

    /// One workspace with one tab, a started publisher on manual frames, its first publish done.
    private static func rig() async -> Rig {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1))])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1",
                                                                        screens: [screen])]))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ManualFrames()
        // A private center: the windows other suites open, key and close in this process post on the default one,
        // and each would publish (a topology build) inside a measured window (j912: 1 extra build in 541 s).
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        let rig = Rig(services: services, router: router, frames: frames, publisher: publisher)
        await Self.settle(rig)
        return rig
    }

    /// Runs the main-actor work the change queued (observation hops) and the frames it asked for, until both are
    /// done: a bounded number of turns, never a wait for time.
    private static func settle(_ rig: Rig) async {
        for _ in 0..<50 {
            for _ in 0..<8 { await Task.yield() }
            if rig.frames.isEmpty { return }
            rig.frames.fire()
        }
    }

    @Test func aBatchThatChangesNoTopologyOnlyMovesTheSequence() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let builds = rig.publisher.builds
        let target = rig.store.appliedSequence + 7
        rig.store.advanceAppliedSequence(to: target)
        await Self.settle(rig)
        #expect(rig.router.snapshots.current.topology.daemonSequence == target, "a read waiting on the barrier would not wake")
        #expect(rig.publisher.builds == builds, "\(rig.publisher.builds - builds) topology builds for a batch that changed nothing it shows")
        #expect(rig.publisher.sequencePublishes > 0)
    }

    /// The first tab's title in `snapshot` (read off the main actor too: a wait's predicate runs under the store's lock).
    nonisolated private static func title(_ snapshot: ControlSnapshot) -> String? {
        snapshot.topology.workspaces.first?.panes.first?.tabs.first?.title
    }

    /// Ten changes with no control read between them: no frame is asked for and no topology is built. The one read
    /// after them builds the snapshot once and shows the last change; a second read builds nothing.
    @Test func modelChangesWithNoReaderBuildNothingAndTheNextReadShowsThem() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let (asked, builds) = (rig.frames.asked, rig.publisher.builds)
        for step in 1...10 {
            rig.store.apply(.titleChanged(surface: 1, title: "changed \(step)"))
            await Self.settle(rig) // the observation hops, and any frame they asked for
        }
        #expect(rig.frames.asked - asked == 0, "\(rig.frames.asked - asked) frames asked for 10 changes with no reader (want 0)")
        #expect(rig.publisher.builds - builds == 0, "\(rig.publisher.builds - builds) topology builds for 10 changes with no reader (want 0)")
        #expect(rig.router.snapshots.isStale, "the changes left the snapshot fresh: the next read answers with the old title")
        let read = await rig.router.snapshots.fresh()
        #expect(Self.title(read) == "changed 10", "the read after the changes shows \(Self.title(read) ?? "no title")")
        #expect(rig.publisher.builds - builds == 1, "\(rig.publisher.builds - builds) builds for one read after 10 changes (want 1)")
        _ = await rig.router.snapshots.fresh()
        #expect(rig.publisher.builds - builds == 1, "a second read with nothing changed built the snapshot again")
    }

    /// A read that starts to wait after the change it waits for (the change built nothing: no reader was there)
    /// gets the snapshot built for it; it does not wait out its deadline for a publish nobody would make.
    @Test func aReadThatStartsToWaitOnAStaleSnapshotIsBuiltFor() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let builds = rig.publisher.builds
        rig.store.apply(.titleChanged(surface: 1, title: "waited for"))
        await Self.settle(rig)
        #expect(rig.publisher.builds == builds, "fixture: the change was built with no reader")
        // The deadline only bounds a failure: the build is asked for when the wait starts.
        let shown = await rig.router.snapshots.snapshot(where: { Self.title($0) == "waited for" }, deadline: .now + .seconds(20))
        #expect(shown != nil, "the wait ended at its deadline: nothing built the stale snapshot for it")
        #expect(rig.publisher.builds - builds == 1, "\(rig.publisher.builds - builds) builds for one waiting read (want 1)")
    }

    /// A read waiting when the change lands is published to on the change's turn, with no frame asked for. (The
    /// read starts on another thread: when it has not begun to wait within these turns, the change lands first and
    /// the wait asks for its own build. Either order answers it; neither asks for a frame.)
    @Test func aChangeWithAReadWaitingIsPublishedWithoutAFrame() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let (asked, snapshots) = (rig.frames.asked, rig.router.snapshots)
        let waiting = Task { await snapshots.snapshot(where: { Self.title($0) == "awaited" }, deadline: .now + .seconds(20)) }
        for _ in 0..<2_000 where !snapshots.hasWaiters { await Task.yield() }
        rig.store.apply(.titleChanged(surface: 1, title: "awaited"))
        let shown = await waiting.value
        #expect(shown != nil, "the waiting read was not published to")
        #expect(rig.frames.asked - asked == 0, "the publish for a waiting read asked for \(rig.frames.asked - asked) frames (want 0)")
    }
}
