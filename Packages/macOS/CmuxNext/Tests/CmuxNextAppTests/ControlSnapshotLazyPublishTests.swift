import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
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
        let reply = await router.handle(ControlRequest(method: "system.ping"))
        #expect((try? reply.get()) != nil)
        #expect(publisher.builds == builds + 1, "\(publisher.builds - builds) builds for one read after the frames (want 1)")
        // A second read with nothing changed builds nothing.
        _ = await router.handle(ControlRequest(method: "system.ping"))
        #expect(publisher.builds == builds + 1)
    }

    /// A key-window change (a notification, not an observed value) with no reader builds nothing either: it marks
    /// the snapshot stale at once and again on its one frame, and the read after it builds the snapshot once. It
    /// published on that frame, read or not.
    @Test func aKeyWindowChangeWithNoReaderBuildsNothingAndOneReadBuildsOnce() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)), frameSource: SoonFrames())
        let (frames, center) = (ControlSnapshotSequenceTests.ManualFrames(), NotificationCenter())
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: center)
        publisher.start()
        defer { publisher.stop() }
        for _ in 0..<8 { await Task.yield() }
        // A first read builds whatever the start left stale.
        _ = await router.handle(ControlRequest(method: "system.ping"))
        let (builds, asked) = (publisher.builds, frames.asked)

        for _ in 0..<5 { center.post(name: NSWindow.didBecomeKeyNotification, object: nil) }
        for _ in 0..<8 { await Task.yield() }
        #expect(router.snapshots.isStale, "the key-window change left the snapshot fresh: the next read answers with the old key window")
        #expect(frames.asked - asked == 1, "\(frames.asked - asked) frames asked for 5 key-window changes before a frame (want 1)")
        // A read between the notification and its frame builds once and ends the mark.
        _ = await router.handle(ControlRequest(method: "system.ping"))
        #expect(publisher.builds - builds == 1, "\(publisher.builds - builds) builds for one read after the change (want 1)")
        // The frame marks it again (what a notification announces can land after it) and builds nothing.
        frames.fire()
        for _ in 0..<8 { await Task.yield() }
        #expect(publisher.builds - builds == 1, "the frame after a key-window change built the snapshot with no reader")
        #expect(router.snapshots.isStale, "the frame after the change did not mark the snapshot again")
        _ = await router.handle(ControlRequest(method: "system.ping"))
        #expect(publisher.builds - builds == 2, "\(publisher.builds - builds) builds after the read that follows the frame (want 2)")
    }
}
