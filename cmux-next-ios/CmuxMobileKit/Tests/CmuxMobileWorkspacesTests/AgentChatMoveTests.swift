import CmuxMobileModel
import Foundation
import Testing
#if os(iOS)
@testable import CmuxMobileWorkspaces
#endif

/// Move to Cloud / Bring Back Local from the Chats list: the row says so the moment it is tapped,
/// a refusal clears it and is shown, a list that shows the move landed clears it.
@MainActor
struct AgentChatMoveTests {
    static func chat(_ id: String, movedTo: String? = nil, epoch: UInt64 = 0) -> AgentChatListing {
        AgentChatListing(id: id, title: id, harness: "claude", cwd: "/p", status: "idle", updatedAt: nil, archived: false,
                         movedTo: movedTo, moveEpoch: epoch)
    }

    @Test func moveFollowsThePlace() {
        #expect(AgentChatMove.offered(for: Self.chat("a")) == .toCloud)
        #expect(AgentChatMove.offered(for: Self.chat("a", movedTo: "cloud-vm", epoch: 1)) == .toLocal)
        #expect(AgentChatMove.toCloud.title == "Move to Cloud" && AgentChatMove.toCloud.systemImage == "icloud.and.arrow.up")
        #expect(AgentChatMove.toLocal.title == "Bring Back Local" && AgentChatMove.toLocal.systemImage == "icloud.and.arrow.down")
    }

    @Test func movesClearOnAHigherEpochAChangedPlaceOrTheCeiling() {
        let start = ContinuousClock.now
        var moves = AgentChatMoves()
        let began = [
            moves.begin(Self.chat("a"), .toCloud, at: start),
            moves.begin(Self.chat("a"), .toCloud, at: start),
            moves.begin(Self.chat("b", movedTo: "vm", epoch: 2), .toLocal, at: start),
            moves.begin(Self.chat("c"), .toCloud, at: start),
        ]
        #expect(began == [true, false, true, true])
        moves.settle([Self.chat("a"), Self.chat("b", movedTo: "vm", epoch: 2)], at: start + .seconds(10))
        #expect(moves["a"] == .toCloud && moves["b"] == .toLocal)
        moves.settle([Self.chat("a", epoch: 1), Self.chat("b", epoch: 2)], at: start + .seconds(20))
        #expect(moves["a"] == nil && moves["b"] == nil && moves["c"] == .toCloud)
        moves.settle([], at: start + AgentChatMove.ceiling)
        #expect(moves.isEmpty)
    }

    #if os(iOS)
    final class MoveBackend: AgentChatsBackend {
        var page = AgentChatPage(chats: [], nextCursor: nil)
        var canMove = true
        var refusal: (any Error)?
        var moved: [String] = []
        /// Holds the move until the test lets it go.
        var gate: CheckedContinuation<Void, Never>?
        var holds = false
        func canListAgentChats(on macID: String) -> Bool { true }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage { page }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw WorkspaceCreationError("no") }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing { chat }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
        func canMoveAgentChats(on macID: String) -> Bool { canMove }
        func moveAgentChat(_ chat: AgentChatListing, toCloud: Bool, on macID: String) async throws {
            moved.append("\(chat.id):\(toCloud ? "cloud" : "local")")
            if holds { await withCheckedContinuation { gate = $0 } }
            if let refusal { throw refusal }
        }
    }

    func model(_ backend: MoveBackend) async -> AgentChatsModel {
        let model = AgentChatsModel(macID: "mac-1", backend: backend, memory: AgentChatsMemory())
        // No rechecks in these tests: the reload after the start answer is what they read.
        model.pause = { _ in throw CancellationError() }
        await model.load()
        return model
    }

    @Test func aTapShowsMovingBeforeAnythingIsSent() async throws {
        let backend = MoveBackend()
        backend.holds = true
        backend.page = AgentChatPage(chats: [Self.chat("a")], nextCursor: nil)
        let model = await model(backend)
        let task = try #require(model.move(Self.chat("a")))
        // Set in the tap's own turn, before the request runs.
        #expect(model.moving("a") == .toCloud)
        #expect(backend.moved.isEmpty)
        // A second tap starts nothing.
        #expect(model.move(Self.chat("a")) == nil)
        for _ in 0..<1000 where backend.gate == nil { await Task.yield() }
        try #require(backend.gate).resume()
        await task.value
        // Started, not landed yet: still moving.
        #expect(model.moving("a") == .toCloud)
        #expect(backend.moved.count == 1 && backend.moved == ["a:cloud"])
    }

    @Test func aRefusalClearsItAndIsShown() async throws {
        let backend = MoveBackend()
        backend.refusal = WorkspaceCreationError("Update cmux on your Mac to move chats from iPhone.", isForPerson: true)
        backend.page = AgentChatPage(chats: [Self.chat("a")], nextCursor: nil)
        let model = await model(backend)
        await model.move(Self.chat("a"))?.value
        #expect(model.moving("a") == nil)
        #expect(model.failure == "Update cmux on your Mac to move chats from iPhone.")
    }

    @Test func aHigherEpochInTheListClearsIt() async throws {
        let backend = MoveBackend()
        backend.page = AgentChatPage(chats: [Self.chat("b", movedTo: "vm", epoch: 1)], nextCursor: nil)
        let model = await model(backend)
        let chat = model.chats[0]
        let task = try #require(model.move(chat))
        #expect(model.moving("b") == .toLocal)
        // The Mac brought it back by the time the list is read again.
        backend.page = AgentChatPage(chats: [Self.chat("b", epoch: 2)], nextCursor: nil)
        await task.value
        #expect(model.moving("b") == nil)
        #expect(backend.moved.count == 1 && backend.moved == ["b:local"])
        #expect(!model.chats[0].isOnCloud)
    }

    @Test func noMoveWhenTheMacCannot() async {
        let backend = MoveBackend()
        backend.canMove = false
        backend.page = AgentChatPage(chats: [Self.chat("a")], nextCursor: nil)
        let model = await model(backend)
        #expect(!model.canMove)
        #expect(model.move(Self.chat("a")) == nil)
        #expect(model.moving("a") == nil)
        #expect(backend.moved.isEmpty)
    }
    #endif
}
