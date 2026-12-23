@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct SubagentTabTitlesBoundTests {
    @Test func metadataEvictsOldestEntriesPastCap() {
        let titles = SubagentTabTitles()
        let total = SubagentTabTitles.maxMetadataEntries + 64
        for i in 0..<total {
            titles.name("agent-\(i)", of: "session-1", title: "Task \(i)", tone: i % 6, mark: "claude")
        }
        // Oldest entries past maxMetadataEntries were evicted.
        #expect(titles.tone(of: "agent-0", of: "session-1") == nil)
        #expect(titles.tone(of: "agent-63", of: "session-1") == nil)
        // Recent entries remain available for binding.
        #expect(titles.tone(of: "agent-\(total - 1)", of: "session-1") == (total - 1) % 6)
        titles.bind("agent-\(total - 1)", of: "session-1", toTab: "tab-latest")
        #expect(titles.title(ofTab: "tab-latest") == "Task \(total - 1)")
    }
}
