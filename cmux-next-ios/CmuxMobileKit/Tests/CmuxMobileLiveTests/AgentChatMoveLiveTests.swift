import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Move to Cloud / Bring Back Local from the phone at the backend's boundary: the listing's place
/// and move count from acpmux, the hostd capability that offers it, and the `chat-move` channel's
/// start answer and refusals.
@MainActor
@Suite struct AgentChatMoveLiveTests {
    /// A channel that yields `frames`, then closes with `closedBy`.
    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private let lock = NSLock()
        private var frames: [Data]
        let closedBy: LinkError?
        private(set) var closes: [String] = []
        init(_ frames: [Data], closedBy: LinkError?) {
            self.frames = frames
            self.closedBy = closedBy
        }
        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? {
            lock.withLock { frames.isEmpty ? nil : frames.removeFirst() }
        }
        func close(code: String, reason: String) async { lock.withLock { closes.append(code) } }
    }

    static func row(_ extra: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(#"{"sessionId":"s1","harness":"claude","cwd":"/p","status":"idle"\#(extra)}"#.utf8))
    }

    @Test func listingReadsMovedToAndMoveEpoch() throws {
        let moved = try #require(LiveWorkspaceCreationBackend.listing(try Self.row(#","moveEpoch":3,"movedTo":{"host":"cloud-vm","sessionId":"s1"}"#)))
        #expect(moved.movedTo == "cloud-vm")
        #expect(moved.moveEpoch == 3)
        #expect(moved.isOnCloud)
        // Brought back: a higher epoch, no place.
        let back = try #require(LiveWorkspaceCreationBackend.listing(try Self.row(#","moveEpoch":4"#)))
        #expect(back.movedTo == nil && back.moveEpoch == 4 && !back.isOnCloud)
        // An empty host is this Mac; an older acpmux says neither.
        let empty = try #require(LiveWorkspaceCreationBackend.listing(try Self.row(#","movedTo":{"host":""}"#)))
        #expect(!empty.isOnCloud && empty.moveEpoch == 0)
        let session = try #require(AcpmuxSession(try Self.row(#","moveEpoch":2,"movedTo":{"host":"cloud-vm"}"#)))
        #expect(session.movedTo == "cloud-vm" && session.moveEpoch == 2)
    }

    @Test func movesOnlyOnAMacThatSaysChatMove() {
        #expect(LiveWorkspaceCreationBackend.movesChats(["removal-v1", "chat-move-v1"]))
        #expect(!LiveWorkspaceCreationBackend.movesChats(["removal-v1", "browser-stream-v1"]))
        #expect(!LiveWorkspaceCreationBackend.movesChats(nil))
        let chat = AgentChatListing(id: "s1", title: nil, harness: "claude", cwd: "/p", status: "idle", updatedAt: nil, archived: false)
        #expect(LiveWorkspaceCreationBackend.chatMoveArgs(chat, toCloud: true) == ["session": "s1", "to": "cloud"])
        #expect(LiveWorkspaceCreationBackend.chatMoveArgs(chat, toCloud: false) == ["session": "s1", "to": "local"])
    }

    @Test func startedAnswerReturns() async throws {
        let channel = Channel([Data(#"{"state":"started","to":"cloud"}"#.utf8)], closedBy: LinkError(code: "eof", message: ""))
        try await LiveWorkspaceCreationBackend.readChatMoveStart(channel)
    }

    @Test func refusalShowsTheMacsReason() async {
        let channel = Channel([], closedBy: LinkError(code: "refused", message: "This chat is busy. Try when its turn ends."))
        await #expect(throws: WorkspaceCreationError("This chat is busy. Try when its turn ends.", isForPerson: true)) {
            try await LiveWorkspaceCreationBackend.readChatMoveStart(channel)
        }
    }

    @Test func anOlderMacSaysToUpdate() async {
        let channel = Channel([], closedBy: LinkError(code: "unknown_service", message: "unknown service chat-move"))
        await #expect(throws: WorkspaceCreationError(AgentChatMove.olderMac, isForPerson: true)) {
            try await LiveWorkspaceCreationBackend.readChatMoveStart(channel)
        }
        let opened = LiveWorkspaceCreationBackend.chatMoveRefusal(LinkError(code: "unknown_service", message: "x"))
        #expect(opened as? WorkspaceCreationError == WorkspaceCreationError(AgentChatMove.olderMac, isForPerson: true))
    }

    @Test func closedWithoutAnswerFails() async {
        let channel = Channel([], closedBy: LinkError(code: "eof", message: ""))
        await #expect(throws: WorkspaceCreationError.self) {
            try await LiveWorkspaceCreationBackend.readChatMoveStart(channel)
        }
    }
}
