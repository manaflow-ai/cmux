import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextSidebar
import Foundation
import Testing

@MainActor
struct SidebarPriorityOpenedSessionsTests {
    private func lane(_ id: String, requiresOpen: Bool, state: String = "input") throws -> AgentActivityLane {
        try #require(AgentActivityLane.of(summary: [
            "sessionId": id,
            "workspaceId": "creation-time-binding",
            "lane": ["state": state, "requiresOpen": requiresOpen],
        ]))
    }

    @Test func unopenedChildrenStayHiddenUntilOpenedOrPinned() throws {
        let store = AgentLaneStore()
        store.lanes = ["personal": try lane("personal", requiresOpen: false),
                       "child": try lane("child", requiresOpen: true)]
        let marks = AgentPriorityMarks(defaults: nil)
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { _ in false }) { _, _ in }
        var opened = Set<String>()
        var shown = true
        let feed = SidebarPriorityFeed(settings: .init(enabled: { true }, shown: { shown }),
                                       hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {},
                                                    openedSessions: { opened }), chats: chats)
        #expect(feed.panel()?.entries.map(\.id) == ["personal"])
        #expect(chats.snapshot().lanes.count == 2, "visibility must not prune the underlying session or its marks")
        opened = ["child"]
        #expect(Set(feed.panel()?.entries.map(\.id) ?? []) == ["personal", "child"])
        opened = []
        #expect(feed.panel()?.entries.map(\.id) == ["personal"], "closing the tab hides its automatic row again")
        #expect(chats.togglePin("child"))
        #expect(Set(feed.panel()?.entries.map(\.id) ?? []) == ["personal", "child"], "explicit pins survive a closed tab")
        #expect(chats.togglePin("child"))
        shown = false
        #expect(feed.panel()?.entries.map(\.id) == ["personal"], "an unopened child must not light the Priority bell")
    }

    /// Leo, 2026-11-30: "why are there so many of these constantly getting added": running one-shots and
    /// agent-started chats are one "N running in background" row, never a row each.
    @Test func hiddenRunningChatsAreOneBackgroundCount() throws {
        let store = AgentLaneStore()
        store.lanes = ["personal": try lane("personal", requiresOpen: false),
                       "probe-1": try lane("probe-1", requiresOpen: true, state: "working"),
                       "probe-2": try lane("probe-2", requiresOpen: true, state: "working"),
                       "done": try lane("done", requiresOpen: true, state: "idle")]
        let marks = AgentPriorityMarks(defaults: nil)
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { _ in false }) { _, _ in }
        var opened = Set<String>()
        var shown = true
        let feed = SidebarPriorityFeed(settings: .init(enabled: { true }, shown: { shown }),
                                       hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {},
                                                    openedSessions: { opened }), chats: chats)
        #expect(feed.panel()?.entries.map(\.id) == ["personal"])
        #expect(feed.panel()?.background == 2, "only running hidden chats count; an idle one is not background work")
        opened = ["probe-1"]
        #expect(feed.panel()?.background == 1, "an opened chat is a row, not background")
        shown = false
        #expect(feed.panel()?.background == 0, "with the bell off nothing draws the row")
    }
}
