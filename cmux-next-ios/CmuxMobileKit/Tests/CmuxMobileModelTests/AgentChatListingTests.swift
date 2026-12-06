import Foundation
import Testing
@testable import CmuxMobileModel

/// The Chats list's filter: the Mac's lists hide archived chats, the Archived scope shows only
/// them, and a search matches title, folder, agent and last prompt (every word).
@Suite struct AgentChatListingTests {
    static let chats = [
        AgentChatListing(id: "a", title: "Fix the build", harness: "claude", cwd: "/Users/me/src/app", status: "running",
                         updatedAt: nil, archived: false),
        AgentChatListing(id: "b", title: nil, harness: "codex", cwd: "/Users/me/src/web", status: "idle",
                         updatedAt: nil, archived: false, lastPrompt: "Café menu"),
        AgentChatListing(id: "c", title: "Old work", harness: "claude", cwd: "/Users/me/src/app", status: "closed",
                         updatedAt: nil, archived: true),
    ]

    @Test func scopesSplitArchivedChats() {
        #expect(AgentChatListing.filter(Self.chats, scope: .chats, query: "").map(\.id) == ["a", "b"])
        #expect(AgentChatListing.filter(Self.chats, scope: .archived, query: "").map(\.id) == ["c"])
    }

    @Test func searchMatchesTitleFolderAgentAndPromptByEveryWord() {
        #expect(AgentChatListing.filter(Self.chats, scope: .chats, query: "BUILD").map(\.id) == ["a"])
        #expect(AgentChatListing.filter(Self.chats, scope: .chats, query: "web").map(\.id) == ["b"])
        #expect(AgentChatListing.filter(Self.chats, scope: .chats, query: "codex cafe").map(\.id) == ["b"])
        #expect(AgentChatListing.filter(Self.chats, scope: .chats, query: "codex build").isEmpty)
        #expect(AgentChatListing.filter(Self.chats, scope: .archived, query: "app").map(\.id) == ["c"])
    }

    @Test func anUntitledChatReadsAsTheMacSaysIt() {
        #expect(AgentChatListing(id: "x", title: "  ", harness: "claude", cwd: "/", status: "idle", updatedAt: nil, archived: false)
            .displayTitle == "New chat")
    }

    @Test func scopesSeparateActiveSnoozedDoneAndArchivedChats() {
        let now = Date()
        let items = [
            AgentChatListing(id: "active", title: "Active", harness: "claude", cwd: "/a", status: "idle", updatedAt: nil, archived: false),
            AgentChatListing(id: "snz-timed", title: "Snoozed 1h", harness: "claude", cwd: "/a", status: "idle", updatedAt: nil, archived: false,
                             snoozedUntil: now.addingTimeInterval(3600)),
            AgentChatListing(id: "snz-needed", title: "Snoozed needed", harness: "claude", cwd: "/a", status: "running", updatedAt: nil, archived: false,
                             snoozedUntilNeeded: true),
            AgentChatListing(id: "done", title: "Merged PR", harness: "codex", cwd: "/a", status: "idle", updatedAt: nil, archived: true,
                             settledReason: "merged"),
            AgentChatListing(id: "archived", title: "Archived", harness: "codex", cwd: "/a", status: "closed", updatedAt: nil, archived: true),
        ]
        #expect(AgentChatListing.filter(items, scope: .chats, query: "", now: now).map(\.id) == ["active"])
        #expect(AgentChatListing.filter(items, scope: .snoozed, query: "", now: now).map(\.id) == ["snz-timed", "snz-needed"])
        #expect(AgentChatListing.filter(items, scope: .done, query: "", now: now).map(\.id) == ["done"])
        #expect(AgentChatListing.filter(items, scope: .archived, query: "", now: now).map(\.id) == ["archived"])
    }
}
