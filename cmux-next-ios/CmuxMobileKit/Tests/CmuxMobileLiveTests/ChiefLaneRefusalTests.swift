import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Chief's lane on the Mac refuses this iPhone's agent verbs while its Full access is off there
/// (T45, fourth review): Chief on that Mac runs on a separate agent service
/// (`chief.separate_agent_service`), or an older cmux runs Chief there (`chief.owner_outdated`).
/// Or the Mac could not confirm this iPhone's access at all (`chief.access_unconfirmed`: the app's
/// agent service silent or absent, or a record without the setting). None passes by itself, so
/// none is asked again; each says the phone's own sentence, naming
/// the Mac when the phone knows its name, wherever a refusal shows, never the Mac's English. A
/// `device.revoked` or `device.pending` from that lane keeps its own handling.
@MainActor
@Suite struct ChiefLaneRefusalTests {
    /// Each reason, the Mac's English for it (hostd's), and the phone's sentence for the Mac
    /// "Studio Mac" and for a Mac it knows no name of.
    static let refusals: [(reason: String, english: String, named: String, unnamed: String)] = [
        ("chief.separate_agent_service",
         "Chief on this Mac runs on a separate agent service and takes this phone's agent chats only while its Full access is on",
         "Chief on Studio Mac runs on a separate agent service, so it takes this iPhone's chats only while Full access is on.",
         "Chief on the Mac runs on a separate agent service, so it takes this iPhone's chats only while Full access is on."),
        ("chief.owner_outdated",
         "an older cmux runs Chief on this Mac and takes this phone's agent chats only while its Full access is on",
         "An older cmux runs Chief on Studio Mac, so it takes this iPhone's chats only while Full access is on.",
         "An older cmux runs Chief on the Mac, so it takes this iPhone's chats only while Full access is on."),
        ("chief.access_unconfirmed",
         "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac, then try again",
         "cmux on Studio Mac couldn't confirm this iPhone's access. Open cmux on the Mac, then try again.",
         "cmux on the Mac couldn't confirm this iPhone's access. Open cmux on the Mac, then try again."),
    ]

    /// The mobile host's answer to `agent-session-start` refused with `reason` (its `not_trusted`,
    /// not retryable).
    static func refusedStart(_ reason: String, _ english: String) -> Data {
        Data(#"{"id":"1","ok":false,"error":"\#(english)","error_code":"not_trusted","data":{"reason":"\#(reason)","retryable":false}}"#.utf8)
    }

    /// The phone's sentence for each reason, named and unnamed, from every reader of a refusal: the
    /// copy itself, an acpmux error's description and shown message, a chat's message.
    @Test func eachChiefRefusalSaysThePhonesOwnSentence() {
        for refusal in Self.refusals {
            #expect(AgentStartCopy.refusal(refusal.reason, mac: "Studio Mac") == refusal.named, "\(refusal.reason)")
            #expect(AgentStartCopy.refusal(refusal.reason) == refusal.unnamed, "\(refusal.reason)")
            #expect(AgentStartCopy.refusal(refusal.reason, mac: "") == refusal.unnamed, "\(refusal.reason)")
            let rpc = AcpmuxConnection.RPCError(code: -32003, message: refusal.english, reason: refusal.reason)
            #expect(rpc.errorDescription == refusal.unnamed, "\(refusal.reason)")
            #expect(rpc.shownMessage(mac: "Studio Mac") == refusal.named, "\(refusal.reason)")
            #expect(AcpmuxSessionSource.message(rpc, macName: "Studio Mac") == refusal.named, "\(refusal.reason)")
            #expect(AcpmuxSessionSource.message(rpc, macName: "Studio Mac").contains(refusal.english) == false, "\(refusal.reason)")
        }
        #expect(AgentStartCopy.chiefSeparate("Studio Mac") == Self.refusals[0].named)
        #expect(AgentStartCopy.chiefSeparate(nil) == Self.refusals[0].unnamed)
        #expect(AgentStartCopy.chiefOwnerOutdated("Studio Mac") == Self.refusals[1].named)
        #expect(AgentStartCopy.chiefOwnerOutdated(nil) == Self.refusals[1].unnamed)
        #expect(AgentStartCopy.chiefUnconfirmed("Studio Mac") == Self.refusals[2].named)
        #expect(AgentStartCopy.chiefUnconfirmed(nil) == Self.refusals[2].unnamed)
        #expect(AgentStartCopy.chiefUnconfirmed("") == Self.refusals[2].unnamed)
    }

    /// A tab's chat start Chief's lane refuses is asked once, with no quiet pause (nothing passes
    /// by itself), and comes back in the phone's sentence: never the Mac's English, never "The Mac
    /// didn't start the chat", never a Mac to update.
    @Test func aStartChiefsLaneRefusesIsAskedOnceAndSaysThePhonesSentence() async throws {
        typealias B = LiveWorkspaceCreationBackend
        for refusal in Self.refusals {
            #expect(!B.passingReasons.contains(refusal.reason), "\(refusal.reason)")
            var asked = 0
            var paused: [Duration] = []
            let reply = try await B.askedWhilePending(pauses: B.pendingPauses, sleep: { paused.append($0) }) {
                asked += 1
                return Self.refusedStart(refusal.reason, refusal.english)
            }
            #expect(asked == 1, "\(refusal.reason)")
            #expect(paused.isEmpty, "\(refusal.reason)")
            for (mac, said) in [("Studio Mac", refusal.named), (nil, refusal.unnamed)] as [(String?, String)] {
                let error = #expect(throws: WorkspaceCreationError.self, "\(refusal.reason)") {
                    try B.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil, mac: mac)
                }
                #expect(error?.message == said, "\(refusal.reason)")
                #expect(error?.isForPerson == true, "\(refusal.reason)")
                #expect(error?.message.contains(refusal.english) == false, "\(refusal.reason)")
                #expect(error?.message.contains("didn't start the chat") == false, "\(refusal.reason)")
                #expect(error?.message != AgentStartCopy.update(mac ?? ""), "\(refusal.reason)")
            }
        }
    }

    /// The same start in the chat: the message comes back to the composer with "Not sent: <the
    /// phone's sentence>", it never ran, and the Mac was asked to start it once.
    @Test func aStartChiefsLaneRefusesGivesTheMessageBackInThePhonesWords() async throws {
        for refusal in Self.refusals {
            let reply = Self.refusedStart(refusal.reason, refusal.english)
            let outcome: Result<AppTabStartResult, any Error>
            do {
                outcome = .success(try LiveWorkspaceCreationBackend.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil,
                                                                                      mac: "Studio Mac"))
            } catch {
                outcome = .failure(error)
            }
            let mac = StartOnSendAgentSourceTests.Mac([outcome])
            let source = StartOnSendAgentSource(summary: StartOnSendAgentSourceTests.SessionSink.summaryValue, macName: "Studio Mac",
                                                supported: true, hooks: mac.hooks())
            let store = AgentChatStore(source: source)
            source.send(.prompt(text: "hello", attachments: [], steer: false, promptID: "p1", resend: false))
            try await waitUntil("the message back") { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "hello", "\(refusal.reason)")
            #expect(store.turns.isEmpty, "\(refusal.reason): the message never ran")
            #expect(store.clientError == AgentStartCopy.failed(refusal.named), "\(refusal.reason)")
            #expect(store.clientError?.contains(refusal.english) == false, "\(refusal.reason)")
            #expect(mac.starts == 1, "\(refusal.reason)")
        }
    }

    /// A message in an open chat Chief's lane refuses (`session/prompt`): it comes back to the
    /// composer with the phone's sentence naming the chat's Mac. A refusal of this iPhone, not of
    /// the channel: no fresh channel is asked for and the message is not held for one.
    @Test(.timeLimit(.minutes(1))) func aMessageChiefsLaneRefusesComesBackInThePhonesWords() async throws {
        for refusal in Self.refusals {
            #expect(!AcpmuxHub.isChannelFailure(AcpmuxConnection.RPCError(code: -32003, message: refusal.english,
                                                                           reason: refusal.reason)), "\(refusal.reason)")
            let hub = AcpmuxHub()
            await hub.bind(try await PhoneCredentialReplacedOrPendingTests.refusingPrompts(refusal.reason)
                .openChannel(service: "acpmux", args: [:]))
            var recovered = 0
            hub.onStall = { recovered += 1 }
            let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "codex", agentName: "Codex",
                                              cwd: "/tmp/w", workspaceTitle: "w", macName: "Studio Mac")
            let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: summary))
            try await waitUntil("the chat's history") { !store.isLoadingHistory }
            store.send(prompt: "keep going")
            try await waitUntil("the message back") { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "keep going", "\(refusal.reason): the message is not lost")
            #expect(store.clientError == refusal.named, "\(refusal.reason)")
            #expect(store.clientError?.contains(refusal.english) == false, "\(refusal.reason)")
            #expect(recovered == 0, "\(refusal.reason): no fresh channel")
            withExtendedLifetime(hub) {}
        }
    }

    /// A `device.revoked` or `device.pending` from Chief's lane keeps its own handling: a removed
    /// phone says so, a pending start is asked again quietly.
    @Test func chiefsLaneRemovalAndPendingKeepTheirOwnHandling() {
        #expect(AgentStartCopy.refusal("device.revoked", mac: "Studio Mac") == AgentStartCopy.removed("Studio Mac"))
        #expect(LiveWorkspaceCreationBackend.passingReasons.contains("device.pending"))
        #expect(AgentStartCopy.refusal("device.pending", mac: "Studio Mac") == nil)
    }
}
