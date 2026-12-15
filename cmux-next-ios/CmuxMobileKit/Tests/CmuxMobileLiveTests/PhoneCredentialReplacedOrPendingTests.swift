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
    /// every other request with `device.replaced` (or `reason`: `device.full_access_changed` for a
    /// channel whose Full access the person changed since it connected).
    final class ReplacedMac: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 7
        private let reason: String
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(reason: String = "device.replaced") {
            self.reason = reason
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
                    #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"connect again","data":{"reason":"\#(reason)"}}}"#.utf8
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

    /// A read on a channel whose Full access the person changed since it connected
    /// (`device.full_access_changed`): asked again on a fresh channel, served by the setting now,
    /// as for a replaced credential.
    @Test(.timeLimit(.minutes(1))) func aReadAfterTheFullAccessSwitchIsAskedAgainOnAFreshChannel() async throws {
        #expect(AcpmuxHub.isChannelFailure(AcpmuxConnection.RPCError(code: -32003, message: "connect again", reason: "device.full_access_changed")))
        let hub = AcpmuxHub()
        hub.steadyReads = true
        hub.readyGrace = .seconds(1)
        await hub.bind(ReplacedMac(reason: "device.full_access_changed"))
        var recovered = 0
        hub.onStall = { recovered += 1; await hub.bind(LinkSmoothnessBenchTests.BenchMac(.healthy)) }
        let reply = try await hub.request("_acpmux/sessions", .object([:]), timeout: .seconds(5))
        #expect(reply["sessions"]?.arrayValue?.count == 1)
        #expect(recovered == 1)
    }

    /// A Mac's acpmux that refuses this channel's prompts with `reason` (the channel's credential
    /// replaced, or its Full access changed) and answers the rest as ``ChatHeldPromptShownTests``'s.
    nonisolated static func refusingPrompts(_ reason: String) -> MockMacLink {
        MockMacLink { _, data in Self.refusingPromptsAnswer(reason, data) }
    }

    /// ``refusingPrompts(_:)``'s answer to `data`.
    nonisolated static func refusingPromptsAnswer(_ reason: String, _ data: Data) -> [Data] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String else { return [] }
        let id = object["id"].map { "\($0)" } ?? "null"
        func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
        switch method {
        case "initialize":
            return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"fullAccess":true}}}"#)]
        case "_acpmux/watch":
            return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
        case "_acpmux/attach":
            return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
        case "session/prompt":
            return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"connect again","data":{"reason":"\#(reason)"}}}"#.utf8)]
        default:
            return [reply("{}")]
        }
    }

    /// A message the Mac refuses because of the channel, not the message (a credential the Mac app
    /// replaced, a Full access the person changed): it ran nothing. The hub asks for a fresh
    /// channel, the message waits for it and goes there once, and the composer never shows an
    /// error or gets the draft back.
    @Test(.timeLimit(.minutes(1))) func aMessageRefusedForItsChannelGoesOnTheNextOne() async throws {
        for reason in ["device.replaced", "device.full_access_changed"] {
            let mac = ChatHeldPromptShownTests.Mac()
            let hub = AcpmuxHub()
            await hub.bind(try await Self.refusingPrompts(reason).openChannel(service: "acpmux", args: [:]))
            let healthy = ChatHeldPromptShownTests.link(mac)
            var recovered = 0
            hub.onStall = { recovered += 1; await hub.bind(try? await healthy.openChannel(service: "acpmux", args: [:])) }
            let source = hub.source(sessionID: "s1", summary: ChatHeldPromptShownTests.summary)
            let store = AgentChatStore(source: source)
            for _ in 0..<200 { await Task.yield() }
            store.send(prompt: "fix the build")
            // Awaits the Mac's record: a count of main-actor yields (4000) ran past the test's minute
            // when every kit suite shared the main thread, each yield waiting behind their work.
            try await waitUntil("\(reason): the Mac's record", within: .seconds(20)) { store.turns.first?.id == "t1" }
            #expect(mac.prompts.map(\.text) == ["fix the build"], "\(reason): sent once, on the next channel")
            #expect(store.turns.map(\.id) == ["t1"], "\(reason)")
            #expect(recovered == 1, "\(reason)")
            #expect(store.clientError == nil, "\(reason)")
            #expect(store.returnedDraft == nil, "\(reason)")
            withExtendedLifetime(hub) {}
        }
    }

    /// While the fresh channel comes, the message the Mac refused for its channel shows in the chat
    /// as its turn, its working row saying "Reconnecting to <Mac>…", with no error and no draft
    /// back; the Mac's record of it takes its place once it goes. Before, nothing showed it: it left
    /// the composer and the chat drew nothing until that record came.
    @Test(.timeLimit(.minutes(1))) func aMessageRefusedForItsChannelShowsReconnectingUntilTheNextOne() async throws {
        for reason in ["device.replaced", "device.full_access_changed"] {
            let mac = ChatHeldPromptShownTests.Mac()
            let hub = AcpmuxHub()
            await hub.bind(try await Self.refusingPrompts(reason).openChannel(service: "acpmux", args: [:]))
            let healthy = ChatHeldPromptShownTests.link(mac)
            // The fresh channel opens once the test has looked at the chat meanwhile.
            let (opened, open) = AsyncStream<Void>.makeStream()
            hub.onStall = {
                for await _ in opened { break }
                await hub.bind(try? await healthy.openChannel(service: "acpmux", args: [:]))
            }
            let source = hub.source(sessionID: "s1", summary: ChatHeldPromptShownTests.summary)
            let store = AgentChatStore(source: source)
            for _ in 0..<200 { await Task.yield() }
            store.send(prompt: "fix the build")
            try await waitUntil("\(reason): the refused message shown", within: .seconds(20)) {
                store.turns.first?.id.hasPrefix("held-") == true && store.startLabels[store.turns.first?.id ?? ""] != nil
            }
            let held = try #require(store.turns.first?.id)
            #expect(store.turns.map(\.prompt) == ["fix the build"], "\(reason)")
            #expect(store.startLabels[held] == "Reconnecting to mini…", "\(reason)")
            #expect(store.clientError == nil, "\(reason)")
            #expect(store.returnedDraft == nil, "\(reason)")
            #expect(mac.prompts.isEmpty, "\(reason): nothing went yet")

            open.yield()
            try await waitUntil("\(reason): the Mac's record", within: .seconds(20)) { store.turns.first?.id == "t1" }
            for _ in 0..<100 { await Task.yield() }
            #expect(mac.prompts.map(\.text) == ["fix the build"], "\(reason): sent once, on the next channel")
            #expect(store.turns.map(\.id) == ["t1"], "\(reason): the Mac's turn, never the shown one beside it")
            #expect(store.startLabels.isEmpty, "\(reason)")
            #expect(store.clientError == nil, "\(reason)")
            #expect(store.returnedDraft == nil, "\(reason)")
            #expect(source.shown.isEmpty, "\(reason)")
            #expect(!source.reconnectingRefused, "\(reason)")
            withExtendedLifetime(hub) {}
        }
    }

    /// A Full access the person changed since the channel connected (`device.full_access_changed`)
    /// is the channel's, not this iPhone's: what failed meanwhile says the link's "Reconnecting to
    /// <Mac>…", as a replaced credential does, never the Mac's English.
    @Test func aChangedFullAccessSaysItIsReconnecting() {
        let english = "this phone's access on this Mac changed: connect again"
        let refused = AcpmuxConnection.RPCError(code: -32003, message: english, reason: "device.full_access_changed")
        for mac in ["Studio Mac", nil] as [String?] {
            #expect(AgentStartCopy.refusal("device.full_access_changed", mac: mac) == LinkError.reconnectingLine(macName: mac))
            #expect(refused.shownMessage(mac: mac) == LinkError.reconnectingLine(macName: mac))
            #expect(AcpmuxSessionSource.message(refused, macName: mac) == LinkError.reconnectingLine(macName: mac))
        }
        #expect(refused.errorDescription == LinkError.reconnectingLine())
        #expect(refused.errorDescription?.contains(english) == false)
    }

    /// The clock a held message is aged on, moved on by the Mac at each refusal.
    final class RefusalClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        private var _refusals = 0
        var now: ContinuousClock.Instant { lock.withLock { instant } }
        var refusals: Int { lock.withLock { _refusals } }
        func refused(after step: Duration) {
            lock.withLock {
                instant += step
                _refusals += 1
            }
        }
    }

    /// A Mac that refuses every message's channel (its credential replaced again and again): each
    /// refusal is 400 ms after the one before, on the message's clock. The message's wait for a
    /// channel that takes it starts at the first refusal and never again, so it comes back once
    /// its window (1 s) has passed, after a few refusals, instead of going round for ever.
    @Test(.timeLimit(.minutes(1))) func refusalsThatRepeatEndWithinTheMessagesWindow() async throws {
        let clock = RefusalClock()
        let refusing = MockMacLink { _, data in
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["method"] as? String == "session/prompt" {
                clock.refused(after: .milliseconds(400))
            }
            return Self.refusingPromptsAnswer("device.replaced", data)
        }
        let hub = AcpmuxHub()
        await hub.bind(try await refusing.openChannel(service: "acpmux", args: [:]))
        defer { withExtendedLifetime(hub) {} }
        let source = hub.source(sessionID: "s1", summary: ChatHeldPromptShownTests.summary)
        source.heldPromptWindow = .seconds(1)
        source.now = { clock.now }
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }

        store.send(prompt: "fix the build")
        try await waitUntil("the message back", within: .seconds(20)) { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "fix the build")
        #expect(store.clientError?.hasPrefix("Not sent: mini was unreachable for more than 1 seconds") == true, "\(store.clientError ?? "")")
        // Sent, then sent again after each refusal until the window passed: never for ever.
        #expect((2...5).contains(clock.refusals), "\(clock.refusals) refusals")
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

    /// Still refused past the last pause: the Mac is still setting up this iPhone's access, in the
    /// phone's words naming the Mac (or "the Mac" when the phone knows no name), never the Mac's
    /// English nor a bare "The Mac didn't start the chat" (T45, fourth review).
    @Test func aStartStillPendingPastTheLastPauseSaysTheMacIsStillSettingUpThisIPhone() async throws {
        var asked = 0
        let reply = try await LiveWorkspaceCreationBackend.askedWhilePending(pauses: [.seconds(1), .seconds(2)], sleep: { _ in }) {
            asked += 1
            return Self.pending
        }
        #expect(asked == 3)
        let cases: [(mac: String?, said: String)] = [
            ("Studio Mac", "Studio Mac is still setting up this iPhone's access."),
            (nil, "The Mac is still setting up this iPhone's access."),
        ]
        for (mac, said) in cases {
            let error = #expect(throws: WorkspaceCreationError.self, "\(mac ?? "no name")") {
                try LiveWorkspaceCreationBackend.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil, mac: mac)
            }
            #expect(error?.message == said, "\(mac ?? "no name")")
            #expect(error?.message == AgentStartCopy.pending(mac), "\(mac ?? "no name")")
            #expect(error?.isForPerson == true, "\(mac ?? "no name")")
            #expect(error?.message.contains("didn't start the chat") == false, "\(mac ?? "no name")")
            #expect(error?.message.contains("pairing on this Mac") == false, "\(mac ?? "no name"): the Mac's English")
        }
    }
}
