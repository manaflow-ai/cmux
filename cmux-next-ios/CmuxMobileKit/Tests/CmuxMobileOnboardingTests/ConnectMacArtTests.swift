#if os(iOS)
import Testing
@testable import CmuxMobileOnboarding

/// Connect your Mac's picture, the field of cells (Aziz 2026-12-14): the prompt is the cmux
/// chevron, it lights along its stroke within the ready moment, and the wait's scan fits its cycle.
@Suite struct ConnectMacArtTests {
    @Test func thePromptIsTheChevronTwoCellsWide() {
        let rows = Dictionary(grouping: ConnectMacArt.prompt, by: \.row)
        #expect(rows.count == 11)
        for (row, cells) in rows {
            let cols = cells.map(\.col).sorted()
            let point = 5 - abs(row - 1 - 5) // widest at the middle row
            #expect(cols == [6 + point, 7 + point], "row \(row)")
        }
        // Every cell inside the field, and the cursor clear of the chevron.
        let all = ConnectMacArt.prompt + ConnectMacArt.cursor
        #expect(all.allSatisfy { (0..<ConnectMacArt.cols).contains($0.col) && (0..<ConnectMacArt.rows).contains($0.row) })
        #expect(Set(all.map { $0.col * 100 + $0.row }).count == all.count)
    }

    @Test func thePromptLightsAlongItsStrokeWithinTheMoment() {
        let n = ConnectMacArt.prompt.count
        #expect((0..<n).allSatisfy { ConnectMacArt.promptLight($0, ready: nil) == 0 }, "dark while waiting")
        #expect((0..<n).allSatisfy { ConnectMacArt.promptLight($0, ready: .infinity) == 1 }, "lit when settled")
        #expect((0..<n).allSatisfy { ConnectMacArt.promptLight($0, ready: ConnectMacArt.readyDuration) == 1 },
                "every cell lit before the clock stops")
        // Along the stroke: halfway through, the first cell is lit and the last is not.
        #expect(ConnectMacArt.promptLight(0, ready: 0.6) == 1)
        #expect(ConnectMacArt.promptLight(n - 1, ready: 0.6) == 0)
        for i in 1..<n { #expect(ConnectMacArt.promptStart(i) > ConnectMacArt.promptStart(i - 1)) }
    }

    @Test func theScanFitsItsCycle() {
        #expect(ConnectMacArt.pulseDuration < ConnectMacArt.waitPeriod)
        #expect(ConnectMacArt.readyDuration < 2)
    }
}
#endif
