import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T50: the Mac's close events, read against the tree the phone holds before them, name the
/// tabs and workspaces that closed (`DaemonTree.closes(of:)`), so a screen on one lands at once
/// instead of holding it as a reconnect's partial list. A `surface-exited` just before says why.
@Suite struct DaemonClosesTests {
    static let reply = Data("""
    {"ok":true,"data":{"workspace_revision":4,"workspaces":[
      {"id":1,"key":"w1","name":"one","screens":[
        {"id":1,"active":true,"active_pane":1,"panes":[
          {"id":1,"active_tab":0,"tabs":[{"surface":11,"kind":"pty","title":"zsh"},{"surface":12,"kind":"pty","title":"server"}]},
          {"id":2,"active_tab":0,"tabs":[{"surface":13,"kind":"pty","title":"tests"}]}
        ]},
        {"id":5,"active":false,"active_pane":5,"panes":[
          {"id":5,"active_tab":0,"tabs":[{"surface":15,"kind":"pty","title":"logs"}]}
        ]}
      ]},
      {"id":2,"key":"w2","name":"two","screens":[
        {"id":3,"active":true,"active_pane":3,"panes":[{"id":3,"active_tab":0,"tabs":[{"surface":21,"kind":"pty","title":"zsh"}]}]}
      ]}
    ]}}
    """.utf8)

    static func tree() throws -> DaemonTree { try DaemonTree(reply: reply, macID: "mac") }

    static func delta(_ json: String) throws -> DaemonTreeDelta {
        guard case .delta(let delta) = DaemonEvent.parse(Data(json.utf8)) else {
            throw DaemonReplyError(message: "not a delta: \(json)")
        }
        return delta
    }

    @Test func aTabCloseNamesThatTab() throws {
        let closes = try Self.tree().closes(of: Self.delta(#"{"event":"tab-closed","workspace":1,"screen":1,"pane":1,"surface":12,"index":1}"#))
        #expect(closes.tabs == ["s12": "w1"])
        #expect(closes.workspaces.isEmpty)
    }

    @Test func aPaneCloseNamesEveryTabOfThePane() throws {
        let closes = try Self.tree().closes(of: Self.delta(#"{"event":"pane-closed","workspace":1,"screen":1,"pane":2,"index":1}"#))
        #expect(closes.tabs == ["s13": "w1"])
    }

    @Test func aScreenCloseNamesEveryTabOfTheScreen() throws {
        let closes = try Self.tree().closes(of: Self.delta(#"{"event":"screen-closed","workspace":1,"screen":5,"index":1}"#))
        #expect(closes.tabs == ["s15": "w1"])
    }

    @Test func aWorkspaceCloseNamesItAndEveryTab() throws {
        let closes = try Self.tree().closes(of: Self.delta(#"{"event":"workspace-closed","workspace":2,"index":1}"#))
        #expect(closes.workspaces == ["w2"])
        #expect(closes.tabs == ["s21": "w2"])
        // An older daemon names the workspace by its key.
        let byKey = try Self.tree().closes(of: Self.delta(#"{"event":"workspace-closed","workspace":"w1"}"#))
        #expect(byKey.workspaces == ["w1"])
        #expect(Set(byKey.tabs.keys) == ["s11", "s12", "s13", "s15"])
    }

    @Test func aCloseTheTreeDoesNotHoldNamesNothing() throws {
        // A replayed close, after its first copy was applied: nothing is said twice.
        #expect(try Self.tree().closes(of: Self.delta(#"{"event":"workspace-closed","workspace":9}"#)).isEmpty)
        #expect(try Self.tree().closes(of: Self.delta(#"{"event":"tab-closed","workspace":1,"surface":99}"#)).isEmpty)
        // Not a close at all.
        let renamed = DaemonTreeDelta(kind: .tabRenamed, workspace: 1, surface: 11)
        #expect(try Self.tree().closes(of: renamed).isEmpty)
    }

    @Test func surfaceExitedNamesItsSurface() {
        #expect(DaemonEvent.exitedSurface(Data(#"{"event":"surface-exited","surface":12,"end":{"code":0}}"#.utf8)) == 12)
        #expect(DaemonEvent.exitedSurface(Data(#"{"event":"tree-changed"}"#.utf8)) == nil)
        #expect(DaemonEvent.exitedSurface(Data(#"{"event":"title-changed","surface":12,"title":"surface-exited"}"#.utf8)) == nil)
    }

    /// The Mac's list with surface 12 gone from w1 (`without12`), with w2 gone too
    /// (`without12And2`: its tab, 21, ended), or with 12 moved to w2 (`moved12`).
    static func after(_ variant: String) throws -> DaemonTree {
        var object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        var data = try #require(object["data"] as? [String: Any])
        var workspaces = try #require(data["workspaces"] as? [[String: Any]])
        // Tabs by surface, in each workspace's panes, rebuilt with `edit`.
        func editTabs(_ workspace: inout [String: Any], _ edit: ([[String: Any]]) -> [[String: Any]]) {
            let screens = (workspace["screens"] as? [[String: Any]] ?? []).map { screen -> [String: Any] in
                var screen = screen
                screen["panes"] = (screen["panes"] as? [[String: Any]] ?? []).map { pane -> [String: Any] in
                    var pane = pane
                    pane["tabs"] = edit(pane["tabs"] as? [[String: Any]] ?? [])
                    return pane
                }
                return screen
            }
            workspace["screens"] = screens
        }
        let server: [String: Any] = ["surface": 12, "kind": "pty", "title": "server"]
        editTabs(&workspaces[0]) { $0.filter { $0["surface"] as? Int != 12 } }
        switch variant {
        case "without12And2": workspaces.remove(at: 1)
        case "moved12": editTabs(&workspaces[1]) { $0 + [server] }
        default: break
        }
        data["workspaces"] = workspaces
        object["data"] = data
        return try DaemonTree(reply: JSONSerialization.data(withJSONObject: object), macID: "mac")
    }

    /// A terminal the Mac hosts closes on exit with no close event: its `surface-exited`, then a
    /// list without its tab (review of T50: "close-on-exit ... fall back to the 10 s hold"). The
    /// list without it says the close, and why.
    @Test func aTabWhoseProgramEndedAndThatTheListDropsClosedOnExit() throws {
        let before = try Self.tree()
        let closes = before.exitCloses(to: try Self.after("without12"), exited: [12])
        #expect(closes.tabs == ["s12": "w1"])
        #expect(closes.workspaces.isEmpty)
        // Its last tab's end took the workspace with it.
        let both = before.exitCloses(to: try Self.after("without12And2"), exited: [12, 21])
        #expect(both.tabs == ["s12": "w1", "s21": "w2"])
        #expect(both.workspaces == ["w2"])
    }

    @Test func onlyAnEndedProgramsMissingTabIsAClose() throws {
        let before = try Self.tree()
        // Missing, but its program did not end: a partial list, a reconnect. Not a close.
        #expect(before.exitCloses(to: try Self.after("without12"), exited: []).isEmpty)
        #expect(before.exitCloses(to: try Self.after("without12"), exited: [13]).isEmpty)
        // Ended, but the list still has it (the close has not come yet).
        #expect(before.exitCloses(to: before, exited: [12]).isEmpty)
        // Ended and listed in another workspace: it moved.
        #expect(before.exitCloses(to: try Self.after("moved12"), exited: [12]).isEmpty)
    }

    /// The sync hands a close on before the list without it. A terminal the Mac's daemon runs
    /// itself closes on exit with its close event first and `surface-exited` after (the daemon's
    /// own order): the close is said at once, then why.
    @MainActor @Test(.timeLimit(.minutes(1))) func theSyncSaysACloseBeforeTheListWithoutItThenWhy() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 3, rows: 3))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        let tree = try #require(sync.tree)
        let workspace = try #require(tree.workspaces.first { $0.id == "rig-ws-2" })
        let tab = try #require(workspace.tabs.first).id
        let surface = try #require(tree.surfaces[tab])
        var said: [(DaemonCloses, Set<String>)] = []
        var listedWhenSaid: [Bool] = []
        sync.onClosed = { closes, exited in
            said.append((closes, exited))
            listedWhenSaid.append(sync.tree?.workspaces.first { $0.id == "rig-ws-2" }?.tabs.contains { $0.id == tab } ?? false)
        }
        sync.receiveLine(Data(#"{"event":"tab-closed","workspace":2,"screen":2,"pane":2,"index":0,"surface":\#(surface)}"#.utf8))
        sync.receiveLine(Data(#"{"event":"surface-exited","surface":\#(surface),"end":{"kind":"exited","code":0}}"#.utf8))
        sync.receiveLine(Data(#"{"event":"workspace-closed","workspace":3}"#.utf8))
        await sync.waitForUpdates()
        #expect(said.count == 3)
        #expect(said.first?.0.tabs == [tab: "rig-ws-2"])
        #expect(said.first?.1.isEmpty == true, "said closed at once")
        #expect(listedWhenSaid.first == true, "said while the phone's list still holds the tab")
        #expect(said.dropFirst().first?.0.tabs == [tab: "rig-ws-2"])
        #expect(said.dropFirst().first?.1 == [tab], "then why: its program ended (close on exit)")
        #expect(said.last?.0.workspaces == ["rig-ws-3"])
        #expect(said.last?.1.isEmpty == true)
    }

    /// The order an older daemon used: the program's end first, then the tab's close.
    @MainActor @Test(.timeLimit(.minutes(1))) func anEndSaidBeforeTheCloseSaysWhyWithIt() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 3, rows: 3))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        let tree = try #require(sync.tree)
        let tab = try #require(tree.workspaces.first { $0.id == "rig-ws-2" }?.tabs.first).id
        let surface = try #require(tree.surfaces[tab])
        var said: [(DaemonCloses, Set<String>)] = []
        sync.onClosed = { closes, exited in said.append((closes, exited)) }
        sync.receiveLine(Data(#"{"event":"surface-exited","surface":\#(surface),"end":{"kind":"exited","code":0}}"#.utf8))
        sync.receiveLine(Data(#"{"event":"tab-closed","workspace":2,"screen":2,"pane":2,"index":0,"surface":\#(surface)}"#.utf8))
        await sync.waitForUpdates()
        // Said once, with why: the list without the tab says nothing more.
        #expect(said.count == 1)
        #expect(said.first?.0.tabs == [tab: "rig-ws-2"])
        #expect(said.first?.1 == [tab])
    }

    /// A close kills the tab's program (`end.kind` `signaled`): its end, after the close, is not
    /// why it closed, and says nothing more (Cmd-W on a terminal the daemon runs stays "closed on").
    @MainActor @Test(.timeLimit(.minutes(1))) func aProgramKilledByItsCloseSaysNothingMore() async throws {
        let daemon = LiveFloodDaemon(load: LiveFloodRig.Load(workspaces: 3, rows: 3))
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(daemon, macID: "mac", owner: MockMacLink())
        await sync.refresh()
        await sync.waitForUpdates()
        let tree = try #require(sync.tree)
        let tab = try #require(tree.workspaces.first { $0.id == "rig-ws-2" }?.tabs.first).id
        let surface = try #require(tree.surfaces[tab])
        var said: [(DaemonCloses, Set<String>)] = []
        sync.onClosed = { closes, exited in said.append((closes, exited)) }
        sync.receiveLine(Data(#"{"event":"tab-closed","workspace":2,"screen":2,"pane":2,"index":0,"surface":\#(surface)}"#.utf8))
        sync.receiveLine(Data(#"{"event":"surface-exited","surface":\#(surface),"end":{"kind":"signaled","signal":1}}"#.utf8))
        await sync.waitForUpdates()
        #expect(said.count == 1)
        #expect(said.first?.0.tabs == [tab: "rig-ws-2"])
        #expect(said.first?.1.isEmpty == true, "closed on the Mac, not by its process")
    }

    @Test func aSurfaceEndReadsHowItsProgramEnded() {
        func end(_ json: String) -> DaemonEvent.SurfaceEnd? { DaemonEvent.surfaceEnd(Data(json.utf8)) }
        #expect(end(#"{"event":"surface-exited","surface":7,"end":{"kind":"exited","code":0}}"#) == .init(surface: 7, kind: "exited"))
        #expect(end(#"{"event":"surface-exited","surface":7,"end":{"kind":"exited","code":0}}"#)?.endedByItself == true)
        #expect(end(#"{"event":"surface-exited","surface":7,"end":{"kind":"signaled","signal":9}}"#)?.endedByItself == false)
        #expect(end(#"{"event":"surface-exited","surface":7,"end":{"kind":"host_lost"}}"#)?.hostLost == true)
        #expect(end(#"{"event":"surface-exited","surface":7}"#)?.kind == nil)
        #expect(end(#"{"event":"tab-closed","surface":7}"#) == nil)
    }
}
