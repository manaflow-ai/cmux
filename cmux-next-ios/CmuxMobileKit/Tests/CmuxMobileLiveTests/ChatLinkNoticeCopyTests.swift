import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-05, on an agent chat whose pill under the title read "reconnecting to the Mac":
/// "reconnecting to mac should start with capital R". The chat's catch-up read timed out, and the
/// chat said the link's lower-case status-line fragment on its own. It says the line instead,
/// with the chat's Mac: "Reconnecting to mini…".
///
/// It is the chat's failing read (``AgentChatStore/loadFailure``), which the source takes back
/// when a read catches up, not a refused send (`clientError`), which stays until dismissed.
@MainActor
@Suite struct ChatLinkNoticeCopyTests {
    /// acpmux's channel that answers the hello and the list, then fails the chat's attach with
    /// `code` (a timeout: the link's write of it ran out of time). The channel stays up.
    final class TimingOutChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private let code: String
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(code: String) {
            self.code = code
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) { continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)) }
            switch method {
            case "initialize": reply(#"{"protocolVersion":1}"#)
            case "_acpmux/watch":
                reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"claude","cwd":"/tmp/w","status":"idle"}]}"#)
            case "_acpmux/attach": throw LinkError(code: code, message: "write of _acpmux/attach timed out")
            default: reply("{}")
            }
        }

        func receive() async throws -> Data? { await iterator.next() }

        func close(code: String, reason: String) async { continuation.finish() }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "claude", agentName: "Claude",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    func open(failing code: String) async -> (AcpmuxHub, AgentChatStore) {
        let hub = AcpmuxHub()
        await hub.bind(TimingOutChannel(code: code))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        for _ in 0..<2000 where store.loadFailure == nil { await Task.yield() }
        return (hub, store)
    }

    @Test func aTimedOutCatchUpSaysItIsReconnectingToTheChatsMac() async {
        for code in ["timeout", "reply_timeout", "write_timeout"] {
            let (hub, store) = await open(failing: code)
            defer { withExtendedLifetime(hub) {} }
            #expect(store.loadFailure == "Reconnecting to mini…", "\(code)")
            #if os(iOS)
            #expect(store.pageNotice?.state.text == "Reconnecting to mini…", "the top toast says it")
            #endif
        }
    }

    @Test func anyLinkFailureTheChatSaysStartsWithACapital() async {
        for code in ["offline", "not_admitted", "eof", LinkError.tailscaleOffMac] {
            let (hub, store) = await open(failing: code)
            defer { withExtendedLifetime(hub) {} }
            let said = store.loadFailure ?? ""
            #expect(said.first?.isUppercase == true || said.hasPrefix("mini"), "\(code): \(said)")
            #expect(said == LinkError(code: code, message: "").displayLine(macName: "mini"), "\(code): \(said)")
        }
    }
}
