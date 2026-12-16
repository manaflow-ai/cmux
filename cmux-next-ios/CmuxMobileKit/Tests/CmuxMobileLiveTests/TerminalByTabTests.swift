import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The second slim row (`list-workspaces-slim-v2`) names no terminal: after the Mac's daemon
/// restarted, each terminal it started lazily changed its row's `terminal_id`,
/// `terminal_incarnation` and `terminal_resource_id`, and a phone that had just read 1,002
/// workspaces was sent a third of them again (249 KB, 2026-12-13). The phone names a tab's
/// terminal by the tab instead (`resolve-terminal {tab}`, `terminal-by-tab-v1`): on a reattach
/// and when it closes the tab. A Mac that knows neither answers the first slim row, and the phone
/// reads its terminal ids as before.
@MainActor
@Suite struct TerminalByTabTests {
    typealias Requests = TabCloseEndsTerminalTests.Requests

    /// wk1: s10 (tab_a, its own terminal), s11 (tab_b), s14 (tab_p, parked: never started);
    /// wk2: s13 (tab_c) shows tab_b's terminal too. No row names a terminal.
    nonisolated static let slimV2Tree = #"""
    {"workspaces":[
      {"id":1,"key":"wk1","name":"main","screens":[{"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[
        {"surface":10,"kind":"pty","title":"zsh","tab_resource_id":"tab_a"},
        {"surface":11,"kind":"pty","title":"zsh","tab_resource_id":"tab_b"},
        {"surface":14,"kind":"pty","title":"zsh","tab_resource_id":"tab_p","cwd":"/Users/me/src"}]}]}]},
      {"id":2,"key":"wk2","name":"other","screens":[{"active":true,"active_pane":2,"panes":[{"id":2,"active_tab":0,"tabs":[
        {"surface":13,"kind":"pty","title":"zsh","tab_resource_id":"tab_c"}]}]}]}
    ]}
    """#

    /// What the Mac answers `resolve-terminal {tab}`.
    nonisolated static let resolved: [String: String] = [
        "tab_a": #"{"surface":10,"tab":"tab_a","tabs":["tab_a"],"terminal_id":"aaaa","terminal_incarnation":"inc_a","terminal_resource_id":"term_a","lifecycle":"running"}"#,
        "tab_b": #"{"surface":11,"tab":"tab_b","tabs":["tab_b","tab_c"],"terminal_id":"bbbb","terminal_incarnation":"inc_b","terminal_resource_id":"term_b","lifecycle":"running"}"#,
        "tab_p": #"{"surface":14,"tab":"tab_p","tabs":["tab_p"],"terminal_id":null,"terminal_incarnation":null,"terminal_resource_id":"term_p","lifecycle":null}"#,
    ]

    nonisolated static func daemon(_ seen: Requests, byTab: Bool) -> MockMacLink {
        MockMacLink { _, data in
            data.split(separator: 0x0A).map { request -> Data in
                let object = try! JSONSerialization.jsonObject(with: Data(request)) as! [String: Any]
                seen.append(object)
                let id = object["id"] as! String
                let line: String
                switch object["cmd"] as? String ?? "" {
                case "identify":
                    line = #"{"id":"\#(id)","ok":true,"data":{"capabilities":[\#(byTab ? #""terminal-by-tab-v1""# : "")]}}"#
                case "list-workspaces":
                    line = #"{"id":"\#(id)","ok":true,"data":\#(slimV2Tree.replacingOccurrences(of: "\n", with: ""))}"#
                case "resolve-terminal":
                    if byTab, let answer = (object["tab"] as? String).flatMap({ resolved[$0] }) {
                        line = #"{"id":"\#(id)","ok":true,"data":\#(answer)}"#
                    } else {
                        line = #"{"id":"\#(id)","ok":false,"error":"bad request: missing field `terminal_id`"}"#
                    }
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }

    func connected(_ seen: Requests, byTab: Bool = true) async throws -> (LiveWorkspaceCreationBackend, WorkspaceSync) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await Self.daemon(seen, byTab: byTab).openChannel(service: "daemon", args: [:]), macID: "m", owner: MockMacLink())
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller), sync)
    }

    func tab(_ id: String, in sync: WorkspaceSync) throws -> (WorkspaceTab, Workspace) {
        let workspace = try #require(sync.tree?.workspaces.first { ws in ws.tabs.contains { $0.id == id } })
        return (try #require(workspace.tabs.first { $0.id == id }), workspace)
    }

    func closes(_ seen: Requests) -> [[String: Any]] {
        seen.all.filter { ["resolve-terminal", "close-surface", "close-terminal"].contains($0["cmd"] as? String ?? "") }
    }

    /// The tree keeps each terminal tab's durable tab id when its row names no terminal.
    @Test func aRowThatNamesNoTerminalKeepsItsTabsID() async throws {
        let (_, sync) = try await connected(Requests())
        let tree = try #require(sync.tree)
        #expect(tree.terminals.isEmpty)
        #expect(tree.terminalTabs == ["s10": "tab_a", "s11": "tab_b", "s14": "tab_p", "s13": "tab_c"])
        // The parked tab reads as the tab it becomes: listed, in its folder.
        let (parked, _) = try tab("s14", in: sync)
        #expect(parked.kind == .terminal)
    }

    /// The first slim row (an older Mac) is read as before: the terminal's own ids.
    @Test func aRowThatNamesItsTerminalIsReadAsBefore() throws {
        let tree = try DaemonTree(reply: Data(#"{"ok":true,"data":\#(TabCloseEndsTerminalTests.tree)}"#.utf8), macID: "m")
        #expect(tree.terminals["s10"] == DaemonTree.TerminalRef(id: "term_a", incarnation: "inc_a", resourceID: nil))
        #expect(tree.terminalTabs.isEmpty)
    }

    @Test func closingATabEndsTheTerminalTheMacSaysItShows() async throws {
        let seen = Requests()
        let (backend, sync) = try await connected(seen)
        let (tab, workspace) = try tab("s10", in: sync)
        try await backend.closeTab(tab, in: workspace)
        let asked = closes(seen)
        #expect(asked.map { $0["cmd"] as? String } == ["resolve-terminal", "close-surface", "close-terminal"])
        #expect(asked.first?["tab"] as? String == "tab_a")
        #expect(asked.last?["terminal_id"] as? String == "aaaa")
        #expect(asked.last?["terminal_incarnation"] as? String == "inc_a")
    }

    @Test func aTerminalAnotherTabShowsKeepsRunning() async throws {
        let seen = Requests()
        let (backend, sync) = try await connected(seen)
        let (tab, workspace) = try tab("s11", in: sync)
        try await backend.closeTab(tab, in: workspace)
        #expect(closes(seen).map { $0["cmd"] as? String } == ["resolve-terminal", "close-surface"])
    }

    @Test func aParkedTabThatNeverStartedHasNoTerminalToEnd() async throws {
        let seen = Requests()
        let (backend, sync) = try await connected(seen)
        let (tab, workspace) = try tab("s14", in: sync)
        try await backend.closeTab(tab, in: workspace)
        #expect(closes(seen).map { $0["cmd"] as? String } == ["resolve-terminal", "close-surface"])
    }

    /// A Mac whose daemon cannot resolve a tab is not asked: the tab closes, and the daemon
    /// reaps its terminal after its grace, as it does for a refused `close-terminal`.
    @Test func aMacThatCannotResolveATabIsNotAsked() async throws {
        let seen = Requests()
        let (backend, sync) = try await connected(seen, byTab: false)
        let (tab, workspace) = try tab("s10", in: sync)
        try await backend.closeTab(tab, in: workspace)
        #expect(closes(seen).map { $0["cmd"] as? String } == ["close-surface"])
    }

    @Test func whichTerminalAResolvedTabEnds() throws {
        func ended(_ closing: Set<String>, _ tab: String) -> DaemonTree.TerminalRef? {
            DaemonTree.terminalEnded(byClosing: closing, resolved: Data(#"{"id":"1","ok":true,"data":\#(Self.resolved[tab]!)}"#.utf8))
        }
        #expect(ended(["tab_a"], "tab_a") == DaemonTree.TerminalRef(id: "aaaa", incarnation: "inc_a", resourceID: "term_a"))
        #expect(ended(["tab_b"], "tab_b") == nil, "tab_c shows it too")
        #expect(ended(["tab_b", "tab_c"], "tab_b")?.id == "bbbb", "both of its tabs close")
        #expect(ended(["tab_p"], "tab_p") == nil, "never started")
        let exited = #"{"ok":true,"data":{"surface":10,"tabs":["tab_a"],"terminal_id":"aaaa","lifecycle":"exited"}}"#
        #expect(DaemonTree.terminalEnded(byClosing: ["tab_a"], resolved: Data(exited.utf8)) == nil)
        #expect(DaemonTree.terminalEnded(byClosing: ["tab_a"], resolved: Data(#"{"ok":false,"error":"terminal_not_found"}"#.utf8)) == nil)
    }

    /// The phone asks for both slim rows, so a Mac that knows only the first answers it.
    @Test func thePhoneAsksForBothSlimRows() throws {
        let defaults = try #require(UserDefaults(suiteName: "TerminalByTabTests.\(UUID().uuidString)"))
        #expect(WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-slim-v1"))
        #expect(WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-slim-v2"))
        defaults.set("v1", forKey: "devswitch.workspaces.slim")
        #expect(WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-slim-v1"))
        #expect(!WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-slim-v2"))
        defaults.set("off", forKey: "devswitch.workspaces.slim")
        #expect(!WorkspaceSync.listCapabilities(defaults).contains { $0.hasPrefix("list-workspaces-slim") })
    }
}

/// A terminal opened from a row that names no terminal (the second slim row, or a tab whose
/// terminal started after the list was read) follows its tab when the Mac's daemon restarts and
/// numbers its surfaces again.
@MainActor @Suite struct TerminalFollowsItsTabTests {
    func session(_ daemon: FakeTerminalDaemon, _ channels: ChannelLog) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, tabResourceID: "tab_a") {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.reattachBackoff = [0.02, 0.02, 0.02]
        return session
    }

    @Test func aReattachFollowsTheTabToItsNewSurface() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.tabs = ["tab_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        // The first attach is by the surface the list gave: nothing to resolve.
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "resolve-terminal" })
        try await linkDrops(channels, under: session, reason: "Mac app restarted")

        daemon.liveSurface = 15
        daemon.tabs = ["tab_a": 15]
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(session.surface == 15)
        #expect(daemon.recorded.last { $0["cmd"] as? String == "resolve-terminal" }?["tab"] as? String == "tab_a")
        #expect(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" }?["surface"] as? Int == 15)
    }

    /// A daemon without `terminal-by-tab-v1` refuses the field: the session attaches by number, as
    /// it did for a tab with no terminal id.
    @Test func aDaemonThatCannotResolveATabIsAttachedByNumber() async throws {
        let daemon = FakeTerminalDaemon()
        let channels = ChannelLog()
        let session = session(daemon, channels)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(session.surface == 7)
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == 2)
    }

    @Test func aRenumberedTabStillReattaches() throws {
        let reply = Data(#"{"ok":true,"data":\#(TerminalByTabTests.slimV2Tree)}"#.utf8)
        let tree = try DaemonTree(reply: reply, macID: "m")
        #expect(DaemonTerminalSession.shouldReattach(surface: 99, terminalID: nil, tabResourceID: "tab_a", tree: tree))
        #expect(!DaemonTerminalSession.shouldReattach(surface: 99, terminalID: nil, tabResourceID: "tab_gone", tree: tree))
        #expect(!DaemonTerminalSession.shouldReattach(surface: 99, terminalID: nil, tree: tree))
        #expect(DaemonTerminalSession.resolveParams(terminalID: "term_a", tabResourceID: "tab_a") == ["terminal_id": "term_a"])
        #expect(DaemonTerminalSession.resolveParams(terminalID: nil, tabResourceID: "tab_a") == ["tab": "tab_a"])
        #expect(DaemonTerminalSession.resolveParams(terminalID: nil, tabResourceID: nil) == nil)
    }
}
