import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Contract (cmux#83984, Leo 2026-12-15: "fast-path functions in milliseconds"): the model picker's
/// Add account > Sign in opens its login terminal whatever pane the picker overlay sits over or has focus.
/// The overlay over a browser or terminal pane is where the pane's own event monitor, which places a click by
/// window geometry, credits no gesture; the page host's HID-backed record of the click must still pay for the run.
/// Each case goes through the page host's call (`AgentPageProvider` → `tab.open`), the path the Sign in button takes.
@MainActor
struct AgentPaneSignInTerminalContractTests {
    enum FocusedPane: String, CaseIterable, Sendable { case browser, terminal, chat, none }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let login: [String: Any] = ["kind": "terminal", "text": "opencode auth login", "run": true, "keep": true, "beside": true]

    /// `paneCredited`: whether the pane's event monitor credited the click (false: the overlay lay over another pane).
    @Test(arguments: FocusedPane.allCases, [true, false])
    func signInOpensOneLoginTerminal(focused: FocusedPane, paneCredited: Bool) async throws {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent), allowsTabConversion: true)
        var opened: [AgentPaneOpenTab] = []
        model.onOpenTab = { opened.append($0) }
        model.transport.gestures.personBacks = { _ in true }
        if paneCredited { model.transport.gestures.record() }
        let provider = AgentPageProvider { _ in model }
        let params = try #require(JSONValue(foundation: Self.login))
        let click = ProcessInfo.processInfo.systemUptime
        _ = try await provider.call(AgentPageOps.namespace + "tab.open", params: params,
                                    context: PageCallContext(page: PageDescriptor.agent.id, userGesture: true, gestureEvent: click))
        #expect(opened.map(\.text) == ["opencode auth login"], "focused \(focused.rawValue), pane credited \(paneCredited): no login terminal")
        // The same click never runs a second login.
        _ = try await provider.call(AgentPageOps.namespace + "tab.open", params: params,
                                    context: PageCallContext(page: PageDescriptor.agent.id, userGesture: true, gestureEvent: click))
        #expect(opened.count == 1, "focused \(focused.rawValue): one click ran two logins")
    }
}
