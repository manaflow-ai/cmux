@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// `app.doctor` (`cmux doctor`): the build, what the app holds open and cache counters, served by a
/// Release or Nightly app, read-only, numbers and code names only.
@MainActor @Suite struct AppDoctorControlTests {
    private let control = AppDoctorControl(build: .init(commit: "6df58a3", channel: "nightly"),
                                           caches: { [.init(name: "cef.clip", hits: 90, misses: 10), .init(name: "x", hits: 1, misses: 0, entries: 4)] },
                                           processStart: { Date(timeIntervalSince1970: 1_000) })

    /// A release router (no `debug.*` methods) serves it, and the name is not a debug name.
    @Test func aReleaseRouterServesIt() {
        let router = ControlRouter(identity: testIdentity(), executor: CountingExecutor(),
                                   configuration: ControlRouter.Configuration(allowsDebugMethods: false))
        router.register([control.method(identity: router.identity)])
        #expect(router.method(named: AppDoctorControl.method) != nil)
        #expect(!ControlRouter.isDebugMethod(AppDoctorControl.method))
    }

    /// The reply carries the contract's keys; counts are absent (unknown) before the topology loads.
    @Test func shapeBeforeTopologyLoads() throws {
        guard case .object(let reply) = control.reply(identity: testIdentity(), topology: ControlTopology(), now: Date(timeIntervalSince1970: 1_060)) else {
            Issue.record("not an object"); return
        }
        #expect(Set(reply.keys) == ["schema", "pid", "uptime_s", "build", "caches"])
        #expect(reply["schema"] == 1)
        #expect(reply["uptime_s"]?.doubleValue == 60)
        #expect(reply["build"] == ["version": "1.0", "build": "1", "commit": "6df58a3", "channel": "nightly", "bundle_id": "com.cmuxterm.app.debug.test"])
        #expect(reply["caches"] == [["name": "cef.clip", "hits": 90, "misses": 10], ["name": "x", "hits": 1, "misses": 0, "entries": 4]])
    }

    /// Counts by tab kind (a chat is a tab with an agent session), machines by distinct machine; no titles or paths.
    @Test func countsAndNoContents() throws {
        var topology = ControlTopology()
        topology.isLoaded = true
        var chat = ControlTabInfo(id: "c", surface: "1", kind: "conversation", title: "secret chat title")
        chat.agentSessionID = "agent-1"
        let terminal = ControlTabInfo(id: "t", surface: "2", kind: "terminal", title: "~", cwd: "/Users/someone/private")
        let page = ControlTabInfo(id: "p", surface: "3", kind: "browser", title: "Bank", url: "https://example.com/private")
        let pane = ControlPaneInfo(id: "pane", handle: "4", selectedTabID: "c", tabs: [chat, terminal, page])
        let screen = ControlScreenInfo(id: "s", handle: "5", panes: [pane])
        topology.workspaces = [ControlWorkspaceInfo(id: "w1", handle: "6", name: "Private", screens: [screen]),
                               ControlWorkspaceInfo(id: "w2", handle: "7", name: "Other", screens: [])]
        topology.windows = [ControlWindowInfo(id: "win", workspaceID: "w1", isKey: true, isVisible: true, focusedPaneID: "pane")]
        topology.sessions = [ControlSessionInfo(id: "home", qualifier: "", machineID: "m1", isHome: true),
                             ControlSessionInfo(id: "r", qualifier: "r", machineID: "m2"),
                             ControlSessionInfo(id: "r2", qualifier: "r2", machineID: "m2")]
        let reply = control.reply(identity: testIdentity(), topology: topology, now: Date(timeIntervalSince1970: 1_000))
        #expect(reply["counts"] == ["windows": 1, "workspaces": 2, "chats": 1, "machines": 2, "terminals": 1, "pages": 1])
        let text = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
        for secret in ["secret", "Private", "/Users", "example.com", "Bank"] { #expect(!text.contains(secret)) }
    }
}
