import CmuxNextCompat
@testable import CmuxNextSignposts
import Testing

/// The in-process tally (`perf.record`) sums the intervals the app really emits while a window is on,
/// nothing while off, keeps main-thread tasks per owner, and leaves idle time (a missed commit, a nested
/// run loop) out. Each test makes its own tally and clock, never ``SignpostTally/shared``.
struct SignpostTallyTests {
    /// A clock tests step by hand.
    private final class Clock: Sendable {
        let now = Atomic<UInt64>(1_000)
        func advance(_ nanos: UInt64) { _ = now.add(nanos, ordering: .relaxed) }
    }

    private let clock = Clock()
    private var tally: SignpostTally { SignpostTally(clock: { [clock] in clock.now.load(ordering: .relaxed) }) }

    private func signposter(_ category: SignpostCategory, _ tally: SignpostTally) -> Signposter {
        Signposter(category: category, mirror: SignpostMetricKitMirror(), tally: tally)
    }

    @Test func offSumsNothing() {
        let tally = tally
        let stall = signposter(.stall, tally)
        let interval = stall.begin(.stallSidebarRows, "kind=reload")
        #expect(!interval.isTallied)
        clock.advance(5_000_000)
        stall.end(.stallSidebarRows, interval)
        #expect(tally.snapshot().entries.isEmpty)
        #expect(tally.snapshot().windowNanos == 0)
    }

    @Test func onSumsEachNameWithItsShareOfTheWindow() throws {
        let tally = tally
        let stall = signposter(.stall, tally)
        tally.start()
        for nanos: UInt64 in [2_000_000, 6_000_000] {
            let rows = stall.begin(.stallSidebarRows, "kind=patch")
            #expect(rows.isTallied)
            clock.advance(nanos)
            stall.end(.stallSidebarRows, rows)
        }
        clock.advance(12_000_000)
        let snapshot = tally.stop()
        #expect(!snapshot.recording)
        #expect(snapshot.windowNanos == 20_000_000)
        let rows = try #require(snapshot.entries.first { $0.key == "stall.sidebar_rows" })
        #expect(rows.entry == SignpostTally.Entry(count: 2, totalNanos: 8_000_000, maxNanos: 6_000_000))
        // Stopped: later intervals are not summed and the window stays put.
        let late = stall.begin(.stallSidebarRows)
        clock.advance(1_000_000)
        stall.end(.stallSidebarRows, late)
        #expect(tally.snapshot() == snapshot)
    }

    @Test func mainThreadTasksAreKeptPerOwnerLargestFirst() {
        let tally = tally
        let stall = signposter(.stall, tally)
        tally.start()
        let small = stall.begin(.stallMainTask, taskClass: "frame", owner: "Terminal.frames")
        clock.advance(1_000_000)
        stall.end(.stallMainTask, small)
        let big = stall.begin(.stallMainTask, taskClass: "visible", owner: "Sidebar.rows")
        clock.advance(9_000_000)
        stall.end(.stallMainTask, big)
        #expect(tally.snapshot().entries.map(\.key) == ["stall.main_task owner=Sidebar.rows", "stall.main_task owner=Terminal.frames"])
    }

    @Test func idleTimeAndIntervalsFromBeforeTheWindowAreLeftOut() {
        let tally = tally
        let action = signposter(.action, tally)
        tally.start()
        let missed = action.begin(.actionCommit, "id=x")
        clock.advance(50_000_000)
        action.end(.actionCommit, missed, .missed)
        let nested = action.begin(.actionPerform, "id=menu")
        clock.advance(50_000_000)
        action.endSpanningNestedLoop(.actionPerform, nested)
        let before = action.begin(.actionPerform, "id=old")
        clock.advance(1)
        tally.start() // a new window: the open interval began in the old one
        action.end(.actionPerform, before)
        #expect(tally.snapshot().entries.isEmpty)
    }
}
