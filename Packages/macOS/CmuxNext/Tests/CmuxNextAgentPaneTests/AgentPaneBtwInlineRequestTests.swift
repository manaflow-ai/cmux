import Foundation
import Testing
@testable import CmuxNextAgentPane

private actor NoHost: AgentPaneHostProviding {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
}

@Test("native inline btw request decodes to the acpmux handler case")
func inlineBtwRequestDecodes() {
    let request = AgentPaneRequest(body: [
        "method": "chat.btw.inline",
        "params": ["question": "What changed?", "sessionId": "session-1"],
    ])
    #expect(request == .btwInline(question: "What changed?", sessionId: "session-1"))
    #expect(request.description == "btwInline")
}

@Test("remote inline btw leaves its gesture for the legacy fallback")
@MainActor
func remoteInlineBtwDoesNotConsumeGesture() async {
    let model = AgentPaneModel(host: NoHost(), sessionId: "session-1")
    model.remoteChat = true
    model.transport.gestures.record(click: true)

    let reply = await model.respond(to: .btwInline(question: "What changed?", sessionId: "session-1"))

    #expect((reply["error"] as? [String: Any])?["code"] as? String == "unsupported")
    #expect(model.transport.gestures.isAvailable, "remote inline rejection leaves the fallback gesture")
}
