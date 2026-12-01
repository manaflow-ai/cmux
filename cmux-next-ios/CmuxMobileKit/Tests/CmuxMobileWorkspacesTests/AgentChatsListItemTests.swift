#if os(iOS)
import CmuxMobileModel
@testable import CmuxMobileWorkspaces
import Testing

/// The Agent Chats list's row values (``AgentChatsList/items(_:busyID:)``): a row's value changes with
/// its own work only. Every row carried `locked: busyID != nil`, so each tap or archive changed every
/// row's value: the list reconfigured every visible row and dropped every cached height, twice per
/// action (review r3 of #45778, finding L6). The lock is read from the model inside the row instead.
@MainActor
@Suite struct AgentChatsListItemTests {
    private func chat(_ id: String) -> AgentChatListing {
        AgentChatListing(id: id, title: id, harness: "claude", cwd: "/p", status: "idle", updatedAt: nil, archived: false)
    }

    @Test func anotherRowsWorkLeavesARowsValueAlone() {
        let chats = ["a", "b", "c"].map(chat)
        let idle = AgentChatsList.items(chats, busyID: nil)
        let opening = AgentChatsList.items(chats, busyID: "b")
        #expect(idle[0] == opening[0])
        #expect(idle[2] == opening[2])
        #expect(idle[1] != opening[1])
        #expect(opening[1].busy)
    }
}
#endif
