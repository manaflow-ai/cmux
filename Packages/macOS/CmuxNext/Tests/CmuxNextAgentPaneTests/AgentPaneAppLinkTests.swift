import CmuxNextPages
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A cmux app link clicked in an agent chat (`cmux://workspace/ws_…`) leaves the pane to the app's
/// own link opener after a real gesture, and never to the system's URL handler.
@MainActor
struct AgentPaneAppLinkTests {
    private let source = AgentPaneSource.bundled(URL(string: "cmux-agent://pane/index.html")!)
    private let workspace = URL(string: "cmux://workspace/ws_0123456789abcdef0123456789abcdef")!

    @Test func aClickedAppLinkLeavesThePaneAndAnUnclickedOneIsCancelled() {
        #expect(AgentPaneNavigation.decision(for: workspace, source: source, userClicked: true) == .openOutside(workspace))
        #expect(AgentPaneNavigation.decision(for: workspace, source: source, userClicked: false) == .cancel)
        let ssh = URL(string: "ssh://host")!
        #expect(AgentPaneNavigation.decision(for: ssh, source: source, userClicked: true) == .cancel)
        let script = URL(string: "javascript:alert(1)")!
        #expect(AgentPaneNavigation.decision(for: script, source: source, userClicked: true) == .cancel)
    }

    @Test func anAppLinkGoesToTheAppOpenerWithItsSourceOnlyAfterAGesture() {
        let gestures = AgentPaneUserGestures()
        var external: [URL] = []
        var app: [URL] = []
        var clicks: [LinkRouter.Click] = []
        func openApp(_ url: URL, _ click: LinkRouter.Click) -> Bool {
            app.append(url)
            clicks.append(click)
            return true
        }

        #expect(!AgentPaneNavigation.openOutside(workspace, gestures: gestures, sourceTab: "source-tab",
                                                 open: { external.append($0) }, openApp: openApp))
        #expect(app.isEmpty, "a link opened with no gesture")
        gestures.record(click: true)
        #expect(AgentPaneNavigation.openOutside(workspace, gestures: gestures, sourceTab: "source-tab",
                                                open: { external.append($0) }, openApp: openApp))
        #expect(app == [workspace])
        #expect(clicks == [.init(source: "source-tab")])
        #expect(external.isEmpty, "an app link went to the generic opener")
    }

    @Test func aRejectedAppLinkSpendsTheGestureAndNeverFallsBack() {
        let gestures = AgentPaneUserGestures()
        var external: [URL] = []
        var attempted: [URL] = []
        gestures.record(click: true)

        #expect(!AgentPaneNavigation.openOutside(workspace, gestures: gestures, sourceTab: "source-tab",
                                                 open: { external.append($0) }, openApp: { url, _ in
                                                     attempted.append(url)
                                                     return false
                                                 }))
        #expect(attempted == [workspace])
        #expect(external.isEmpty)
        #expect(!gestures.isAvailable)
    }

    @Test func onlyCmuxSchemesWithAKnownHostAreAppLinks() {
        #expect(AgentPaneNavigation.isCmuxAppLink(workspace))
        #expect(AgentPaneNavigation.isCmuxAppLink(URL(string: "cmux-dev-tag://session/abc")!))
        #expect(!AgentPaneNavigation.isCmuxAppLink(URL(string: "cmux://auth-callback")!))
        #expect(AgentPaneNavigation.isCmuxAppLink(URL(string: "cmux-nightly://settings/connections/github")!))
        #expect(AgentPaneNavigation.isCmuxAppLink(URL(string: "cmux://settings")!))
        #expect(!AgentPaneNavigation.isCmuxAppLink(URL(string: "cmux://u:p@workspace/ws_x")!))
        #expect(!AgentPaneNavigation.isCmuxAppLink(URL(string: "https://workspace/ws_x")!))
    }
}
