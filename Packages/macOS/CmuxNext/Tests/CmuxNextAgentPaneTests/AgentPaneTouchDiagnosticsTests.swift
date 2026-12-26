@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite
struct AgentPaneTouchDiagnosticsTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test nonisolated func decodingAndNamingARequestNeedsNoMainActor() {
        let request = AgentPaneRequest(body: ["method": "ready"])
        #expect(request == .ready)
        #expect(AgentPaneTouchDiagnostics().caseName(request) == "ready")
    }

    @Test nonisolated func diagnosticNamesIgnoreRequestPayloads() {
        let payload = String(repeating: "x", count: 1_048_576)
        #expect(AgentPaneTouchDiagnostics().caseName(AgentPaneRequest.unsentDraft(payload)) == "unsentDraft")
        #expect(AgentPaneTouchDiagnostics().caseName(AgentPaneRequest.newChatLeftover(payload)) == "newChatLeftover")
        #expect(AgentPaneTouchDiagnostics().caseName(AgentPaneRequest.unsupported(payload)) == "unsupported")
        #expect(AgentPaneTouchDiagnostics().caseName(AgentPaneRequest.touched) == "touched")
    }

    @Test func historyAdmissionSkipsSaturatedNamesAndPreservesDuplicates() throws {
        let history = String(repeating: "x", count: 199)
        let crossed = try #require(AgentPaneTouchDiagnostics().appendTouchCase("unsentDraft", to: history))
        #expect(crossed.count == 211)
        #expect(crossed == history + ",unsentDraft")
        var calls = 0
        func countedName() -> String {
            calls += 1
            return "touched"
        }
        let saturated = AgentPaneTouchDiagnostics().appendTouchCase(countedName(), to: crossed)
        #expect(saturated == nil)
        #expect(calls == 0)
        let duplicate = AgentPaneTouchDiagnostics().appendTouchCase(countedName(), to: "touched")
        #expect(duplicate == nil)
        #expect(calls == 1)
        #expect(AgentPaneTouchDiagnostics().appendTouchCase("touched", to: nil) == "touched")
    }

    @Test func touchBookkeepingPreservesDraftDeliveryAndPassiveRequests() async {
        let model = AgentPaneModel(host: NoHost())
        let payload = String(repeating: "x", count: 1_048_576)
        var received: String?
        model.onUnsentDraft = { received = $0 }
        _ = await model.respond(to: .unsupported("fixture"))
        _ = await model.respond(to: .composerFilled(true))
        #expect(model.touchedBy == nil)
        #expect(!model.userTouched)
        _ = await model.respond(to: .unsentDraft(payload))
        let delivered = received == payload
        #expect(delivered)
        _ = await model.respond(to: .unsentDraft("second"))
        _ = await model.respond(to: .newChatLeftover("third"))
        _ = await model.respond(to: .touched)
        _ = await model.respond(to: .unsentDraft("fourth"))
        #expect(received == "fourth")
        #expect(model.touchedBy == "unsentDraft,newChatLeftover,touched")
        #expect(model.userTouched)
    }
}
