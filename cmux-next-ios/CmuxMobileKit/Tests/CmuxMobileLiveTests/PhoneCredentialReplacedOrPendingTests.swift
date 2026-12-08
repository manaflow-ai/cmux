import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Two of the Mac's refusals that say nothing about this iPhone's rights (T45):
/// - `device.replaced`: the channel presented a credential the Mac app replaced with a newer one,
///   as it does at each of its launches and reconnects. Never "This iPhone was removed…": the
///   channel comes back on the new credential, a read is asked again there, and what failed
///   meanwhile says the link's "Reconnecting to <Mac>…".
/// - `device.pending`: the Mac has not issued this iPhone its pairing record yet (the seconds after
///   pairing). A chat's start is asked again quietly; only a start still refused past the last
///   pause says the start's own refusal.
@MainActor
@Suite struct PhoneCredentialReplacedOrPendingTests {
    static let replaced = AcpmuxConnection.RPCError(
        code: -32003, message: "this phone's credential on this Mac was replaced by a newer one: connect again",
        reason: "device.replaced"
    )
    static let revoked = AcpmuxConnection.RPCError(
        code: -32003, message: "this phone was removed from this Mac: pair it again", reason: "device.revoked"
    )

    /// The daemon's answer to a start while this iPhone's pairing record isn't there yet.
    static let pending = Data(
        #"{"id":"1","ok":false,"error":"this phone's pairing on this Mac isn't ready yet: try again","error_code":"agent_session.not_trusted","data":{"reason":"device.pending","retryable":true}}"#.utf8
    )
    static let started = Data(#"{"id":"1","ok":true,"data":{"session":"s1"}}"#.utf8)

    /// A Mac's acpmux channel on a credential the Mac app replaced: it answers the bind and refuses
    /// every other request with `device.replaced`.
    final class ReplacedMac: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 7
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init() {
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
            case "_acpmux/watch": reply(#"{"sessions":[]}"#)
            default:
                continuation.yield(Data(
                    #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"this phone's credential on this Mac was replaced by a newer one: connect again","data":{"reason":"device.replaced"}}}"#.utf8
                ))
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    @Test func aReplacedCredentialNeverSaysThePhoneWasRemoved() {
        for mac in ["Studio Mac", nil] as [String?] {
            let said = AgentStartCopy.refusal("device.replaced", mac: mac)
            #expect(said == LinkError.reconnectingLine(macName: mac))
            #expect(said != AgentStartCopy.removed(mac))
            #expect(Self.replaced.shownMessage(mac: mac) == LinkError.reconnectingLine(macName: mac))
        }
        #expect(Self.replaced.errorDescription == LinkError.reconnectingLine())
        #expect(AcpmuxHub.isChannelFailure(Self.replaced))
        // A removal still says so, and is no channel failure: a fresh channel is refused the same.
        #expect(Self.revoked.shownMessage(mac: "Studio Mac") == AgentStartCopy.removed("Studio Mac"))
        #expect(Self.revoked.errorDescription == AgentStartCopy.removed(nil))
        #expect(!AcpmuxHub.isChannelFailure(Self.revoked))
    }

    /// A read on a channel whose credential the Mac app replaced: the hub recovers the channel and
    /// asks again on the new one, so the read answers instead of failing.
    @Test(.timeLimit(.minutes(1))) func aReadOnAReplacedCredentialIsAskedAgainOnAFreshChannel() async throws {
        let hub = AcpmuxHub()
        hub.steadyReads = true
        hub.readyGrace = .seconds(1)
        await hub.bind(ReplacedMac())
        var recovered = 0
        hub.onStall = { recovered += 1; await hub.bind(LinkSmoothnessBenchTests.BenchMac(.healthy)) }
        let reply = try await hub.request("_acpmux/sessions", .object([:]), timeout: .seconds(5))
        #expect(reply["sessions"]?.arrayValue?.count == 1)
        #expect(recovered == 1)
    }

    /// The Chats list on a replaced credential that has not come back yet says it is reconnecting
    /// and asks again, as for a link that dropped; never the Mac's English or removal copy.
    @Test func theChatsListOnAReplacedCredentialSaysItIsReconnecting() async throws {
        // The refusals suite's linked backend; the suite value holds the hub for the test.
        let refusals = AgentChatsRefusedForThisIPhoneTests()
        let (backend, _) = try await refusals.linked(
            AgentChatsRefusedForThisIPhoneTests.acpmux(
                refusing: ["_acpmux/sessions"], reason: "device.replaced",
                english: "this phone's credential on this Mac was replaced by a newer one: connect again"
            )
        )
        do {
            _ = try await backend.agentChats(on: "m", cursor: nil)
            Issue.record("the list answered on a refused credential")
        } catch {
            #expect(error is ConnectionInterrupted, "\(error)")
        }
    }

    /// A start the Mac refuses because this iPhone's pairing record isn't there yet is asked again
    /// quietly after each pause, and starts once the record is there.
    @Test func aPendingStartIsAskedAgainQuietlyAndStartsOnceTheRecordIsThere() async throws {
        var asked = 0
        var paused: [Duration] = []
        let reply = try await LiveWorkspaceCreationBackend.askedWhilePending(
            pauses: [.seconds(1), .seconds(2), .seconds(4)], sleep: { paused.append($0) }
        ) {
            asked += 1
            return asked < 3 ? Self.pending : Self.started
        }
        #expect(asked == 3)
        #expect(paused == [.seconds(1), .seconds(2)])
        #expect(try LiveWorkspaceCreationBackend.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil) == .bound(session: "s1"))
        // A start the Mac answers at once is asked once.
        asked = 0
        _ = try await LiveWorkspaceCreationBackend.askedWhilePending(pauses: [.seconds(1)], sleep: { _ in }) {
            asked += 1
            return Self.started
        }
        #expect(asked == 1)
    }

    /// Still refused past the last pause: the start's own refusal, never the Mac's English.
    @Test func aStartStillPendingPastTheLastPauseSaysTheStartsOwnRefusal() async throws {
        var asked = 0
        let reply = try await LiveWorkspaceCreationBackend.askedWhilePending(pauses: [.seconds(1), .seconds(2)], sleep: { _ in }) {
            asked += 1
            return Self.pending
        }
        #expect(asked == 3)
        do {
            _ = try LiveWorkspaceCreationBackend.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac")
            Issue.record("a start still pending started")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == "The Mac didn't start the chat")
            #expect(error.isForPerson)
        }
    }
}
