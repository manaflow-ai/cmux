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

    /// The sync hands a close on before the list without it, with the program's end when the
    /// Mac said it first (close on exit).
    @MainActor @Test(.timeLimit(.minutes(1))) func theSyncSaysACloseBeforeTheListWithoutIt() async throws {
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
        sync.receiveLine(Data(#"{"event":"surface-exited","surface":\#(surface)}"#.utf8))
        sync.receiveLine(Data(#"{"event":"tab-closed","workspace":2,"surface":\#(surface)}"#.utf8))
        sync.receiveLine(Data(#"{"event":"workspace-closed","workspace":3}"#.utf8))
        await sync.waitForUpdates()
        #expect(said.count == 2)
        #expect(said.first?.0.tabs == [tab: "rig-ws-2"])
        #expect(said.first?.1 == [tab], "the program's end said first: closed on exit")
        #expect(said.last?.0.workspaces == ["rig-ws-3"])
        #expect(said.last?.1.isEmpty == true)
        #expect(listedWhenSaid.first == true, "said while the phone's list still holds the tab")
    }
}
