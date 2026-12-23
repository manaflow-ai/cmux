#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalListCore
@testable import CmuxNextSidebar
import Testing

/// The bench record carries the main thread's whole time over a phase and its frames over 16 ms, beside the
/// percentiles: a change done in one heavy frame and the same work spread over two have different p95s and the same
/// total (n5000 pin, r17 on cmux19: Metal CPU p95 42 ms against 32, with fewer frames over 16 ms and a lower p99).
@MainActor
struct ListBenchFramesSummaryTests {
    @Test func aRecordCarriesTheMainThreadsTotalAndItsHeavyFrames() {
        var summary = ListBenchFrames.Summary()
        summary.cpuTotalMs = 412.5
        summary.cpuOver16 = 7
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n5000", appearance: "light", phase: "pin")
        record.take(summary)
        #expect(record.counters["mainCpuTotalMs"] == 412.5)
        #expect(record.counters["mainCpuOver16"] == 7)
    }

    /// Each timed action's frame and the frames after it, averaged over the actions: one heavy frame per action reads
    /// as a high offset 0 and a quiet offset 1; the same work spread over two frames reads as two moderate ones.
    @Test func aRecordCarriesTheFramesAfterEachAction() {
        // Two actions, in frames 1 and 4: 30 then 10 ms after the first, 20 then 0 after the second; the first's
        // fourth frame is the second's own, and the second has no fourth frame.
        let cpu = [1.0, 30, 10, 2, 20, 0, 1]
        let after = ListBenchFrames.afterActions(cpu, [1, 4], frames: 4)
        #expect(after == [25, 5, 1.5, 20], "\(after)")
        #expect(ListBenchFrames.afterActions(cpu, [6], frames: 3) == [1, 0, 0], "an action at the end has no later frames")
        #expect(ListBenchFrames.afterActions(cpu, [], frames: 3).isEmpty)

        var summary = ListBenchFrames.Summary()
        summary.actionCpu = after
        summary.actionCpuMax = 30
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n5000", appearance: "light", phase: "pin")
        record.take(summary)
        #expect(record.counters["actionCpu0"] == 25)
        #expect(record.counters["actionCpu1"] == 5)
        #expect(record.counters["actionCpu3"] == 20)
        #expect(record.counters["actionCpuMax"] == 30)
        var none = ListBenchRecord(platform: "mac", renderer: "old", fixture: "n50", appearance: "dark", phase: "fling")
        none.take(ListBenchFrames.Summary())
        #expect(none.counters["actionCpu0"] == nil, "a phase with no timed actions writes no action frames")
    }

    /// Frame times come from what reached the screen, alike for both lists: a list of views shows at the refresh after
    /// each commit; a Metal list at each present. With frames drawn on a render thread, a fold on cmux23 (r19) showed
    /// no new frame for 450 to 490 ms while the main thread's ticks, which the bench timed, were on time.
    @Test func screenFramesComeFromCommitsAndPresents() {
        let r = 1.0 / 120
        // Views: a commit each refresh, one 30 ms late (it shows at the fourth refresh after its tick).
        let views = [0.001, r + 0.001, 2 * r + 0.030, 6 * r + 0.001].map { ListBenchFrames.Commit(time: $0, due: false, serial: 0) }
        let viewSlots = ListBenchFrames.screenSlots(commits: views, presents: [], grid: 0, refresh: r, until: 1)
        #expect(viewSlots == [1, 2, 6, 7], "\(viewSlots)")

        // Metal: the main thread's commits are on time, but a frame due at each one is presented at refreshes 1, 2,
        // then nothing until 60 (a stalled present): a 58-refresh gap, which the ticks never showed.
        let metal = (0..<60).map { ListBenchFrames.Commit(time: Double($0) * r + 0.001, due: true, serial: $0) }
        let presents = [ListPresentLog.Present(serial: 1, time: r, reported: true),
                        ListPresentLog.Present(serial: 2, time: 2 * r + 0.0005, reported: false),
                        ListPresentLog.Present(serial: 3, time: 60 * r + 0.002, reported: false)]
        let metalSlots = ListBenchFrames.screenSlots(commits: metal, presents: presents, grid: 0, refresh: r, until: 1)
        #expect(metalSlots == [1, 2, 60], "\(metalSlots)")
        let gaps = zip(metalSlots.dropFirst(), metalSlots).map { Double($0 - $1) * r * 1000 }
        let screen = ListBenchFrames.Intervals(gaps, refreshMs: r * 1000)
        #expect(screen.hitches == 1)
        #expect(screen.max > 480)

        // A commit with no frame due shows once its newest frame was presented, and never for a frame not presented.
        let idle = [ListBenchFrames.Commit(time: 3 * r + 0.001, due: false, serial: 7),
                    ListBenchFrames.Commit(time: 4 * r + 0.001, due: false, serial: 8)]
        let shown = ListBenchFrames.screenSlots(commits: idle, presents: [.init(serial: 7, time: 6 * r, reported: true)],
                                                grid: 0, refresh: r, until: 1)
        #expect(shown == [6], "\(shown)")
    }

    /// A Metal list whose frames go out in each commit's transaction shows them with the commit, as views do: present
    /// callbacks that come one or two refreshes late (a display that reports no present time) do not move them.
    /// Regression: r21 (66c1ef3f, cmux19) placed each frame at its callback, two commits' frames shared a refresh, and
    /// the n5000 over-list fling read p95 16.7 ms against the views' 8.3.
    @Test func aFramePresentedWithItsCommitShowsWithTheCommit() {
        let r = 1.0 / 120
        let commits = (1...20).map { ListBenchFrames.Commit(time: Double($0) * r + 0.001, due: false, serial: $0, withTransaction: true) }
        let late = (1...20).map { ListPresentLog.Present(serial: $0, time: Double($0 + 1 + ($0 % 2 == 0 ? 2 : 1)) * r + 0.0005, reported: false) }
        let slots = ListBenchFrames.screenSlots(commits: commits, presents: late, grid: 0, refresh: r, until: 1)
        #expect(slots == Array(2...21), "\(slots)")
        let gaps = zip(slots.dropFirst(), slots).map { Double($0 - $1) * r * 1000 }
        #expect(ListBenchFrames.Intervals(gaps, refreshMs: r * 1000).p95 < r * 1000 + 0.01)

        // The same callbacks placing the frames, as before: two frames on one refresh, a refresh with none.
        let placed = commits.map { ListBenchFrames.Commit(time: $0.time, due: false, serial: $0.serial) }
        let byCallback = ListBenchFrames.screenSlots(commits: placed, presents: late, grid: 0, refresh: r, until: 1)
        #expect(byCallback.count < slots.count, "\(byCallback)")

        // A frame the transaction lost (its frame still due at the commit) shows nothing; a display's own later present
        // time still places a frame.
        var lost = commits
        lost[4].due = true
        #expect(!ListBenchFrames.screenSlots(commits: lost, presents: late, grid: 0, refresh: r, until: 1).contains(6))
        let reported = [ListPresentLog.Present(serial: 3, time: 7 * r, reported: true)]
        let held = ListBenchFrames.screenSlots(commits: Array(commits[2...2]), presents: reported, grid: 0, refresh: r, until: 1)
        #expect(held == [7], "\(held)")
    }

    /// The screen's numbers are the record's frame numbers; the ticks' own stay beside them, with the screen checks and
    /// the CPU besides the main thread's.
    @Test func aRecordCarriesTheScreensFramesAndTheTicksApart() {
        var summary = ListBenchFrames.Summary()
        summary.p95 = 41.7
        summary.tick = ListBenchFrames.Intervals([8.3, 8.4, 8.3], refreshMs: 8.33)
        summary.screenSource = 2
        summary.doubledFrames = 3
        summary.viewLagFrames = 2
        summary.procCpuTotalMs = 900
        summary.renderFrames = 10
        summary.renderCpuTotalMs = 12
        summary.gpuFrames = 10
        summary.gpuTotalMs = 4
        summary.v1 = ListBenchFrames.Intervals([16.7, 16.6, 8.3], refreshMs: 8.33)
        summary.v1Lag = 5
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n50", appearance: "light", phase: "collapse")
        record.take(summary)
        #expect(record.p95 == 41.7)
        #expect(record.counters["tickP95"] == 8.4)
        #expect(record.counters["tickHitches"] == 0)
        #expect(record.counters["screenSource"] == 2)
        #expect(record.counters["doubledFrames"] == 3)
        #expect(record.counters["viewLagFrames"] == 2)
        #expect(record.counters["procCpuTotalMs"] == 900)
        #expect(record.counters["renderCpuTotalMs"] == 12)
        #expect(record.counters["gpuTotalMs"] == 4)
        #expect(record.counters["v1P95"] == 16.7, "r21's meter's numbers ride beside the screen's")
        #expect(record.counters["v1LagFrames"] == 5)
        var views = ListBenchRecord(platform: "mac", renderer: "old", fixture: "n50", appearance: "light", phase: "collapse")
        views.take(ListBenchFrames.Summary())
        #expect(views.counters["gpuTotalMs"] == nil, "a list of views has no GPU time of its own to report")
    }
}
#endif
