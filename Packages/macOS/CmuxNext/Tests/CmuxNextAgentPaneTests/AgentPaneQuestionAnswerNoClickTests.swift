import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cmux#74936: "why doesnt these answer prompts ever work". A Needs your input card's answer came
/// back "Couldn't send your answer. Try again. Click the choice again to apply it." because the relay
/// let `_acpmux/permission_respond` through only on the person's mouse click from the last 1.5 s
/// (``AgentPaneUserGestures/answerWindow``). The card is keyboard first: its number keys, Return on
/// the highlighted row and ⌘↩ never passed (only Return in Other had a native proof, on Chromium),
/// and a click on Send passed only while the page's round trip to the host stayed under 1.5 s.
///
/// A question's answer is the person's reply to the agent, like a Send: it needs no click, through
/// the pane's relay, on a chat of another machine (signed for that run) and from the Needs you list
/// (``AgentPaneAskAnswerTests``). A tool permission's allow and a card the daemon raises for the
/// person alone (a folder trust, a chat move) keep the click.
@MainActor
struct AgentPaneQuestionAnswerNoClickTests {
    typealias Allow = AgentPaneRelayedAllowTests

    private final class Clock { var now: TimeInterval = 100 }

    /// The pane's relay on this Mac's daemon, with `pending` pushed to the page.
    private static func localChat(_ server: AcpmuxStandInServer, pending: String, clock: Clock)
        async throws -> (AgentPaneTransport, Int, Allow.PageInbox) {
        server.answer("initialize", with: #"{"protocolVersion":1,"_meta":{"acpmux":{"origin":"local","personInstance":"\#(Allow.instance)"}}}"#)
        let inbox = Allow.PageInbox()
        let transport = AgentPaneTransport(gestures: AgentPaneUserGestures(now: { clock.now }))
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let connection = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        _ = await transport.send(connection: connection, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#])
        _ = await inbox.frame(containing: #""origin":"local""#)
        transport.sessions.add("s")
        server.push(pending, to: 0)
        _ = await inbox.frame(containing: "permission_pending")
        return (transport, connection, inbox)
    }

    private static func answer(id: Int, ticket: String? = nil, answers: String = #"{"q1":"B"}"#) -> String {
        let meta = ticket.map { #","_meta":{"cmuxGesture":"\#($0)"}"# } ?? ""
        return #"{"jsonrpc":"2.0","id":\#(id),"method":"_acpmux/permission_respond","params":{"sessionId":"s","permissionId":"p1","optionId":"yes","answers":\#(answers)\#(meta)}}"#
    }

    /// The answers acpmux received, on any of the relay's connections, once `count` of them arrived
    /// (the stand-in records them off the socket's queue, after the relay's send returned).
    private static func sent(_ server: AcpmuxStandInServer, count: Int = 0) async -> [String] {
        let answers: @Sendable ([AcpmuxStandInServer.Peer]) -> [String] = { peers in
            peers.flatMap(\.frames).filter { $0.contains("permission_respond") }
        }
        if count > 0 { _ = await server.wait(seconds: 5) { answers($0).count >= count } }
        return answers(server.peers)
    }

    /// Every way the card answers reaches acpmux: no gesture at all (a number key then Return on a
    /// row: keys never made a click), a key press, a click past the answer window (the page's round
    /// trip under load), and a ticket the page took but that did not redeem.
    @Test func everyKeyboardAndLateClickAnswerReachesTheDaemon() async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let clock = Clock()
        let (transport, connection, _) = try await Self.localChat(server, pending: Allow.pendingQuestion(), clock: clock)

        #expect(await transport.send(connection: connection, frames: [Self.answer(id: 1)]) == nil, "no gesture")
        #expect(await Self.sent(server, count: 1).count == 1, "no gesture: \(server.peers.map(\.frames))")
        transport.gestures.record()
        #expect(await transport.send(connection: connection, frames: [Self.answer(id: 2)]) == nil, "a key press")
        #expect(await Self.sent(server, count: 2).count == 2, "a key press")
        #expect(!transport.gestures.isAvailable, "the answer spent the key's gesture, as a Send does")
        transport.gestures.record(click: true)
        clock.now += AgentPaneUserGestures.answerWindow + 2
        #expect(!transport.gestures.hasFreshAnswerGesture)
        #expect(await transport.send(connection: connection, frames: [Self.answer(id: 3)]) == nil, "a late click")
        #expect(await Self.sent(server, count: 3).count == 3, "a late click")
        let intent = try #require(Allow.intent(option: "yes", answers: ["q1": "B"]))
        transport.gestures.record(click: true)
        let ticket = try #require(transport.reserveGesture(intent))
        clock.now += AgentPaneUserGestures.ticketLifetime + 1
        #expect(await transport.send(connection: connection, frames: [Self.answer(id: 4, ticket: ticket)]) == nil, "an expired ticket")
        let answers = await Self.sent(server, count: 4)
        #expect(answers.count == 4, "\(answers)")
        #expect(answers.allSatisfy { !$0.contains("cmuxGesture") }, "a ticket reached acpmux")
    }

    /// A tool permission's allow is not a reply: it still needs the person's fresh click, and a key
    /// or a late click is refused before anything reaches acpmux; a fresh click sends it.
    @Test func aToolPermissionAllowStillNeedsAFreshClick() async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let clock = Clock()
        let (transport, connection, _) = try await Self.localChat(server, pending: Allow.pending(), clock: clock)

        #expect(await transport.send(connection: connection, frames: [Allow.allow(ticket: nil)]) == .gestureRequired)
        transport.gestures.record()
        #expect(await transport.send(connection: connection, frames: [Allow.allow(ticket: nil)]) == .gestureRequired, "a key")
        transport.gestures.record(click: true)
        clock.now += AgentPaneUserGestures.answerWindow + 1
        #expect(await transport.send(connection: connection, frames: [Allow.allow(ticket: nil)]) == .gestureRequired, "a late click")
        #expect(await Self.sent(server).isEmpty)
        transport.gestures.record(click: true)
        let error = await transport.send(connection: connection, frames: [Allow.allow(ticket: nil)])
        #expect(error == nil, "a fresh click: \(String(describing: error))")
        #expect(await Self.sent(server, count: 1).count == 1)
    }

    /// A folder trust card draws as a question, but only the person's click answers it, and it takes
    /// no `answers` (acpmux `questions::person_card`): a key is refused, and so are answers to it.
    @Test func aFolderTrustCardKeepsTheClick() async throws {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let clock = Clock()
        let trust = #"{"jsonrpc":"2.0","method":"_acpmux/permission_pending","params":{"sessionId":"s","permissionId":"p1","decisionNonce":"\#(Allow.nonce)","personInstance":"\#(Allow.instance)","request":{"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}],"toolCall":{"_meta":{"acpmux":{"trust":{"cwd":"/w"},"question":{"harness":"acp","items":[{"id":"q1","prompt":"Trust /w?"}]}}}}}}}"#
        let (transport, connection, _) = try await Self.localChat(server, pending: trust, clock: clock)

        transport.gestures.record()
        #expect(await transport.send(connection: connection, frames: [Allow.allow(ticket: nil)]) == .gestureRequired)
        #expect(await transport.send(connection: connection, frames: [Self.answer(id: 5)]) == .intentInvalid)
        #expect(await Self.sent(server).isEmpty)
    }

    /// A question of a Cloud chat (another machine's daemon run): the answer the person gave with no
    /// click still carries this Mac's proof over its answers, so that machine counts it.
    @Test func aCloudChatsQuestionIsSignedWithoutAClick() async throws {
        let machine = "machine-\(UUID().uuidString)"
        let key = try #require(AcpmuxSecretKey())
        AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: Allow.instance, key: key)
        defer { AcpmuxRemotePersonKeys.shared.drop(machine: machine) }
        let approvals = AgentPaneRemoteApprovals(machineID: machine, label: "host") { nil }
        let wire = Allow.RemoteWire()
        let route = AgentPaneRemoteRoute(machine: "host", approvals: approvals) { wire }
        let inbox = Allow.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        let id = try await transport.open(.remote(route))
        _ = await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#])
        _ = await inbox.frame(containing: "\"origin\":\"remote\"")
        transport.sessions.add("s")
        wire.push(Allow.pendingQuestion())
        _ = await inbox.frame(containing: "permission_pending")

        transport.gestures.record()
        let error = await transport.send(connection: id, frames: [Self.answer(id: 7, answers: #"{"Which one?":"B"}"#)])
        #expect(error == nil, "\(String(describing: error))")
        let sent = await wire.sent(containing: "permission_respond")
        let object = try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any]
        let acpmux = ((object?["params"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        #expect(acpmux?["decisionNonce"] as? String == Allow.nonce)
        #expect(acpmux?["personDecision"] as? String == key.decisionProof(
            instance: Allow.instance, session: "s", permission: "p1", option: "yes", nonce: Allow.nonce, answers: ["Which one?": "B"]))
    }

    /// A prompt the next daemon run adopted comes again as `permission_reissued` (a daemon restart
    /// while the question waited, the reporter's chat): its options and question are known from it.
    @Test func aReissuedQuestionIsKnownFromItsReissueRecord() {
        let options = AcpmuxPermissionOptions()
        options.observe(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"dir":"mux","kind":"permission_reissued","sessionId":"s","msg":{"permissionId":"p1","request":{"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}],"toolCall":{"_meta":{"acpmux":{"question":{"items":[{"id":"q1","prompt":"Which one?"}]}}}}}}}}"#)
        #expect(options.questionKeys(permissionId: "p1") == ["q1", "Which one?"])
        #expect(options.isKnownAllow(permissionId: "p1", optionId: "yes"))
        #expect(options.isDeny(permissionId: "p1", optionId: "no"))
    }
}
