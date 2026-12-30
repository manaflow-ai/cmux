@testable import CmuxNextTerminal
import Testing

@Suite struct TerminalLinkFilterEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentLinkAnswersAndClearsOnCheckChange() {
        let filter = TerminalLinkFilter(capacity: 2)
        filter.setCheck { _, _ in true }

        let now = ContinuousClock.now
        filter.recordAnswer(true, for: "/tmp/a", at: now)
        filter.recordAnswer(true, for: "/tmp/b", at: now)
        #expect(filter.answerCount == 2)

        // Inserting a 3rd answer evicts only "/tmp/a", keeping "/tmp/b" fresh.
        filter.recordAnswer(true, for: "/tmp/c", at: now)
        #expect(filter.answerCount == 2)
        #expect(filter.isLink("/tmp/b") == true)
        #expect(filter.isLink("/tmp/c") == true)

        // Updating an existing key does not grow capacity or evict "/tmp/b".
        filter.recordAnswer(true, for: "/tmp/c", at: now)
        #expect(filter.answerCount == 2)
        #expect(filter.isLink("/tmp/b") == true)

        // Replacing check clears both answers and eviction order.
        filter.setCheck(nil)
        #expect(filter.answerCount == 0)
    }
}
