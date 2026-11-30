@testable import CmuxNextSignposts
import Testing

/// The pass tally counts each committed interval once with its length, leaves out a missed commit and a
/// nested-loop end, and a drain starts each name's longest interval over. Each test uses its own tally.
struct SignpostTallyTests {
    private let mirror = SignpostMetricKitMirror()
    private var tally: SignpostTally { mirror.tally }
    private var stall: Signposter { Signposter(category: .stall, mirror: mirror) }

    @Test func recordAddsCountTotalAndMax() {
        tally.record(.stallSidebarRows, beganNanos: 1_000, endedNanos: 4_000)
        tally.record(.stallSidebarRows, beganNanos: 10_000, endedNanos: 11_000)
        #expect(tally.snapshot()[.stallSidebarRows] == SignpostTally.Entry(count: 2, totalNanos: 4_000, maxNanos: 3_000))
        #expect(tally.snapshot()[.actionPerform] == nil)
    }

    @Test func drainKeepsCountsAndStartsMaxOver() {
        tally.record(.stallSidebarRows, beganNanos: 0 + 1, endedNanos: 5_001)
        #expect(tally.drainMax()[.stallSidebarRows]?.maxNanos == 5_000)
        #expect(tally.snapshot()[.stallSidebarRows] == SignpostTally.Entry(count: 1, totalNanos: 5_000, maxNanos: 0))
    }

    @Test func signposterEndsCountCommittedOnly() {
        let rows = stall.begin(.stallSidebarRows, "kind=reload")
        stall.end(.stallSidebarRows, rows)
        let missed = stall.begin(.stallSidebarRows, "kind=patch")
        stall.end(.stallSidebarRows, missed, .missed)
        let nested = stall.begin(.stallSidebarRows, "kind=patch")
        stall.endSpanningNestedLoop(.stallSidebarRows, nested)
        #expect(tally.snapshot()[.stallSidebarRows]?.count == 1)
    }
}
