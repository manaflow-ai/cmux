import CmuxNextSidebar
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Observation
import Testing

/// Verifies `SidebarRowFeed` observation and pacing optimizations:
/// - Single-row batched maps run `stage` + `batch.run()` + `finish` inside one observation (no double tracking).
/// - Multi-row batched maps still run `batch.run()` once and disarm lingering observations cleanly.
/// - Leading-edge + `DemandTimer` pacing flushes the first change after idle immediately on the next frame,
///   coalesces rapid bursts off the 120 Hz display link, leaves zero idle timers, and cancels cleanly on reset/park.
@MainActor @Suite struct SidebarRowFeedPacingAndObservationTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    @Observable final class Cell {
        var stageTitle: String
        var finishStatus: String
        init(_ title: String, status: String = "idle") {
            stageTitle = title
            finishStatus = status
        }
    }

    final class RecordingBatch: SidebarRowBatch {
        var runs = 0
        var staged: [String] = []
        func begin() { staged.removeAll(keepingCapacity: true) }
        func stage(_ text: String) -> Int {
            staged.append(text)
            return staged.count - 1
        }
        func run() -> Bool {
            runs += 1
            return true
        }
        func result(_ slot: Int) -> String { staged[slot] }
    }

    @Test func singleRowBatchObservesOnceAndMultiRowBatchRunsOnce() {
        let batch = RecordingBatch()
        let c0 = Cell("a"), c1 = Cell("b")
        let make0 = SidebarRowFeed.Make(batch: batch, stage: { batch.stage(c0.stageTitle) },
                                        finish: { SidebarWorkspace(id: WorkspaceID("w0"), machineID: .local, title: batch.result($0), status: c0.finishStatus) })
        let make1 = SidebarRowFeed.Make(batch: batch, stage: { batch.stage(c1.stageTitle) },
                                        finish: { SidebarWorkspace(id: WorkspaceID("w1"), machineID: .local, title: batch.result($0), status: c1.finishStatus) })

        var singleObserveCalls = 0
        let one = SidebarRowFeed.Make.rows([make0]) { _, body in
            singleObserveCalls += 1
            body()
        }
        #expect(one.count == 1 && one[0]?.title == "a")
        #expect(batch.runs == 1)
        #expect(singleObserveCalls == 1, "single-row batch observed \(singleObserveCalls) times (want 1, not 2)")

        var multiObserveCalls = 0
        let two = SidebarRowFeed.Make.rows([make0, make1]) { _, body in
            multiObserveCalls += 1
            body()
        }
        #expect(two.count == 2 && two[0]?.title == "a" && two[1]?.title == "b")
        #expect(batch.runs == 2, "multi-row batch must still run once for both rows")
        #expect(multiObserveCalls == 4)
    }

    @Test func singleRowBatchObservesBothStageAndFinishReads() {
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames(), batch = RecordingBatch(), cell = Cell("first", status: "s0")
        let id = WorkspaceID("w0")
        let feed = SidebarRowFeed(schedule: { frames.work.append($0) })
        var patches: [SidebarWorkspace] = []
        feed.onChange = { patches += $0 }

        feed.beginPass(inputs: 0)
        let make = SidebarRowFeed.Make(batch: batch, stage: { batch.stage(cell.stageTitle) },
                                       finish: { SidebarWorkspace(id: id, machineID: .local, title: batch.result($0), status: cell.finishStatus) })
        let row = feed.row(id, machine: .local, make: make)
        let filled = feed.fill([SidebarSection(kind: .machine(Self.machine), nodes: [.workspace(row)])]).flatMap(\.workspaces)
        #expect(filled.first?.title == "first" && filled.first?.status == "s0")

        // Change a property read only in finish.
        cell.finishStatus = "s1"
        #expect(frames.work.count == 1)
        let pending1 = frames.work
        frames.work.removeAll()
        pending1.forEach { $0() }
        #expect(patches.last?.status == "s1")

        // Change a property read only in stage.
        cell.stageTitle = "second"
        #expect(frames.work.count == 1)
        let pending2 = frames.work
        frames.work.removeAll()
        pending2.forEach { $0() }
        #expect(patches.last?.title == "second")
    }

    @Test func pacedFeedFlushesFirstChangeImmediatelyAndCoalescesBurst() async throws {
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames(), clock = ManualClock(), cell = Cell("t0")
        let (scheduled, scheduledCont) = AsyncStream<Void>.makeStream()
        var nextScheduled = scheduled.makeAsyncIterator()
        let id = WorkspaceID("w0")
        let feed = SidebarRowFeed(schedule: {
            frames.work.append($0)
            scheduledCont.yield()
        }, minFlushInterval: .milliseconds(100), paceClock: clock)
        var maps = 0
        var patches: [SidebarWorkspace] = []
        feed.onChange = { patches += $0 }

        func drainFrames() {
            while !frames.work.isEmpty {
                let batch = frames.work
                frames.work.removeAll()
                for item in batch { item() }
            }
        }

        feed.beginPass(inputs: 0)
        let stub = feed.row(id, machine: .local) {
            maps += 1
            return SidebarWorkspace(id: id, machineID: .local, title: cell.stageTitle)
        }
        _ = feed.fill([SidebarSection(kind: .machine(Self.machine), nodes: [.workspace(stub)])])
        #expect(maps == 1)

        // First change after idle flushes immediately on the next frame with zero timers armed.
        cell.stageTitle = "leading"
        #expect(frames.work.count == 1, "first change after idle must schedule immediately")
        #expect(clock.sleeperCount == 0, "leading-edge flush must not arm a pace timer")
        _ = await nextScheduled.next()
        drainFrames()
        #expect(maps == 2)
        #expect(patches.map(\.title) == ["leading"])

        // Rapid burst within minFlushInterval schedules zero frame callbacks and arms one DemandTimer.
        for tick in 0..<20 {
            cell.stageTitle = "burst-\(tick)"
        }
        #expect(frames.work.isEmpty, "burst inside pace window must not wake display link")
        try await clock.waitForSleeper()
        #expect(clock.sleeperCount == 1)

        clock.advance(by: .milliseconds(99))
        await Task.yield()
        #expect(frames.work.isEmpty, "pace timer must not fire before minFlushInterval")

        clock.advance(by: .milliseconds(1))
        _ = await nextScheduled.next()
        #expect(frames.work.count == 1, "coalesced burst schedules one trailing frame flush")
        drainFrames()
        #expect(maps == 3, "20 rapid ticks coalesced into 1 map")
        #expect(patches.map(\.title) == ["leading", "burst-19"])
        #expect(clock.sleeperCount == 0, "idle feed leaves zero timers armed")

        // After quiet exceeds minFlushInterval, the next change is leading-edge immediate again.
        clock.advance(by: .milliseconds(100))
        cell.stageTitle = "after-quiet"
        #expect(frames.work.count == 1, "change after quiet must flush immediately")
        #expect(clock.sleeperCount == 0)
        drainFrames()
        #expect(patches.last?.title == "after-quiet")
    }

    @Test func resetAndParkCancelPendingPaceTimer() async throws {
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames(), clock = ManualClock(), cell = Cell("t0")
        let a = WorkspaceID("a"), b = WorkspaceID("b")
        let feed = SidebarRowFeed(schedule: { frames.work.append($0) }, keeps: { _ in true },
                                  minFlushInterval: .milliseconds(100), paceClock: clock)

        func show(_ id: WorkspaceID) {
            feed.beginPass(inputs: 0)
            let stub = feed.row(id, machine: .local) {
                SidebarWorkspace(id: id, machineID: .local, title: cell.stageTitle)
            }
            _ = feed.fill([SidebarSection(kind: .machine(Self.machine), nodes: [.workspace(stub)])])
        }

        show(a)
        cell.stageTitle = "t1"
        let pending3 = frames.work
        frames.work.removeAll()
        pending3.forEach { $0() } // leading flush

        // Trigger paced dirty state on `a`, then hide `a` (park it) before the pace timer fires.
        cell.stageTitle = "t2"
        try await clock.waitForSleeper()
        show(b) // parks `a` and drains dirty; pace timer cancels
        frames.work.removeAll()
        clock.advance(by: .milliseconds(200))
        for _ in 0..<4 { await Task.yield() }
        #expect(frames.work.isEmpty, "parking the only dirty row cancels the pace timer")

        // Trigger another paced dirty state on `b`, then reset.
        cell.stageTitle = "t3"
        let pending4 = frames.work
        frames.work.removeAll()
        pending4.forEach { $0() }
        cell.stageTitle = "t4"
        try await clock.waitForSleeper()
        feed.reset()
        clock.advance(by: .milliseconds(200))
        for _ in 0..<4 { await Task.yield() }
        #expect(frames.work.isEmpty, "reset cancels any pending pace timer")
    }
}
