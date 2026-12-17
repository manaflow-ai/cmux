@testable import CmuxNextApp
@testable import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextFeedClient
import CmuxNextWakeupsTestSupport
import CryptoKit
import Foundation
import Testing

/// T45 (Aziz, 2026-12-06: "everything should be allowed by default"): the phone answers an agent's permission prompt
/// with the answers the Mac's own banner has. It may allow a prompt the Mac shortened for it, and Always allow when the
/// agent offers that. Before T45 the bridge offered Allow once only and refused an allow of a shortened prompt. The
/// phone's signed proof still decides every allow, and a session answer or this Mac's own install still answers nothing.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct AcpmuxFeedBridgePhoneAnswerTests {
    typealias Bridge = AcpmuxPermissionFeedBridge

    static let offered: [[String: Any]] = [
        ["optionId": "once", "kind": "allow_once", "name": "Allow"],
        ["optionId": "always", "kind": "allow_always", "name": "Always Allow"],
        ["optionId": "reject", "kind": "reject_once", "name": "Deny"],
    ]

    static func request(command: String, options: [[String: Any]] = offered) -> [String: Any] {
        ["sessionId": "acp_peer_late", "options": options,
         "toolCall": ["toolCallId": "call-1", "title": "Run the build", "kind": "execute", "rawInput": ["command": command]]]
    }

    static func prompt(_ request: [String: Any]) -> [String: Any] {
        let body = Bridge.postBody(session: "acp_peer_late", permission: "perm-late", request: request, host: "inst_mac")
        return (body["params"] as? [String: Any])?["prompt"] as? [String: Any] ?? [:]
    }

    @Test func thePhoneIsOfferedAlwaysWhenTheAgentOffersIt() {
        #expect(Self.prompt(Self.request(command: "make"))["scopes"] as? [String] == ["once", "always"])
        let onceOnly = Self.offered.filter { $0["kind"] as? String != "allow_always" }
        #expect(Self.prompt(Self.request(command: "make", options: onceOnly))["scopes"] as? [String] == ["once"])
    }

    @Test func eachAnswerMapsToTheOptionTheMacBannerUses() {
        let option = { Bridge.option(for: $0, offered: Self.offered) }
        #expect(option(FeedApproveDecision(.allow)) == .success("once"))
        #expect(option(FeedApproveDecision(.allow, scope: .once)) == .success("once"))
        #expect(option(FeedApproveDecision(.allow, scope: .always)) == .success("always"))
        #expect(option(FeedApproveDecision(.deny, scope: .always)) == .success("reject"))
        // Only what the agent offers: no Always without its option, and no session-long answer (acpmux has none).
        let onceOnly = Self.offered.filter { $0["kind"] as? String != "allow_always" }
        #expect(Bridge.option(for: FeedApproveDecision(.allow, scope: .always), offered: onceOnly) == .failure(.notOffered))
        #expect(option(FeedApproveDecision(.allow, scope: .session)) == .failure(.notOffered))
    }

    /// Who may answer is unchanged: a browser or session answer and this Mac's own install answer nothing.
    @Test func onlyAnotherInstallOfThePersonAnswers() {
        func refusal(_ result: Result<Void, Bridge.Refusal>) -> Bridge.Refusal? {
            if case .failure(let refusal) = result { refusal } else { nil }
        }
        #expect(refusal(Bridge.admits(by: "session:user_1", ownInstall: "inst_mac")) == .sessionAnswer)
        #expect(refusal(Bridge.admits(by: "inst_mac", ownInstall: "inst_mac")) == .ownInstall)
        #expect(refusal(Bridge.admits(by: "inst_phone", ownInstall: "inst_mac")) == nil)
    }

    /// The whole path against a fake acpmux: a prompt shortened for the phone (a command past 8000 characters),
    /// answered Always from the phone with its signed proof, is answered with the agent's `allow_always` option.
    @Test func aShortenedPromptAnsweredAlwaysFromThePhoneIsAllowedAlways() async throws {
        let socket = "/tmp/afpa-\(UUID().uuidString.prefix(8))/acpmux.sock"
        let daemon = try AcpmuxFeedBridgeLateAnswerTests.LateAcpmux(socket: socket)
        defer { daemon.stop() }
        let phone = P256.Signing.PrivateKey()
        let context = FeedApproveProofCheck.Context(environment: "test", user: "user_1", macInstall: "inst_mac")
        let key = FeedApproveProofCheck.Key(platform: "ios", publicKey: phone.publicKey.x963Representation, attested: true,
                                            usableFrom: Date(timeIntervalSinceNow: -172_800), revoked: false, installActive: true)
        let posts = AcpmuxFeedBridgeLateAnswerTests.Posts()
        var bridge: Bridge? = Bridge(
            environment: try AcpmuxFeedBridgeLateAnswerTests.environment(socket),
            owner: { _, body in
                posts.add(op: body["op"] as? String, permission: body["idempotency_key"] as? String, afterAnswer: true)
                return ["value": ["item": ["id": "item-1"]]]
            },
            isSignedIn: { true }, ownInstall: { "inst_mac" },
            presenceKeys: { (context, ["inst_phone": key]) },
            pendingReads: AcpmuxPendingReads(width: 4, deadline: .seconds(10), clock: ManualClock()))
        defer { bridge = nil }
        let request = Self.request(command: String(repeating: "echo build; ", count: 800))
        let action = try #require(Self.prompt(request)["action"] as? [String: Any])
        #expect(action["truncated"] as? Bool == true, "the phone is told the text is shortened")
        let pending: [[String: Any]] = [["permissionId": "perm-late", "request": request]]
        bridge?.start()

        // The recovery's read of the pending session posts the prompt.
        try await daemon.arrivals.wait(for: "_acpmux/info", count: 1, within: .seconds(10))
        daemon.answerInfo(pending: pending)
        await posts.first(within: .seconds(5))
        let waitDeadline92 = ContinuousClock.now + .seconds(60)
        while bridge?.posted["item-1"] == nil, ContinuousClock.now < waitDeadline92 { await Task.yield() }
        if bridge?.posted["item-1"] == nil { Issue.record("timed out after 60 s waiting for: bridge?.posted['item-1'] == nil") }

        // The phone answers Always and signs it (cx-aocz: the proof covers the shown text and the scope).
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let message = try #require(FeedPushRules().approveMessage(
            environment: "test", user: "user_1", phoneInstall: "inst_phone", macInstall: "inst_mac", item: "item-1",
            shownSHA256: FeedApproveProofCheck.shownSHA256(action: action), decision: "allow", scope: "always",
            timestampMs: timestamp))
        let signature = try phone.signature(for: message).rawRepresentation.base64URLEncoded
        let answer: [String: Any] = [
            "by": "inst_phone", "device": "iPhone",
            "value": ["decision": "allow", "scope": "always", "proof": ["install": "inst_phone", "ts": timestamp, "sig": signature]],
        ]
        let item = try JSONDecoder().decode(FeedDaemonItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "item-1", "type": "request", "kind": "approve", "state": "answered", "answer": answer,
        ]))
        bridge?.itemsChanged([item])

        // The bridge re-reads the prompt, then answers acpmux with the agent's Always option.
        try await daemon.arrivals.wait(for: "_acpmux/info", count: 2, within: .seconds(10))
        daemon.answerInfo(pending: pending)
        try await daemon.arrivals.wait(for: "_acpmux/permission_respond", count: 1, within: .seconds(10))
        let responded = try #require(daemon.responses.first)
        #expect(responded["optionId"] as? String == "always")
        #expect(responded["permissionId"] as? String == "perm-late")
        let answeredBy = ((responded["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["answeredBy"] as? [String: Any]
        #expect(answeredBy?["device"] as? String == "inst_phone")
        #expect(answeredBy?["feedItem"] as? String == "item-1")
    }
}
