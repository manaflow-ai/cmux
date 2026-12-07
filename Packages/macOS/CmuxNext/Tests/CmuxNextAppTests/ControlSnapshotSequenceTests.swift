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
/// - a model change with no reader builds nothing and asks for no frame (it built the snapshot on the next frame); the
///   next read builds it once and shows the change.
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
        _ = await router.snapshots.fresh() // a change the first build's reads made is built: the rig starts fresh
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

    @Test func aModelChangeBuildsNothingUntilAReadAndTheReadShowsIt() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let (asked, builds) = (rig.frames.asked, rig.publisher.builds)
        rig.store.apply(.titleChanged(surface: 1, title: "changed"))
        await Self.settle(rig)
        #expect(rig.frames.asked == asked, "\(rig.frames.asked - asked) frames asked for a change with no reader (want 0)")
        #expect(rig.publisher.builds == builds, "\(rig.publisher.builds - builds) builds for a change with no reader (want 0)")
        #expect(rig.router.snapshots.isStale, "the change did not mark the snapshot stale")
        let read = await rig.router.snapshots.fresh()
        #expect(read.topology.workspaces.first?.panes.first?.tabs.first?.title == "changed", "the read after the change shows the old title")
        #expect(rig.publisher.builds == builds + 1, "\(rig.publisher.builds - builds) builds for one read (want 1)")
    }
}
