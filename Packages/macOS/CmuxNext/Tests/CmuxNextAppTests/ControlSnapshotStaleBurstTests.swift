import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Foundation
import Testing

/// hang-watch d5096048ea (cmuxterm-hq#45011): cosmic-gray's NEXT hung 2.9 s and 6.1 s in
/// `ControlSnapshotPublisher.publishNow` -> `topology`, called from the workspace cache's stale hop. Each cached
/// workspace a batch marked stale started its own hop, and while a CLI read waited on its write barrier
/// (`hasWaiters`) every hop published at once: N changed workspaces built the whole topology N times on one
/// main-actor stretch. This drives that shape (a read waiting, then one title burst across every workspace) and
/// counts the builds.
@MainActor @Suite(.serialized)
struct ControlSnapshotStaleBurstTests {
    static let count: UInt64 = 400

    @MainActor final class Executor: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    struct SoonFrames: ControlFrameSource {
        func scheduleFrame(_ work: @escaping @MainActor @Sendable () -> Void) { Task { @MainActor in work() } }
    }

    private static func drain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    @Test func aTitleBurstWithAReadWaitingBuildsTheTopologyOnce() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        _ = services.daemon.store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: (1...Self.count).map { id in
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id))])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)), frameSource: SoonFrames())
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: SoonFrames(), notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        await Self.drain()

        // A CLI read waiting on a write barrier no publish reaches in this test: the publisher publishes on each hop.
        let snapshots = router.snapshots
        let waiter = Task { await snapshots.snapshot(reflecting: .max, deadline: .now + .seconds(30)) }
        defer { waiter.cancel() }
        for _ in 0..<200 where !snapshots.hasWaiters { await Task.yield() }
        try #require(snapshots.hasWaiters)

        let builds = publisher.builds
        let started = ContinuousClock.now
        for id in 1...Self.count { services.daemon.store.apply(.titleChanged(surface: SurfaceID(rawValue: id), title: "t\(id)")) }
        await Self.drain()
        let elapsed = ContinuousClock.now - started
        let built = publisher.builds - builds
        print("STALEBURST workspaces=\(Self.count) builds=\(built) elapsed=\(elapsed)")
        #expect(built <= 2, "\(built) topology builds for one title burst over \(Self.count) workspaces with a read waiting (want 1)")
        #expect(snapshots.current.topology.workspaces.flatMap(\.panes).flatMap(\.tabs).allSatisfy { $0.title?.hasPrefix("t") == true },
                "the publish missed titles of the burst")
    }
}
