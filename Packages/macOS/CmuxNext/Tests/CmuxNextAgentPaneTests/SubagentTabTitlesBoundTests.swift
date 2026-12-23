@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct SubagentTabTitlesBoundTests {
    @Test func metadataEvictsOldestUnboundEntriesWhilePreservingLiveAndSwitchedTabs() {
        let titles = SubagentTabTitles()
        titles.name("agent-live", of: "session-1", title: "Pinned Live", tone: 2, mark: "claude")
        titles.name("agent-switched", of: "session-1", title: "Switched Subagent", tone: 4, mark: "codex")
        titles.bind("agent-live", of: "session-1", toTab: "tab-live")
        // Switch tab-live from agent-live to agent-switched.
        titles.show("Switched Subagent", inTab: "tab-live", tone: 4, mark: "codex", shown: ("session-1", "agent-switched"))

        let total = SubagentTabTitles.maxMetadataEntries + 64
        for i in 0..<total {
            titles.name("agent-\(i)", of: "session-1", title: "Task \(i)", tone: i % 5, mark: "claude")
        }
        // Currently shown switched subagent metadata is never evicted; replaced old key can evict.
        #expect(titles.tone(of: "agent-switched", of: "session-1") == 4)
        #expect(titles.tone(of: "agent-live", of: "session-1") == nil)
        // Oldest unbound entries past maxMetadataEntries were evicted.
        #expect(titles.tone(of: "agent-0", of: "session-1") == nil)
        // Recent entries remain available for binding.
        #expect(titles.tone(of: "agent-\(total - 1)", of: "session-1") == (total - 1) % 5)
        titles.bind("agent-\(total - 1)", of: "session-1", toTab: "tab-latest")
        #expect(titles.title(ofTab: "tab-latest") == "Task \(total - 1)")
    }
}
