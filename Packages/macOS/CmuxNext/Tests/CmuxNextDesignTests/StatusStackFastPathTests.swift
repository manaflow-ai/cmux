import CmuxNextDesignTokens
import Testing

struct StatusStackFastPathTests {
    @Test func resolveFastPathsEmptySingleTwoAndMultiReportOrdering() {
        #expect(StatusStack.resolve([]) == .idle)
        #expect(StatusStack.resolve([StatusReport(id: "idle", source: .command, state: .idle)]) == .idle)

        // Single visible report skips sorting and honors style only when source is in honoring.
        let one = StatusReport(id: "r1", source: .agent, state: .working, style: .braille, updatedAtMs: 100)
        let s1 = StatusStack.resolve([StatusReport(id: "r0", source: .command, state: .idle), one])
        #expect(s1.state == .working)
        #expect(s1.style == .braille)
        #expect(s1.reports == [one])

        let s1Unhonored = StatusStack.resolve([one], honoring: [.explicit])
        #expect(s1Unhonored.style == nil)

        // Two visible reports order cleanly without generic sort.
        let low = StatusReport(id: "low", source: .command, state: .success, updatedAtMs: 200)
        let high = StatusReport(id: "high", source: .agent, state: .error, updatedAtMs: 100)
        let s2 = StatusStack.resolve([low, high])
        #expect(s2.state == .error)
        #expect(s2.reports == [high, low])

        // Three+ visible reports sort by state rank, progress, source rank, timestamp, and id.
        let busyProgress = StatusReport(id: "bp", source: .terminalProgress, state: .busy(progress: 0.5), updatedAtMs: 50)
        let busyIndet = StatusReport(id: "bi", source: .explicit, state: .busy, updatedAtMs: 999)
        let waiting = StatusReport(id: "w", source: .agent, state: .waiting, updatedAtMs: 10)
        let s3 = StatusStack.resolve([busyIndet, low, waiting, busyProgress])
        #expect(s3.reports.map(\.id) == ["w", "bp", "bi", "low"])
    }
}
