import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// `device.revoked` from a Mac whose acpmux is older than its own refusal reasons (T45, third
/// review): that acpmux said `device.revoked` both for a phone the person removed and for a
/// channel on a credential its Mac app replaced, which a fresh channel answers. A Mac that names
/// its reasons in `initialize` (`_meta.acpmux.reasons`, `device.replaced` among them) says it only
/// for a removal, and the phone says so at once. From an older Mac the first `device.revoked` is
/// taken for a refused channel: the message waits, a fresh channel opens, and it goes there once.
/// Refused again there, or the fresh channel refused too, it is the removal, and the message
/// comes back with it.
@MainActor
@Suite struct OlderMacRevokedTests {
    /// What a Mac names in `initialize` when its acpmux has the new reasons.
    nonisolated static let namedReasons = #","reasons":["device.replaced","device.pending","device.full_access_changed"]"#

    /// A Mac's acpmux that refuses each method in `refusing` with `device.revoked`, and answers the
    /// rest as ``ChatHeldPromptShownTests``'s. `namesReasons`: its `initialize` names the new reasons.
    nonisolated static func mac(namesReasons: Bool, refusing: Set<String>) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            if refusing.contains(method) {
                return [Data(
                    #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"this phone was removed from this Mac: pair it again","data":{"reason":"device.revoked"}}}"#.utf8
                )]
            }
            switch method {
            case "initialize":
                let reasons = namesReasons ? Self.namedReasons : ""
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"fullAccess":true\#(reasons)}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    /// The chat `s1` open on `hub`, settled.
    func openChat(_ hub: AcpmuxHub) async -> AgentChatStore {
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: ChatHeldPromptShownTests.summary))
        for _ in 0..<200 { await Task.yield() }
        return store
    }

    /// A Mac that names its reasons says `device.revoked` only for a phone the person removed: the
    /// message comes back at once with the removal, a read fails with it, and no fresh channel opens.
    @Test(.timeLimit(.minutes(1))) func aMacThatNamesItsReasonsSaysTheRemovalAtOnce() async throws {
        let hub = AcpmuxHub()
        await hub.bind(try await Self.mac(namesReasons: true, refusing: ["session/prompt", "_acpmux/sessions"])
            .openChannel(service: "acpmux", args: [:]))
        defer { withExtendedLifetime(hub) {} }
        #expect(hub.isReady)
        var recovered = 0
        hub.onStall = { recovered += 1 }
        let store = await openChat(hub)

        store.send(prompt: "fix the build")
        try await waitUntil("the message back") { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "fix the build")
        #expect(store.clientError == AgentStartCopy.removed("mini"))
        do {
            _ = try await hub.request("_acpmux/sessions", .object([:]), timeout: .seconds(5))
            Issue.record("a removed phone's read answered")
        } catch let refused as AcpmuxConnection.RPCError {
            #expect(refused.reason == AgentStartCopy.removedReason)
            #expect(AcpmuxSessionSource.message(refused, macName: "mini") == AgentStartCopy.removed("mini"))
        }
        #expect(recovered == 0, "a removal opens no fresh channel")
    }

    /// An older Mac's `device.revoked` on a credential its Mac app replaced: the message waits, one
    /// fresh channel opens, and the message goes there once; the composer never shows the removal
    /// or gets the draft back.
    @Test(.timeLimit(.minutes(1))) func anOlderMacsRevokedMessageGoesOnceOnAFreshChannel() async throws {
        let ran = ChatHeldPromptShownTests.Mac()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.mac(namesReasons: false, refusing: ["session/prompt"]).openChannel(service: "acpmux", args: [:]))
        defer { withExtendedLifetime(hub) {} }
        let fresh = ChatHeldPromptShownTests.link(ran)
        var recovered = 0
        hub.onStall = { recovered += 1; await hub.bind(try? await fresh.openChannel(service: "acpmux", args: [:])) }
        let store = await openChat(hub)

        store.send(prompt: "fix the build")
        try await waitUntil("the message's turn or the draft back") { store.turns.first?.id == "t1" || store.returnedDraft != nil }
        #expect(store.returnedDraft == nil, "\(store.clientError ?? "")")
        #expect(store.clientError == nil)
        #expect(ran.prompts.map(\.text) == ["fix the build"], "sent once, on the fresh channel")
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(recovered == 1)
    }

    /// A read an older Mac refuses with `device.revoked` is asked again on a fresh channel, which
    /// answers it, as for a replaced credential.
    @Test(.timeLimit(.minutes(1))) func anOlderMacsRevokedReadIsAskedAgainOnAFreshChannel() async throws {
        let hub = AcpmuxHub()
        hub.steadyReads = true
        hub.readyGrace = .seconds(1)
        await hub.bind(PhoneCredentialReplacedOrPendingTests.ReplacedMac(reason: "device.revoked"))
        var recovered = 0
        hub.onStall = { recovered += 1; await hub.bind(LinkSmoothnessBenchTests.BenchMac(.healthy)) }
        let reply = try await hub.request("_acpmux/sessions", .object([:]), timeout: .seconds(5))
        #expect(reply["sessions"]?.arrayValue?.count == 1)
        #expect(recovered == 1)
    }

    /// The fresh channel is refused too, the read again or the channel itself (its `initialize`):
    /// the read fails with the removal after one fresh channel, never "not connected".
    @Test(.timeLimit(.minutes(1))) func anOlderMacsRevokedReadRefusedOnTheFreshChannelTooIsTheRemoval() async throws {
        for refused in ["_acpmux/sessions", "initialize"] {
            let hub = AcpmuxHub()
            hub.steadyReads = true
            hub.readyGrace = .seconds(1)
            await hub.bind(PhoneCredentialReplacedOrPendingTests.ReplacedMac(reason: "device.revoked"))
            let fresh = Self.mac(namesReasons: false, refusing: [refused, "_acpmux/sessions"])
            var recovered = 0
            hub.onStall = { recovered += 1; await hub.bind(try? await fresh.openChannel(service: "acpmux", args: [:])) }
            do {
                _ = try await hub.request("_acpmux/sessions", .object([:]), timeout: .seconds(5))
                Issue.record("\(refused): a removed phone's read answered")
            } catch let error as AcpmuxConnection.RPCError {
                #expect(error.reason == AgentStartCopy.removedReason, "\(refused)")
                #expect(AcpmuxSessionSource.message(error, macName: "mini") == AgentStartCopy.removed("mini"), "\(refused)")
            } catch {
                Issue.record("\(refused): \(error), not the removal")
            }
            #expect(recovered == 1, "\(refused): one fresh channel")
        }
    }

    /// The fresh channel is refused too: the message the older Mac's `device.revoked` held comes
    /// back with the removal, after one fresh channel, whether that channel refuses the message
    /// again or refuses the channel itself (its `initialize`).
    @Test(.timeLimit(.minutes(1))) func anOlderMacThatRefusesTheFreshChannelTooSaysTheRemoval() async throws {
        for refused in ["session/prompt", "initialize"] {
            let hub = AcpmuxHub()
            await hub.bind(try await Self.mac(namesReasons: false, refusing: ["session/prompt"]).openChannel(service: "acpmux", args: [:]))
            let fresh = Self.mac(namesReasons: false, refusing: [refused])
            var recovered = 0
            hub.onStall = { recovered += 1; await hub.bind(try? await fresh.openChannel(service: "acpmux", args: [:])) }
            let store = await openChat(hub)

            store.send(prompt: "fix the build")
            try await waitUntil("the message back (\(refused))") { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "fix the build", "\(refused)")
            #expect(store.clientError == AgentStartCopy.removed("mini"), "\(refused)")
            #expect(store.turns.isEmpty, "\(refused): the message never ran")
            #expect(recovered == 1, "\(refused): one fresh channel, then the removal")
            withExtendedLifetime(hub) {}
        }
    }
}
