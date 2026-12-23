@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct SubagentTabTitlesBoundTests {
    @Test func metadataEvictsOldestUnboundEntriesWhilePreservingLiveBoundTabs() {
        let titles = SubagentTabTitles()
        titles.name("agent-live", of: "session-1", title: "Pinned Live", tone: 2, mark: "claude")
        titles.bind("agent-live", of: "session-1", toTab: "tab-live")

        let total = SubagentTabTitles.maxMetadataEntries + 64
        for i in 0..<total {
            titles.name("agent-\(i)", of: "session-1", title: "Task \(i)", tone: i % 5, mark: "claude")
        }
        // Live bound tab metadata is never evicted.
        #expect(titles.tone(of: "agent-live", of: "session-1") == 2)
        // Oldest unbound entries past maxMetadataEntries were evicted.
        #expect(titles.tone(of: "agent-0", of: "session-1") == nil)
        #expect(titles.tone(of: "agent-62", of: "session-1") == nil)
        // Recent entries remain available for binding.
        #expect(titles.tone(of: "agent-\(total - 1)", of: "session-1") == (total - 1) % 5)
        titles.bind("agent-\(total - 1)", of: "session-1", toTab: "tab-latest")
        #expect(titles.title(ofTab: "tab-latest") == "Task \(total - 1)")
    }
}
