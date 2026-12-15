import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cmux#83984: the model menu's Add account > Sign in (an OpenCode login) on a New Tab page over a browser pane
/// answered "The OpenCode sign-in couldn't open a terminal here." every time. The run's `tab.open` needs the
/// person's click; the page host had it (the Chromium page reported the click to its own page), but the pane's
/// event monitor, which places a click by window geometry, credited none, so the open was refused.
/// The page host's HID-backed click now pays for the run, once.
@MainActor
struct AgentPaneOpenTabPageGestureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let login: [String: Any] = ["kind": "terminal", "text": "opencode auth login", "run": true, "keep": true, "beside": true]

    private static func page(backs: @escaping @MainActor (TimeInterval) -> Bool = { _ in true }) -> (AgentPaneModel, () -> [AgentPaneOpenTab]) {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent), allowsTabConversion: true)
        var opened: [AgentPaneOpenTab] = []
        model.onOpenTab = { opened.append($0) }
        model.transport.gestures.personBacks = backs
        return (model, { opened })
    }

    private static func open(_ model: AgentPaneModel, click: TimeInterval?) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": "tab.open", "params": login]), userGesture: click != nil, gestureEvent: click)
    }

    @Test func thePageHostsClickOpensTheSignInTerminalWithoutAPaneCredit() async {
        let (model, opened) = Self.page()
        let reply = await Self.open(model, click: ProcessInfo.processInfo.systemUptime)
        #expect(reply["ok"] as? Bool == true, "\(reply)")
        #expect(opened().map(\.text) == ["opencode auth login"])
    }

    @Test func oneClickRunsOneLogin() async {
        let (model, opened) = Self.page()
        let click = ProcessInfo.processInfo.systemUptime
        _ = await Self.open(model, click: click)
        let again = await Self.open(model, click: click)
        #expect(again["ok"] as? Bool != true)
        #expect(opened().count == 1)
    }

    @Test func aPaneCreditSpendsTheSameClick() async {
        let (model, opened) = Self.page()
        let click = ProcessInfo.processInfo.systemUptime
        model.transport.gestures.record()
        _ = await Self.open(model, click: click)
        _ = await Self.open(model, click: click)
        #expect(opened().count == 1)
    }

    @Test func aPostedClickOrNoClickOpensNothing() async {
        let (posted, postedOpened) = Self.page(backs: { _ in false })
        _ = await Self.open(posted, click: ProcessInfo.processInfo.systemUptime)
        #expect(postedOpened().isEmpty, "another process's click ran a command")
        let (none, noneOpened) = Self.page()
        _ = await Self.open(none, click: nil)
        #expect(noneOpened().isEmpty)
        let (stale, staleOpened) = Self.page()
        _ = await Self.open(stale, click: ProcessInfo.processInfo.systemUptime - 5)
        #expect(staleOpened().isEmpty, "an old click ran a command")
    }

    /// Another grant (an Add account, a remote-control switch) that spent the pane credit of a click spends that
    /// click's page-host gesture too: one click never pays for two grants.
    @Test func aClickAnotherGrantSpentRunsNothing() async {
        let (model, opened) = Self.page()
        let click = ProcessInfo.processInfo.systemUptime
        model.transport.gestures.record()
        #expect(model.transport.gestures.consume())
        _ = await Self.open(model, click: click)
        #expect(opened().isEmpty, "one click paid for two grants")
    }

    /// The page host's call (`PageCallContext.gestureEvent`) reaches the open: the path the Sign in button takes.
    @Test func thePageHostCallCarriesTheClickToTheOpen() async throws {
        let (model, opened) = Self.page()
        let provider = AgentPageProvider { _ in model }
        let params = try #require(JSONValue(foundation: Self.login))
        let click = ProcessInfo.processInfo.systemUptime
        _ = try await provider.call(AgentPageOps.namespace + "tab.open", params: params,
                                    context: PageCallContext(page: PageDescriptor.agent.id, userGesture: true, gestureEvent: click))
        #expect(opened().map(\.text) == ["opencode auth login"])
    }

    @Test func withoutTheLedgerOnlyThePaneCreditGrants() async {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent), allowsTabConversion: true)
        var opened: [AgentPaneOpenTab] = []
        model.onOpenTab = { opened.append($0) }
        _ = await Self.open(model, click: ProcessInfo.processInfo.systemUptime)
        #expect(opened.isEmpty)
    }
}
