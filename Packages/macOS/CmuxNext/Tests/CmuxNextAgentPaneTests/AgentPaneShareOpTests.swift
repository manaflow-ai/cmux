import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The chat's Share dialog (Leo 2026-11-07: share agent chats Google Docs style): `share.op` decodes
/// only known ops with well-formed fields, and a link or an invite needs the person's click.
@MainActor
struct AgentPaneShareOpTests {
    private func request(_ params: [String: Any]) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": "share.op", "params": params])
    }

    @Test func theOpsDecodeWithTheirFields() {
        if case .shareOp(.state, session: nil) = request(["op": "state"]) {} else { Issue.record("state") }
        if case .shareOp(.manage, session: nil) = request(["op": "manage"]) {} else { Issue.record("manage") }
        if case .shareOp(.link(role: "view"), session: nil) = request(["op": "link", "role": "view"]) {} else { Issue.record("link view") }
        if case .shareOp(.link(role: "view"), session: nil) = request(["op": "link"]) {} else { Issue.record("link default") }
        if case .shareOp(.invite(account: "a@b.co", role: "talk"), session: nil) = request(["op": "invite", "account": " a@b.co ", "role": "talk"]) {} else {
            Issue.record("invite")
        }
        if case .shareOp(.invite(account: "@ana", role: "drive"), session: nil) = request(["op": "invite", "account": "@ana", "role": "drive"]) {} else {
            Issue.record("named drive invite")
        }
        if case .shareOp(.uninvite(account: "@leo"), session: nil) = request(["op": "uninvite", "account": "@leo"]) {} else { Issue.record("uninvite") }
        if case .shareOp(.revoke(shareId: "s1"), session: nil) = request(["op": "revoke", "shareId": "s1"]) {} else { Issue.record("revoke") }
        if case .shareOp(.approve(account: "a@b.co", role: "talk"), session: nil) = request(["op": "approve", "account": "a@b.co", "role": "talk"]) {} else {
            Issue.record("approve")
        }
        // Approving grants the least unless the owner picks more.
        if case .shareOp(.approve(account: "@leo", role: "view"), session: nil) = request(["op": "approve", "account": "@leo"]) {} else { Issue.record("approve default") }
        if case .shareOp(.decline(account: "@leo"), session: nil) = request(["op": "decline", "account": "@leo"]) {} else { Issue.record("decline") }
        #expect(AgentPaneShareOp.approve(account: "@leo", role: "view").needsGesture, "approving shows the chat to someone new")
        #expect(!AgentPaneShareOp.decline(account: "@leo").needsGesture)
    }

    @Test func aLinkOrAnInviteNeedsTheClick() async {
        let model = AgentPaneModel(host: NoHost())
        var asked: [AgentPaneShareOp] = []
        model.onShareOp = { op, _ in asked.append(op); return .value(["ok": true]) }
        for op in [AgentPaneShareOp.link(role: "view"), .invite(account: "a@b.co", role: "view")] {
            let refused = await model.respond(to: .shareOp(op))
            #expect((refused["error"] as? [String: Any])?["code"] as? String == "gesture_required")
            #expect(refused["ok"] as? Bool == false)
            let done = await model.respond(to: .shareOp(op), userGesture: true)
            #expect(done["ok"] as? Bool == true)
        }
        #expect(asked == [.link(role: "view"), .invite(account: "a@b.co", role: "view")], "no op reached the app without a click")
        for op in [AgentPaneShareOp.state, .uninvite(account: "a@b.co"), .revoke(shareId: "s1"), .manage] {
            #expect(await model.respond(to: .shareOp(op))["ok"] as? Bool == true)
        }
    }

    @Test func theAppsRefusalKeepsItsCodeAndNoHookIsUnsupported() async {
        let model = AgentPaneModel(host: NoHost())
        let none = await model.respond(to: .shareOp(.state))
        #expect((none["error"] as? [String: Any])?["code"] as? String == "unsupported")
        model.onShareOp = { _, _ in .refused(code: "share.needs_sign_in", message: "Sign in") }
        let refused = await model.respond(to: .shareOp(.state))
        #expect((refused["error"] as? [String: Any])?["code"] as? String == "share.needs_sign_in")
    }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }
}
