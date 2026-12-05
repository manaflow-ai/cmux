@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The omnibar row over a New Tab page leaves with the page, the moment a start leaves it, not when the
/// chat's session answers (Leo, 2026-12-05: the omnibar "overstays" after Return). The page says so
/// with `newTab.shown {shown}`.
@MainActor
struct NewTabShownTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func thePageRequestDecodes() {
        #expect(AgentPaneRequest(body: ["method": "newTab.shown", "params": ["shown": false]]) == .newTabShown(false))
        #expect(AgentPaneRequest(body: ["method": "newTab.shown", "params": ["shown": true]]) == .newTabShown(true))
        #expect(AgentPaneRequest(body: ["method": "newTab.shown"]) == .unsupported("newTab.shown"))
        #expect(AgentPageOps.all.contains(AgentPageOps.namespace + "newTab.shown"))
    }

    @Test func leavingThePageHidesTheBarAtOnceAndAFailedStartBringsItBack() async {
        let model = AgentPaneModel(host: NoHost())
        model.becomeNewTab(AgentPaneNewTab(kind: .agent))
        var changes = 0
        model.onNewTabChange = { changes += 1 }
        _ = await model.respond(to: .newTabShown(false))
        #expect(model.pageLeftNewTab)
        #expect(changes == 1)
        // A failed start: the page shows again, and its bar with it.
        _ = await model.respond(to: .newTabShown(true))
        #expect(!model.pageLeftNewTab)
        #expect(changes == 2)
        // It stays a boot-only request: a spare that says it is still recycled.
        #expect(!model.userTouched)
    }

    @Test func aPlainChatIgnoresIt() async {
        let model = AgentPaneModel(host: NoHost())
        _ = await model.respond(to: .newTabShown(false))
        #expect(!model.pageLeftNewTab)
    }
}
